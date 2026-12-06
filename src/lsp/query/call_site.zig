//! The call whose argument list contains a source position. Editing
//! queries read tokens rather than the parsed tree, so an unfinished call
//! such as `f(1, width = ` still has a call site.
const std = @import("std");
const ast = @import("ast");
const utils = @import("utils");
const scanner = @import("../../syntax/scanner.zig");
const types = @import("types.zig");

pub const CallSite = struct {
    callee: ast.CallableName,
    /// The offset of the opening parenthesis.
    open: usize,
    /// The names of the arguments before the one at the position; null for
    /// positional ones.
    previous: []const ?[]const u8,
    /// The name of the argument at the position, once `name =` is written.
    name: ?[]const u8,
    /// The identifier being typed where the argument at the position starts,
    /// which may still become an argument name.
    prefix: ?utils.source.ByteSpan,

    pub fn deinit(self: *CallSite, allocator: std.mem.Allocator) void {
        allocator.free(self.previous);
    }

    pub fn index(self: CallSite) usize {
        return self.previous.len;
    }

    /// Whether an earlier argument fills `parameter`.
    pub fn fills(self: CallSite, parameters: []const types.ParameterFact, parameter: usize) bool {
        for (self.previous, 0..) |name, position| {
            if (name) |given| {
                if (std.mem.eql(u8, given, parameters[parameter].name)) return true;
            } else if (position == parameter) return true;
        }
        return false;
    }

    /// The parameter the argument at the position fills, by the binding
    /// rules of `language/arguments.zig`: a named argument fills its
    /// parameter, a positional one the next position, and an argument after
    /// a named one the first parameter that is still unfilled.
    pub fn activeParameter(self: CallSite, parameters: []const types.ParameterFact, variadic: bool) ?usize {
        if (self.name) |name| {
            for (parameters, 0..) |parameter, position| if (std.mem.eql(u8, parameter.name, name)) return position;
            return null;
        }
        var named = false;
        for (self.previous) |name| named = named or name != null;
        if (!named) {
            if (self.index() < parameters.len) return self.index();
            return if (variadic and parameters.len != 0) parameters.len - 1 else null;
        }
        for (parameters, 0..) |_, position| if (!self.fills(parameters, position)) return position;
        return null;
    }
};

const Frame = struct {
    open: usize,
    closer: u8,
    callee: ?ast.CallableName,
    names: std.ArrayList(?[]const u8) = .empty,
    /// The first two tokens of the current argument.
    first: ?scanner.Token = null,
    second: ?scanner.Token = null,
};

pub fn at(allocator: std.mem.Allocator, source: []const u8, offset: usize, budget: ?types.QueryBudget) !?CallSite {
    var frames = std.ArrayList(Frame).empty;
    defer {
        for (frames.items) |*frame| frame.names.deinit(allocator);
        frames.deinit(allocator);
    }
    var tokens = scanner.tokens(source);
    var recent: [3]?scanner.Token = .{ null, null, null };
    var following: ?scanner.Token = null;
    while (tokens.nextWithPunctuation()) |token| {
        if (budget) |value| if (value.expired()) return null;
        if (token.span.start >= offset) {
            following = token;
            break;
        }
        const text = source[token.span.start..token.span.end];
        const opens: ?u8 = if (token.kind == .punctuation and text.len == 1) switch (text[0]) {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            else => null,
        } else null;
        if (opens) |closer| {
            try frames.append(allocator, .{ .open = token.span.start, .closer = closer, .callee = if (closer == ')') callee(source, recent) else null });
        } else if (token.kind == .punctuation and text.len == 1 and frames.items.len != 0 and text[0] == frames.items[frames.items.len - 1].closer) {
            var frame = frames.pop().?;
            frame.names.deinit(allocator);
        } else if (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (token.kind == .punctuation and std.mem.eql(u8, text, ",")) {
                try frame.names.append(allocator, argumentName(source, frame.*));
                frame.first = null;
                frame.second = null;
            } else if (frame.first == null) {
                frame.first = token;
            } else if (frame.second == null) {
                frame.second = token;
            }
        }
        recent = .{ recent[1], recent[2], token };
    }
    const frame = if (frames.items.len != 0) &frames.items[frames.items.len - 1] else return null;
    const name = frame.callee orelse return null;
    // Read the rest of a name the position is within, as in `wid|th = 1`.
    var current = frame.*;
    while (current.second == null) {
        const token = following orelse break;
        const text = source[token.span.start..token.span.end];
        if (token.kind == .punctuation and text.len == 1 and std.mem.indexOfScalar(u8, ",()[]{}", text[0]) != null) break;
        if (current.first == null) current.first = token else current.second = token;
        following = tokens.nextWithPunctuation();
    }
    const prefix: ?utils.source.ByteSpan = if (frame.first) |first| blk: {
        if (frame.second != null or first.kind != .identifier or first.span.end < offset) break :blk null;
        break :blk .{ .start = first.span.start, .end = offset };
    } else .{ .start = offset, .end = offset };
    return .{
        .callee = name,
        .open = frame.open,
        .previous = try frame.names.toOwnedSlice(allocator),
        .name = argumentName(source, current),
        .prefix = prefix,
    };
}

/// `name =` at the start of an argument, but not `name ==`.
fn argumentName(source: []const u8, frame: Frame) ?[]const u8 {
    const first = frame.first orelse return null;
    const second = frame.second orelse return null;
    if (first.kind != .identifier or second.kind != .punctuation) return null;
    if (!std.mem.eql(u8, source[second.span.start..second.span.end], "=")) return null;
    return source[first.span.start..first.span.end];
}

/// The callee written directly before an opening parenthesis: a name or
/// `alias::name`, not a keyword.
fn callee(source: []const u8, recent: [3]?scanner.Token) ?ast.CallableName {
    const name = recent[2] orelse return null;
    if (name.kind != .identifier) return null;
    const text = source[name.span.start..name.span.end];
    if (scanner.isKeyword(text)) return null;
    var result = ast.CallableName.bare(text);
    result.name_span = name.span;
    if (recent[1]) |separator| if (separator.kind == .operator and std.mem.eql(u8, source[separator.span.start..separator.span.end], "::")) {
        if (recent[0]) |alias| if (alias.kind == .identifier) {
            result.qualifier = source[alias.span.start..alias.span.end];
        };
    };
    return result;
}
