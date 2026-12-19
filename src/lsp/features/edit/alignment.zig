//! Resolves the alignment a snap in the editor asks for: which anchor of the
//! moved placement to hold to which anchor of the page or of another
//! placement on the same page.

const std = @import("std");
const core = @import("core");

const editor_edit = @import("../../../editor/edit.zig");
const editor_snapshot = @import("../../../editor/snapshot.zig");
const protocol = @import("../../protocol.zig");

const LayoutReport = core.layout.conflicts.Report;

pub const Resolution = union(enum) {
    aligned: editor_edit.Alignment,
    rejected: []const u8,
};

const horizontal_anchors = [_][]const u8{ "left", "center_x", "right" };
const vertical_anchors = [_][]const u8{ "top", "center_y", "bottom" };

pub fn resolve(
    report: *const LayoutReport,
    editor: *const editor_snapshot.Model,
    spec: *const protocol.JsonObject,
    axis: core.Axis,
    node_id: core.NodeId,
    page_id: core.NodeId,
) !Resolution {
    const anchors: []const []const u8 = if (axis == .horizontal) &horizontal_anchors else &vertical_anchors;
    const target_anchor = anchorNamed(anchors, protocol.stringField(spec, "anchor")) orelse
        return .{ .rejected = "The alignment names an anchor of the wrong axis." };
    const source_anchor = anchorNamed(anchors, protocol.stringField(spec, "source_anchor")) orelse
        return .{ .rejected = "The alignment names an anchor of the wrong axis." };
    const source_id = protocol.intField(spec, "source_node_id") orelse return .{ .aligned = .{
        .target_anchor = target_anchor,
        .source = "page",
        .source_anchor = source_anchor,
    } };
    const source_node = std.math.cast(core.NodeId, source_id) orelse
        return .{ .rejected = "The placement to align to no longer exists." };
    const source = report.objectById(source_node) orelse
        return .{ .rejected = "The placement to align to no longer exists." };
    if (source.page_id != page_id) return .{ .rejected = "The placement to align to is on another page." };
    const binding = editor.bindingForNode(source_node) orelse
        return .{ .rejected = "The placement to align to has no name this page can use." };
    if (dependsOn(report, source_node, node_id, axis)) {
        return .{ .rejected = "The placement to align to is placed from this one." };
    }
    return .{ .aligned = .{
        .target_anchor = target_anchor,
        .source = binding,
        .source_anchor = source_anchor,
    } };
}

fn anchorNamed(anchors: []const []const u8, name: ?[]const u8) ?[]const u8 {
    const value = name orelse return null;
    for (anchors) |anchor| if (std.mem.eql(u8, anchor, value)) return anchor;
    return null;
}

/// Whether `node`'s position on `axis` follows `dependency`'s, through the
/// relations the layout solved, explicit or automatic.
fn dependsOn(report: *const LayoutReport, node: core.NodeId, dependency: core.NodeId, axis: core.Axis) bool {
    var pending: [64]core.NodeId = undefined;
    var visited: [64]core.NodeId = undefined;
    var pending_len: usize = 1;
    var visited_len: usize = 0;
    pending[0] = node;
    while (pending_len > 0) {
        pending_len -= 1;
        const current = pending[pending_len];
        if (current == dependency) return true;
        if (std.mem.indexOfScalar(core.NodeId, visited[0..visited_len], current) != null) continue;
        // A chain longer than the bounds counts as dependent, which only
        // keeps the alignment from being written.
        if (visited_len == visited.len) return true;
        visited[visited_len] = current;
        visited_len += 1;
        for (report.relations) |relation| {
            if (relation.target_node != current or relation.axis != axis) continue;
            const source = switch (relation.source) {
                .page => continue,
                .node => |value| value.node_id,
            };
            if (pending_len == pending.len) return true;
            pending[pending_len] = source;
            pending_len += 1;
        }
    }
    return false;
}
