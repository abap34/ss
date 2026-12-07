const std = @import("std");
const ast = @import("ast");

const editor_edit = @import("../../../editor/edit.zig");
const syntax = @import("../../../syntax.zig");
const Endpoint = ast.ConstraintDecl.Syntax;

pub const invalid_width_message = std.fmt.comptimePrint(
    "The width of a placement must be at least {d} points and stay inside the page.",
    .{editor_edit.minimum_component_width},
);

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

