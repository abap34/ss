const std = @import("std");

const base = @import("base.zig");
const icon = @import("icon.zig");
const relation = @import("../relation.zig");

pub const Bounds = icon.Bounds;

/// Inserts a placed `image!` for an asset path relative to the project's
/// asset base directory, sized and positioned on the page like an icon.
pub fn insert(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_span: base.ByteSpan,
    first_constraint_start: ?usize,
    binding: []const u8,
    image_path: []const u8,
    bounds: Bounds,
) !?base.Result {
    if (!validPathLiteral(image_path)) return error.InvalidImagePath;
    const insertion = if (first_constraint_start) |start|
        if (start >= page_span.start and start <= page_span.end and start <= source.len)
            base.lineStartAt(source, start, page_span.start)
        else
            return null
    else
        base.pageEndLineStart(source, page_span) orelse return null;
    const indent = base.pageBodyIndent(source, page_span, insertion);
    const width = try relation.numericLiteral(allocator, bounds.width);
    defer allocator.free(width);
    const height = try relation.numericLiteral(allocator, bounds.height);
    defer allocator.free(height);

    var text = std.ArrayList(u8).empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, indent);
    try text.appendSlice(allocator, "let ");
    try text.appendSlice(allocator, binding);
    try text.appendSlice(allocator, " = image!(\"");
    try text.appendSlice(allocator, image_path);
    try text.appendSlice(allocator, "\")\n");
    for ([_][]const u8{ "width", "height" }, [_][]const u8{ width, height }) |dimension, value| {
        try text.appendSlice(allocator, indent);
        try text.appendSlice(allocator, "~!~ ");
        try text.appendSlice(allocator, binding);
        try text.append(allocator, '.');
        try text.appendSlice(allocator, dimension);
        try text.appendSlice(allocator, " == ");
        try text.appendSlice(allocator, value);
        try text.append(allocator, '\n');
    }
    try relation.appendNumeric(allocator, &text, true, indent, binding, "left", "page", "left", bounds.x);
    try text.append(allocator, '\n');
    try relation.appendNumeric(allocator, &text, true, indent, binding, "top", "page", "top", -bounds.y);
    try text.append(allocator, '\n');

    const edits = try allocator.alloc(base.TextEdit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{
        .start = insertion,
        .end = insertion,
        .text = try text.toOwnedSlice(allocator),
    };
    return .{ .edits = edits };
}

/// The path is emitted verbatim inside a string literal, so it must not need
/// escaping: no quotes, backslashes, or control characters.
pub fn validPathLiteral(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024) return false;
    if (path[0] == '/') return false;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '"' or byte == '\\') return false;
    }
    return true;
}
