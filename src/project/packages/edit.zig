//! Edits of a project's `ss.toml` that add or remove one dependency and keep
//! the rest of the text, including its formatting and comments.
const std = @import("std");
const manifest = @import("manifest.zig");
const toml = @import("../toml.zig");

/// The text with a declaration of `name` from `source` added: inside an
/// inline `dependencies = { ... }` table when there is one, otherwise as a
/// `[dependencies.NAME]` table at the end.
pub fn addDeclaration(a: std.mem.Allocator, original: []const u8, name: []const u8, source: manifest.Source) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    const writer = &out.writer;
    if (try inlineDependencies(original)) |position| {
        try writer.writeAll(original[0..position.close]);
        try writer.writeAll(if (position.comma) ",\n" else "\n");
        try writer.print("{s} = {{ git = {s}", .{ name, try quoted(a, source.git) });
        inline for (.{ "tag", "branch", "rev" }) |field| {
            if (@field(source, field)) |value| try writer.print(", {s} = {s}", .{ field, try quoted(a, value) });
        }
        try writer.writeAll(" }\n");
        try writer.writeAll(original[position.close..]);
        return out.toOwnedSlice();
    }
    try writer.writeAll(original);
    try writer.print("\n[dependencies.{s}]\ngit = {s}\n", .{ name, try quoted(a, source.git) });
    inline for (.{ "tag", "branch", "rev" }) |field| {
        if (@field(source, field)) |value| try writer.print("{s} = {s}\n", .{ field, try quoted(a, value) });
    }
    return out.toOwnedSlice();
}

/// The text without the declaration of the dependency `name`, whichever TOML
/// form declares it: a `[dependencies.NAME]` table, a `NAME = { ... }` entry,
/// dotted `NAME.git = ...` keys, or an entry of an inline `dependencies`
/// table. Only the lines of that declaration are removed. Returns
/// `error.UnknownDependency` when `name` is not declared, and
/// `error.DependencyNotRemovable` when the edited text would not declare the
/// same other dependencies.
pub fn removeDeclaration(a: std.mem.Allocator, original: []const u8, name: []const u8) ![]u8 {
    var before = try manifest.Manifest.parse(a, original);
    defer before.deinit();
    if (findDependency(before.data.dependencies, name) == null) return error.UnknownDependency;

    var text = try a.dupe(u8, original);
    errdefer a.free(text);
    // Dotted keys declare one dependency over several statements; each pass
    // removes the statement the parser reports for it.
    var passes: usize = 0;
    while (passes < 64) : (passes += 1) {
        const range = (try declarationRange(text, name)) orelse break;
        const next = try std.mem.concat(a, u8, &.{ text[0..range.start], text[range.end..] });
        a.free(text);
        text = next;
    } else return error.DependencyNotRemovable;

    var after = manifest.Manifest.parse(a, text) catch return error.DependencyNotRemovable;
    defer after.deinit();
    if (!sameOtherDependencies(before.data.dependencies, after.data.dependencies, name) or
        !try sameTopLevelKeys(original, text)) return error.DependencyNotRemovable;
    return text;
}

const Range = struct { start: usize, end: usize };

/// The bytes that declare `name`, or null once nothing does.
fn declarationRange(text: []const u8, name: []const u8) !?Range {
    var document = try toml.Document.parse(text, null);
    defer document.deinit();
    const dependencies = toml.get(document.root(), "dependencies");
    const value = toml.get(dependencies, name);
    if (!toml.isTable(value)) return null;
    // An entry of an inline `dependencies = { ... }` table.
    if (try inlineTableStart(text, lineStart(text, dependencies.lineno), "dependencies")) |open| {
        return inlineEntryRange(text, open, name) orelse error.DependencyNotRemovable;
    }
    const start = lineStart(text, value.lineno) orelse return error.DependencyNotRemovable;
    const first = skipSpace(text, start);
    if (first < text.len and text[first] == '[') {
        if (first + 1 < text.len and text[first + 1] == '[') return error.DependencyNotRemovable;
        return tidy(text, .{ .start = start, .end = try tableEnd(text, start) });
    }
    return tidy(text, .{ .start = start, .end = try statementEnd(text, first) });
}

/// The end of a `[table]`: the end of its last key-value statement, leaving
/// blank lines and comments before the next table in place.
fn tableEnd(text: []const u8, header: usize) !usize {
    var end = lineEnd(text, header);
    var index = end;
    while (index < text.len) {
        const first = skipSpace(text, index);
        if (first >= text.len) break;
        switch (text[first]) {
            '\n', '\r', '#' => index = lineEnd(text, first),
            '[' => break,
            else => {
                end = try statementEnd(text, first);
                index = end;
            },
        }
    }
    return end;
}

/// The end of the key-value statement starting at `start`, after its newline:
/// strings, inline tables and arrays may span lines.
fn statementEnd(text: []const u8, start: usize) !usize {
    var index = start;
    var depth: usize = 0;
    while (index < text.len) {
        const ch = text[index];
        switch (ch) {
            '"', '\'' => index = try stringEnd(text, index),
            '#' => index = commentEnd(text, index),
            '{', '[' => {
                depth += 1;
                index += 1;
            },
            '}', ']' => {
                if (depth == 0) return error.DependencyNotRemovable;
                depth -= 1;
                index += 1;
            },
            '\n' => {
                index += 1;
                if (depth == 0) return index;
            },
            else => index += 1,
        }
    }
    if (depth != 0) return error.DependencyNotRemovable;
    return index;
}

/// The offset just after the string starting at `start`.
fn stringEnd(text: []const u8, start: usize) !usize {
    const quote = text[start];
    const triple = start + 2 < text.len and text[start + 1] == quote and text[start + 2] == quote;
    var index = start + @as(usize, if (triple) 3 else 1);
    while (index < text.len) {
        if (quote == '"' and text[index] == '\\') {
            index += 2;
            continue;
        }
        if (text[index] == quote) {
            if (!triple) return index + 1;
            if (index + 2 < text.len and text[index + 1] == quote and text[index + 2] == quote) {
                index += 3;
                // A closing delimiter may be preceded by up to two quotes of the content.
                while (index < text.len and text[index] == quote) : (index += 1) {}
                return index;
            }
        }
        if (!triple and text[index] == '\n') return error.DependencyNotRemovable;
        index += 1;
    }
    return error.DependencyNotRemovable;
}

fn commentEnd(text: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
}

/// The offset of the `{` of an inline table assigned to the key `key` by the
/// statement that starts on the line at `line_start`, or null when that line
/// holds a table header or another assignment.
fn inlineTableStart(text: []const u8, line_start: ?usize, key: []const u8) !?usize {
    const start = line_start orelse return null;
    const key_start = skipSpace(text, start);
    if (key_start >= text.len or text[key_start] == '[') return null;
    var index = key_start;
    while (index < text.len and text[index] != '=' and text[index] != '\n') {
        if (text[index] == '"' or text[index] == '\'') index = try stringEnd(text, index) else index += 1;
    }
    if (index >= text.len or text[index] != '=') return null;
    const written = std.mem.trim(u8, text[key_start..index], " \t");
    const unquoted = if (written.len >= 2 and (written[0] == '"' or written[0] == '\'') and written[written.len - 1] == written[0]) written[1 .. written.len - 1] else written;
    if (!std.mem.eql(u8, unquoted, key)) return null;
    index = skipSpace(text, index + 1);
    return if (index < text.len and text[index] == '{') index else null;
}

/// The entry `name = ...` (or `name.key = ...`) of the inline table opened
/// at `open`, with the comma that separates it from a neighbour.
fn inlineEntryRange(text: []const u8, open: usize, name: []const u8) ?Range {
    var index = open + 1;
    var previous_separator: ?usize = null;
    while (index < text.len) {
        index = skipLayout(text, index);
        if (index >= text.len or text[index] == '}') return null;
        const entry_start = index;
        const key = keyText(text, index) orelse return null;
        const value_end = inlineValueEnd(text, key.end) orelse return null;
        var after = skipLayout(text, value_end);
        const has_comma = after < text.len and text[after] == ',';
        if (has_comma) after += 1;
        if (firstKeyEquals(text[entry_start..key.end], name)) {
            if (has_comma) return .{ .start = entry_start, .end = skipLayout(text, after) };
            // The last entry takes the comma before it.
            return .{ .start = previous_separator orelse entry_start, .end = value_end };
        }
        if (!has_comma) return null;
        previous_separator = value_end;
        index = after;
    }
    return null;
}

const Key = struct { end: usize };

/// The key of an inline-table entry starting at `start`, up to its `=`.
fn keyText(text: []const u8, start: usize) ?Key {
    var index = start;
    while (index < text.len and text[index] != '=') {
        if (text[index] == '"' or text[index] == '\'') {
            index = stringEnd(text, index) catch return null;
        } else if (text[index] == '\n' or text[index] == '}' or text[index] == ',') {
            return null;
        } else index += 1;
    }
    if (index >= text.len) return null;
    return .{ .end = index };
}

/// The end of the value after the `=` at `equal`, before the comma or brace
/// that follows it.
fn inlineValueEnd(text: []const u8, equal: usize) ?usize {
    var index = equal + 1;
    var depth: usize = 0;
    var end = index;
    while (index < text.len) {
        const ch = text[index];
        switch (ch) {
            '"', '\'' => {
                index = stringEnd(text, index) catch return null;
                end = index;
            },
            '#' => index = commentEnd(text, index),
            '{', '[' => {
                depth += 1;
                index += 1;
            },
            '}', ']' => {
                if (depth == 0) return end;
                depth -= 1;
                index += 1;
                end = index;
            },
            ',' => {
                if (depth == 0) return end;
                index += 1;
            },
            ' ', '\t', '\r', '\n' => index += 1,
            else => {
                index += 1;
                end = index;
            },
        }
    }
    return null;
}

/// Whether the first segment of a possibly dotted, possibly quoted key is `name`.
fn firstKeyEquals(key: []const u8, name: []const u8) bool {
    const trimmed = std.mem.trim(u8, key, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (trimmed[0] == '"' or trimmed[0] == '\'') {
        const close = std.mem.indexOfScalarPos(u8, trimmed, 1, trimmed[0]) orelse return false;
        return std.mem.eql(u8, trimmed[1..close], name);
    }
    const end = std.mem.indexOfAny(u8, trimmed, ". \t") orelse trimmed.len;
    return std.mem.eql(u8, trimmed[0..end], name);
}

/// Extends a removed range over one blank line after it when a blank line or
/// the start of the file precedes it, so removing a table leaves one blank
/// line between its neighbours and none at the end of the file.
fn tidy(text: []const u8, range: Range) Range {
    const preceded_by_blank = range.start == 0 or (range.start >= 2 and text[range.start - 1] == '\n' and text[range.start - 2] == '\n');
    if (!preceded_by_blank) return range;
    // At the end of the file, the blank line before the range goes with it.
    if (range.end >= text.len) return .{ .start = if (range.start == 0) 0 else range.start - 1, .end = range.end };
    const first = skipSpace(text, range.end);
    if (first < text.len and text[first] == '\n') return .{ .start = range.start, .end = first + 1 };
    if (first + 1 < text.len and text[first] == '\r' and text[first + 1] == '\n') return .{ .start = range.start, .end = first + 2 };
    return range;
}

fn lineStart(text: []const u8, lineno: c_int) ?usize {
    if (lineno <= 0) return null;
    var line: c_int = 1;
    var index: usize = 0;
    while (line < lineno) : (line += 1) {
        index = (std.mem.indexOfScalarPos(u8, text, index, '\n') orelse return null) + 1;
    }
    return index;
}

fn lineEnd(text: []const u8, index: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, text, index, '\n')) |newline| newline + 1 else text.len;
}

fn skipSpace(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return index;
}

/// Skips whitespace, newlines and comments between inline-table entries.
fn skipLayout(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len) {
        switch (text[index]) {
            ' ', '\t', '\r', '\n' => index += 1,
            '#' => index = commentEnd(text, index),
            else => break,
        }
    }
    return index;
}

fn findDependency(dependencies: []const manifest.Dependency, name: []const u8) ?manifest.Dependency {
    for (dependencies) |dependency| if (std.mem.eql(u8, dependency.name, name)) return dependency;
    return null;
}

fn sameOtherDependencies(before: []const manifest.Dependency, after: []const manifest.Dependency, removed: []const u8) bool {
    if (after.len + 1 != before.len) return false;
    for (before) |dependency| {
        if (std.mem.eql(u8, dependency.name, removed)) continue;
        const kept = findDependency(after, dependency.name) orelse return false;
        if (!kept.source.eql(dependency.source)) return false;
    }
    return findDependency(after, removed) == null;
}

fn sameTopLevelKeys(before_text: []const u8, after_text: []const u8) !bool {
    var before = try toml.Document.parse(before_text, null);
    defer before.deinit();
    var after = try toml.Document.parse(after_text, null);
    defer after.deinit();
    const before_root = before.root();
    const after_root = after.root();
    for (0..toml.tableSize(before_root)) |i| {
        const key = toml.keyAt(before_root, i);
        if (std.mem.eql(u8, key, "dependencies")) continue;
        if (toml.get(after_root, key).type != toml.get(before_root, key).type) return false;
        if (toml.tableSize(toml.get(after_root, key)) != toml.tableSize(toml.get(before_root, key))) return false;
    }
    for (0..toml.tableSize(after_root)) |i| {
        const key = toml.keyAt(after_root, i);
        if (toml.get(before_root, key).type != toml.get(after_root, key).type) return false;
    }
    return true;
}

fn quoted(a: std.mem.Allocator, value: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

const InlinePosition = struct { close: usize, comma: bool };

// Locate the closing brace without rewriting existing TOML or its comments.
fn inlineDependencies(text: []const u8) !?InlinePosition {
    var document = try toml.Document.parse(text, null);
    defer document.deinit();
    const table = toml.get(document.root(), "dependencies");
    const span = document.span(table) orelse return null;
    const line = text[span.start..span.end];
    const equal = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    var index = span.start + equal + 1;
    while (index < text.len and std.ascii.isWhitespace(text[index])) : (index += 1) {}
    if (index == text.len or text[index] != '{') return null;
    var depth: usize = 0;
    var last: u8 = '{';
    while (index < text.len) {
        const ch = text[index];
        if (ch == '#') {
            while (index < text.len and text[index] != '\n') : (index += 1) {}
            continue;
        }
        if (ch == '"' or ch == '\'') {
            const triple = index + 2 < text.len and text[index + 1] == ch and text[index + 2] == ch;
            index += if (triple) @as(usize, 3) else 1;
            while (index < text.len) {
                if (ch == '"' and text[index] == '\\') {
                    index += 2;
                } else if (text[index] == ch and (!triple or (index + 2 < text.len and text[index + 1] == ch and text[index + 2] == ch))) {
                    index += if (triple) @as(usize, 3) else 1;
                    if (triple) while (index < text.len and text[index] == ch) : (index += 1) {};
                    break;
                } else index += 1;
            }
            last = ch;
            continue;
        }
        if (ch == '{') depth += 1;
        if (ch == '}') {
            depth -= 1;
            if (depth == 0) return .{ .close = index, .comma = last != '{' and last != ',' };
        }
        if (!std.ascii.isWhitespace(ch)) last = ch;
        index += 1;
    }
    return error.InvalidToml;
}
