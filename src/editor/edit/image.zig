const std = @import("std");

const base = @import("base.zig");
const placed = @import("insertion.zig").placed;

/// Inserts a placed `image!` for an asset path relative to the project's
/// asset base directory, sized and positioned on the page like an icon.
pub fn insert(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_span: base.ByteSpan,
    first_constraint_start: ?usize,
    binding: []const u8,
    image_path: []const u8,
    bounds: base.Bounds,
) !?base.Result {
    if (!validPathLiteral(image_path)) return error.InvalidImagePath;
    const constructor = try std.fmt.allocPrint(allocator, "image!(\"{s}\")", .{image_path});
    defer allocator.free(constructor);
    return placed(allocator, source, page_span, first_constraint_start, .{
        .binding = binding,
        .constructor = constructor,
        .bounds = bounds,
        .size = .constraints,
    });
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
