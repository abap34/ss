const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const editor_edit = @import("../../../editor/edit.zig");
const syntax = @import("../../../syntax.zig");
const Endpoint = ast.ConstraintDecl.Syntax;

pub const invalid_width_message = std.fmt.comptimePrint(
    "The width of a placement must be at least {d} points and stay inside the page.",
    .{editor_edit.minimum_component_width},
);

/// The width to fix along with a move by `dx` and `dy`, or null when the
/// placement can keep an automatic one. An automatic width is the space the
/// position leaves inside the page margins, so a horizontal move changes it.
/// That is fine for text that starts at the left: it wraps in the new space.
/// It is not where the change would put the placement somewhere else than it
/// was dropped, or leave it no room.
pub fn heldByMove(
    report: *const core.layout.conflicts.Report,
    node_id: core.NodeId,
    dx: f64,
    dy: f64,
    keeps_relations: bool,
) ?f64 {
    const tolerance: f64 = core.layout.graph.ConstraintTolerance;
    if (@abs(dx) < tolerance) return null;
    const object = report.objectById(node_id) orelse return null;
    if (!object.width_follows_position) return null;
    const width: f64 = object.width;
    const remaining = width - dx;

    // The height changes with the lines, so only the top left corner stays put.
    var follows_height = false;
    if (keeps_relations) for (report.relations) |relation| {
        if (relation.target_node != node_id or relation.role != .position) continue;
        switch (relation.axis) {
            .horizontal => if (relation.target_anchor != .left) return width,
            .vertical => if (relation.target_anchor != .top or
                (relation.kind == .fallback and @abs(dy) < tolerance))
            {
                follows_height = true;
            },
        }
    };

    if (object.ink_bounds) |ink| {
        const end: f64 = ink.x + ink.width;
        // Centered or right-aligned contents move with the width.
        if (ink.x > width * filling_margin and ink.x + 1 >= width - end) return width;
        // Contents ending in the left half are not wrapped: any width they fit
        // in draws them the same.
        if (end <= width / 2) return if (remaining < end) width else null;
    }
    return if (follows_height or remaining < width / 2) width else null;
}

/// The part of the width that lines filling it may leave free at the left,
/// for padding and the side bearing of the first letter.
const filling_margin: f64 = 0.05;

pub fn existingUpdate(
    allocator: std.mem.Allocator,
    source: []const u8,
    path: []const u8,
    page_span: editor_edit.ByteSpan,
    binding: []const u8,
) !?editor_edit.ExistingWidthUpdate {
    var module = syntax.parseWithSourceName(allocator, source, path) catch return null;
    defer module.deinit(allocator);
    const page = sourcePage(&module, page_span) orelse return null;
    var latest: ?editor_edit.ExistingWidthUpdate = null;
    for (page.statements.items) |statement| {
        const constraint = switch (statement.kind) {
            .constrain => |value| value,
            else => continue,
        };
        if (constraint.action != .update) continue;
        const spans = constraint.syntax orelse continue;
        const target = Endpoint.endpoint(source, spans.target) orelse continue;
        if (!std.mem.eql(u8, target.object, binding)) continue;
        if (std.mem.eql(u8, target.member, "width")) {
            // `~!~ item.width == N`; a width that follows another extent is not a literal.
            if (spans.source != null) continue;
            const offset = spans.offset orelse continue;
            latest = .{
                .value = .{ .start = offset.start, .end = offset.end },
                .direct_dimension = true,
            };
            continue;
        }
        // `~!~ item.right == item.left + N`
        if (!std.mem.eql(u8, target.member, "right")) continue;
        const source_span = spans.source orelse continue;
        const source_endpoint = Endpoint.endpoint(source, source_span) orelse continue;
        if (!std.mem.eql(u8, source_endpoint.object, binding) or !std.mem.eql(u8, source_endpoint.member, "left")) continue;
        const offset: ast.Span = spans.offset orelse .{
            .start = source_span.end,
            .end = source_span.end,
        };
        latest = .{
            .value = .{ .start = offset.start, .end = offset.end },
            .direct_dimension = false,
        };
    }
    return latest;
}

fn sourcePage(module: *const ast.Module, span: editor_edit.ByteSpan) ?*const ast.PageDecl {
    for (module.pages.items) |*page| {
        if (page.span.start == span.start and page.span.end == span.end) return page;
    }
    return null;
}

