const std = @import("std");

const base = @import("base.zig");
const placed = @import("insertion.zig").placed;

pub fn insert(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_span: base.ByteSpan,
    first_constraint_start: ?usize,
    binding: []const u8,
    icon_source: []const u8,
    bounds: base.Bounds,
    color: []const u8,
) !?base.Result {
    const constructor = try std.fmt.allocPrint(allocator, "icon!(\"{s}\", with {{ tint = c\"{s}\" }})", .{ icon_source, color });
    defer allocator.free(constructor);
    return placed(allocator, source, page_span, first_constraint_start, .{
        .binding = binding,
        .constructor = constructor,
        .bounds = bounds,
        .size = .constraints,
    });
}
