const std = @import("std");

const base = @import("base.zig");
const relation = @import("../relation.zig");

pub const Placement = struct {
    binding: []const u8,
    /// The call that makes the placed value.
    constructor: []const u8,
    bounds: base.Bounds,
    /// Whether the constructor call gives the size already, or constraints
    /// on the binding do.
    size: enum { constructor, constraints },
};

/// Binds a new placement on a page and puts it at its bounds. The lines go
/// before the page's first constraint, or at its end without one. Null when
/// the page has neither.
pub fn placed(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_span: base.ByteSpan,
    first_constraint_start: ?usize,
    placement: Placement,
) !?base.Result {
    const at = if (first_constraint_start) |start|
        if (start >= page_span.start and start <= page_span.end and start <= source.len)
            base.lineStartAt(source, start, page_span.start)
        else
            return null
    else
        base.pageEndLineStart(source, page_span) orelse return null;
    const indent = base.pageBodyIndent(source, page_span, at);
    const binding = placement.binding;
    const bounds = placement.bounds;

    var text = std.ArrayList(u8).empty;
    defer text.deinit(allocator);
    try text.print(allocator, "{s}let {s} = {s}\n", .{ indent, binding, placement.constructor });
    if (placement.size == .constraints) {
        for ([_][]const u8{ "width", "height" }, [_]f64{ bounds.width, bounds.height }) |dimension, value| {
            const literal = try relation.numericLiteral(allocator, value);
            defer allocator.free(literal);
            try text.print(allocator, "{s}~!~ {s}.{s} == {s}\n", .{ indent, binding, dimension, literal });
        }
    }
    for ([_][]const u8{ "left", "top" }, [_]f64{ bounds.x, -bounds.y }) |anchor, offset| {
        try relation.appendNumeric(allocator, &text, true, indent, binding, anchor, "page", anchor, offset);
        try text.append(allocator, '\n');
    }

    const edits = try allocator.alloc(base.TextEdit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{ .start = at, .end = at, .text = try text.toOwnedSlice(allocator) };
    return .{ .edits = edits };
}
