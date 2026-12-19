//! `ss/pageEdit`: adds, duplicates, deletes and moves the page declarations of
//! the document that the editor shows.
const std = @import("std");
const ast = @import("ast");

const editor_edit = @import("../../editor/edit.zig");
const syntax = @import("../../syntax.zig");
const edit_response = @import("edit/response.zig");
const protocol = @import("../protocol.zig");
const lsp_state = @import("../state.zig");
const utils = @import("utils");

pub const Context = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    documents: *lsp_state.DocumentStore,
    active_editor_paths: *const std.StringHashMap(void),
    provider: *lsp_state.AnalysisProvider,
};

const Operation = enum { add, duplicate, delete, move };

pub fn result(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    const request = params orelse return try status(ctx, .rejected, "Missing page edit request.");
    if (request != .object) return try status(ctx, .rejected, "Invalid page edit request.");
    const request_object = &request.object;
    const doc_path = try protocol.docPathFromParams(ctx.allocator, params) orelse
        return try status(ctx, .unsupported, "Missing source document.");
    defer ctx.allocator.free(doc_path);
    if (!ctx.active_editor_paths.contains(doc_path)) {
        return try status(ctx, .unsupported, "The WYSIWYG editor is not active for this document.");
    }
    const operation = std.meta.stringToEnum(Operation, protocol.stringField(request_object, "operation") orelse "") orelse
        return try status(ctx, .rejected, "Unknown page operation.");

    const snapshot = try ctx.provider.forDocument(doc_path) orelse
        return try status(ctx, .unsupported, "No compiler snapshot is available.");
    const layout = if (snapshot.layout_output) |*value| value else return try status(ctx, .stale, edit_response.build_diagnostics_message);
    const editor = if (layout.editor) |*value| value else return try status(ctx, .unsupported, "The WYSIWYG editor is not active.");
    const requested_snapshot = protocol.stringField(request_object, "snapshot_id") orelse "";
    if (requested_snapshot.len == 0 or
        !std.mem.eql(u8, requested_snapshot, editor.model.snapshot_id) or
        snapshot.generation != ctx.documents.generation)
    {
        return try status(ctx, .stale, "The document changed before the page was edited.");
    }

    const target = try pageTarget(ctx, request_object, "page_id", editor, doc_path) orelse
        return try status(ctx, .unsupported, "This page is not declared in the document that the editor shows.");
    const before = if (operation == .move and protocol.intField(request_object, "before_page_id") != null)
        try pageTarget(ctx, request_object, "before_page_id", editor, doc_path) orelse
            return try status(ctx, .unsupported, "The page to move before is not declared in this document.")
    else
        null;

    const source = ctx.documents.sourceForPath(doc_path) orelse
        return try status(ctx, .unsupported, "The source document is unavailable.");
    var module = syntax.parseWithSourceName(ctx.allocator, source, doc_path) catch
        return try status(ctx, .stale, "The source document can no longer be parsed.");
    defer module.deinit(ctx.allocator);
    const page = declaration(&module, target.page) orelse
        return try status(ctx, .stale, "The page changed before it was edited.");
    const block = pageBlock(source, page.span);

    var edits = std.ArrayList(editor_edit.TextEdit).empty;
    defer {
        for (edits.items) |*edit| edit.deinit(ctx.allocator);
        edits.deinit(ctx.allocator);
    }
    switch (operation) {
        .add, .duplicate => {
            const name = try freshName(ctx.allocator, source, if (operation == .add) "new_page" else page.name);
            defer ctx.allocator.free(name);
            const text = if (operation == .add)
                try std.fmt.allocPrint(ctx.allocator, "\n\npage {s}\nend", .{name})
            else blk: {
                const name_span = page.name_span orelse return try status(ctx, .unsupported, "This page has no name to copy.");
                break :blk try std.fmt.allocPrint(ctx.allocator, "\n\n{s}{s}{s}", .{
                    source[block.start..name_span.start],
                    name,
                    source[name_span.end..block.end],
                });
            };
            try edits.append(ctx.allocator, .{ .start = block.end, .end = block.end, .text = text });
        },
        .delete => {
            if (module.pages.items.len <= 1) return try status(ctx, .rejected, "A document keeps at least one page.");
            if (referencedOutside(source, page.name, block)) {
                return try status(ctx, .rejected, "Another part of the document refers to this page by name. Remove that reference before deleting it.");
            }
            try edits.append(ctx.allocator, .{ .start = block.start, .end = removalEnd(source, block.end), .text = try ctx.allocator.dupe(u8, "") });
        },
        .move => {
            const text = source[block.start..block.end];
            if (before) |before_target| {
                const destination = declaration(&module, before_target.page) orelse
                    return try status(ctx, .stale, "The page to move before changed.");
                const at = pageBlock(source, destination.span).start;
                if (at == block.start or at == removalEnd(source, block.end)) return try status(ctx, .rejected, "The page is already there.");
                try edits.append(ctx.allocator, .{ .start = at, .end = at, .text = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n", .{text}) });
            } else {
                const last = module.pages.items[module.pages.items.len - 1].span;
                const at = pageBlock(source, last).end;
                if (at == block.end) return try status(ctx, .rejected, "The page is already there.");
                try edits.append(ctx.allocator, .{ .start = at, .end = at, .text = try std.fmt.allocPrint(ctx.allocator, "\n\n{s}", .{text}) });
            }
            try edits.append(ctx.allocator, .{ .start = block.start, .end = removalEnd(source, block.end), .text = try ctx.allocator.dupe(u8, "") });
            std.mem.sort(editor_edit.TextEdit, edits.items, {}, struct {
                fn lessThan(_: void, a: editor_edit.TextEdit, b: editor_edit.TextEdit) bool {
                    return a.start < b.start;
                }
            }.lessThan);
        },
    }
    const uri = try protocol.uriFromPath(ctx.allocator, doc_path);
    defer ctx.allocator.free(uri);
    return try edit_response.workspaceEditOnlyJson(ctx.allocator, uri, source, edits.items);
}

fn pageTarget(ctx: *Context, request: anytype, field: []const u8, editor: anytype, doc_path: []const u8) !?@TypeOf(editor.model.pageEditingTarget(0).?) {
    _ = ctx;
    const id = protocol.intField(request, field) orelse return null;
    if (id < 0 or id > std.math.maxInt(u32)) return null;
    const target = editor.model.pageEditingTarget(@intCast(id)) orelse return null;
    if (!std.mem.eql(u8, target.path, doc_path)) return null;
    return target;
}

fn status(ctx: *Context, value: edit_response.Status, message: []const u8) ![]u8 {
    return edit_response.statusJson(ctx.allocator, value, message);
}

/// The declaration that a page of the snapshot came from. The pages of a
/// staged declaration share it.
fn declaration(module: *const ast.Module, span: editor_edit.ByteSpan) ?*const ast.PageDecl {
    for (module.pages.items) |*page| {
        if (page.span.start == span.start and page.span.end == span.end) return page;
    }
    return null;
}

/// The page's lines: from the start of its first line, with the comment lines
/// directly above it, to the end of its last line.
fn pageBlock(source: []const u8, span: ast.Span) editor_edit.ByteSpan {
    var start = lineStart(source, span.start);
    while (start > 0) {
        const previous = lineStart(source, start - 1);
        const line = std.mem.trim(u8, source[previous .. start - 1], " \t\r");
        if (!std.mem.startsWith(u8, line, ";;")) break;
        start = previous;
    }
    const end = std.mem.trimEnd(u8, source[0..span.end], " \t\r\n").len;
    return .{ .start = start, .end = end };
}

/// Where a removed page block ends: its line break, and one blank line after
/// it, so that the pages around it keep one blank line between them.
fn removalEnd(source: []const u8, end: usize) usize {
    var at = end;
    for (0..2) |_| {
        var probe = at;
        while (probe < source.len and (source[probe] == ' ' or source[probe] == '\t' or source[probe] == '\r')) probe += 1;
        if (probe >= source.len or source[probe] != '\n') break;
        at = probe + 1;
    }
    return at;
}

fn lineStart(source: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |newline| newline + 1 else 0;
}

/// A page name that occurs nowhere in the source as a word.
fn freshName(allocator: std.mem.Allocator, source: []const u8, base: []const u8) ![]u8 {
    const stem = if (std.mem.eql(u8, base, "new_page")) base else try std.fmt.allocPrint(allocator, "{s}_copy", .{base});
    defer if (stem.ptr != base.ptr) allocator.free(stem);
    if (!containsWord(source, stem)) return allocator.dupe(u8, stem);
    var index: usize = 2;
    while (true) : (index += 1) {
        const candidate = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ stem, index });
        if (!containsWord(source, candidate)) return candidate;
        allocator.free(candidate);
    }
}

fn containsWord(source: []const u8, word: []const u8) bool {
    return wordAt(source, word, 0, source.len) != null;
}

fn referencedOutside(source: []const u8, word: []const u8, block: editor_edit.ByteSpan) bool {
    return wordAt(source, word, 0, block.start) != null or wordAt(source, word, block.end, source.len) != null;
}

fn wordAt(source: []const u8, word: []const u8, from: usize, to: usize) ?usize {
    var at = from;
    while (std.mem.indexOfPos(u8, source[0..to], at, word)) |found| {
        const before_ok = found == 0 or !isWordByte(source[found - 1]);
        const after = found + word.len;
        const after_ok = after >= source.len or !isWordByte(source[after]);
        if (before_ok and after_ok) return found;
        at = found + 1;
    }
    return null;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}
