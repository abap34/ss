const Workspace = @import("workspace.zig").Workspace;
const std = @import("std");
const model = @import("model");
const fields = @import("../core/fields.zig");
const settings = @import("../core/settings.zig");
const render_policy = @import("../core/render_policy.zig");
const render_paint = @import("../core/render_paint.zig");
const placement = @import("../core/placement.zig");
const graph = @import("graph.zig");
const metrics = @import("metrics.zig");

const Node = model.Node;
const NodeId = model.NodeId;
const Axis = model.Axis;

const OverflowDiagnostic = struct {
    node_id: NodeId,
    origin: ?model.SourceOrigin,
    policy: OverflowPolicy,
    overflow_left: f32,
    overflow_right: f32,
    overflow_top: f32,
    overflow_bottom: f32,
};

const FrameRequirement = model.LayoutMeasurement;

const FixedAxes = struct {
    horizontal: bool,
    vertical: bool,
};

const VisualFrame = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

pub fn collectPageDiagnostics(state: *Workspace, page_id: NodeId, child_ids: []const NodeId, measurement_cache: *metrics.MeasurementCache) !void {
    var overflows = std.ArrayList(OverflowDiagnostic).empty;
    defer overflows.deinit(state.allocator);

    // Overflow is measured against the solved page frame.
    const page = state.frame(page_id).*;
    for (child_ids) |child_id| {
        const node = state.source.getNode(child_id) orelse return error.UnknownNode;

        if (!state.frame(node.id).*.x_set or !state.frame(node.id).*.y_set) {
            continue;
        }

        const requirement = try frameRequirement(state, node, measurement_cache);
        state.measurement(node.id).* = requirement;
        if (pageVisualFrame(state, node, requirement)) |visual| {
            const visual_top = visual.y + visual.height;
            const visual_bottom = visual.y;

            const overflow_left = @max(@as(f32, 0.0), page.x - visual.x);
            const overflow_right = @max(@as(f32, 0.0), visual.x + visual.width - (page.x + page.width));
            const overflow_bottom = @max(@as(f32, 0.0), page.y - visual_bottom);
            const overflow_top = @max(@as(f32, 0.0), visual_top - (page.y + page.height));

            if (overflow_left > graph.ConstraintTolerance or overflow_right > graph.ConstraintTolerance or overflow_bottom > graph.ConstraintTolerance or overflow_top > graph.ConstraintTolerance) {
                const policy = overflowPolicy(state, page_id);
                switch (policy) {
                    .ignore => {},
                    .warn, .@"error" => try appendOverflowDiagnostic(state.allocator, &overflows, .{
                        .node_id = child_id,
                        .origin = node.origin,
                        .policy = policy,
                        .overflow_left = overflow_left,
                        .overflow_right = overflow_right,
                        .overflow_top = overflow_top,
                        .overflow_bottom = overflow_bottom,
                    }),
                }
            }
        }

        // A display wrapper shares its frame with the content it displays,
        // which is checked in its place and reported on the wrapper.
        if (isFrameSharingWrapper(state, node)) continue;
        if (requirement) |measured| {
            const fixed_axes = fixedAxesForNode(state, child_id);
            const owner = frameOwner(state, child_id);
            const overflow_width = if (fixed_axes.horizontal)
                @max(@as(f32, 0.0), measured.width - state.frame(node.id).*.width)
            else
                0;
            const overflow_height = if (fixed_axes.vertical)
                @max(@as(f32, 0.0), measured.height - state.frame(node.id).*.height)
            else
                0;
            if (overflow_width > graph.ConstraintTolerance or overflow_height > graph.ConstraintTolerance) {
                switch (overflowPolicy(state, page_id)) {
                    .ignore => {},
                    .warn => try state.addLayoutWarning(page_id, owner, .{ .content_overflow = .{
                        .required_width = measured.width,
                        .frame_width = state.frame(node.id).*.width,
                        .overflow_width = overflow_width,
                        .required_height = measured.height,
                        .frame_height = state.frame(node.id).*.height,
                        .overflow_height = overflow_height,
                    } }),
                    .@"error" => try state.addLayoutError(page_id, owner, .{ .content_overflow = .{
                        .required_width = measured.width,
                        .frame_width = state.frame(node.id).*.width,
                        .overflow_width = overflow_width,
                        .required_height = measured.height,
                        .frame_height = state.frame(node.id).*.height,
                        .overflow_height = overflow_height,
                    } }),
                }
            }
        }
    }

    for (overflows.items) |overflow| {
        const data: model.Diagnostic.Data = .{ .page_overflow = .{
            .overflow_left = overflow.overflow_left,
            .overflow_right = overflow.overflow_right,
            .overflow_top = overflow.overflow_top,
            .overflow_bottom = overflow.overflow_bottom,
        } };
        switch (overflow.policy) {
            .ignore => {},
            .warn => try state.addLayoutWarning(page_id, overflow.node_id, data),
            .@"error" => try state.addLayoutError(page_id, overflow.node_id, data),
        }
    }
}

fn frameRequirement(state: *Workspace, node: *const Node, measurement_cache: *metrics.MeasurementCache) !?FrameRequirement {
    if (!shouldCheckContentOverflow(node)) return null;
    if (try metrics.frameConstrainedMeasurement(state, node, state.frame(node.id).*, measurement_cache)) |measured| {
        if (measured.width > 0 and measured.height > 0) {
            return measured;
        }
    }
    return .{
        .width = if (metrics.shouldWrapNode(state, node))
            state.frame(node.id).*.width
        else
            try metrics.intrinsicWidth(state, node, measurement_cache),
        .height = try metrics.intrinsicHeight(state, node, state.frame(node.id).*, measurement_cache),
    };
}

fn fixedAxesForNode(state: *Workspace, node_id: NodeId) FixedAxes {
    return .{
        .horizontal = axisFrameFixedByUserConstraints(state, node_id, .horizontal),
        .vertical = axisFrameFixedByUserConstraints(state, node_id, .vertical),
    };
}

// Constraints on a display wrapper fix the frame of the content it wraps, so
// the constraints of every wrapper sharing the node's frame count.
fn axisFrameFixedByUserConstraints(state: *Workspace, node_id: NodeId, axis: Axis) bool {
    var has_start = false;
    var has_end = false;
    var has_center = false;

    var current: ?NodeId = node_id;
    while (current) |frame_node| : (current = frameSharingWrapper(state, frame_node)) {
        for (state.source.constraints.active.items) |constraint| {
            if (constraint.target_node != frame_node) continue;
            if (graph.anchorAxis(constraint.target_anchor) != axis) continue;

            switch (graph.classifySelfConstraint(constraint, axis)) {
                .size, .relative_size => return true,
                .none => {},
                .tautology, .conflict => continue,
            }

            switch (constraint.target_anchor) {
                .left, .bottom => has_start = true,
                .right, .top => has_end = true,
                .center_x, .center_y => has_center = true,
            }
        }
    }

    return (has_start and has_end) or
        (has_start and has_center) or
        (has_end and has_center);
}

/// The expanded display placement whose only child is `node_id`. Layout gives
/// such a wrapper and its display child one frame (`groups.zig`).
fn frameSharingWrapper(state: *Workspace, node_id: NodeId) ?NodeId {
    const node = state.source.getNode(node_id) orelse return null;
    const node_placement = node.placement orelse return null;
    const parent = state.source.getNode(node_placement.parent_id) orelse return null;
    if (!isFrameSharingWrapper(state, parent)) return null;
    return if (parent.placement.?.display.expanded.child == node_id) parent.id else null;
}

fn isFrameSharingWrapper(state: *Workspace, node: *const Node) bool {
    const node_placement = node.placement orelse return false;
    if (node_placement.display != .expanded) return false;
    const children = state.source.childrenOf(node.id) orelse return false;
    return children.len == 1 and children[0] == node_placement.display.expanded.child;
}

/// The outermost placement whose frame `node_id` shares: the one the author
/// constrained, and so the one a frame diagnostic names.
fn frameOwner(state: *Workspace, node_id: NodeId) NodeId {
    var owner = node_id;
    while (frameSharingWrapper(state, owner)) |wrapper| owner = wrapper;
    return owner;
}

fn pageVisualFrame(state: *Workspace, node: *const Node, requirement: ?FrameRequirement) ?VisualFrame {
    const render = render_policy.resolve(state.source, node);
    var visual: ?VisualFrame = if (hasFrameInk(render))
        frameToVisual(model.LayoutBounds.expandFrame(state.frame(node.id).*, render.chrome.pad_x, render.chrome.pad_y, if (requirement) |measured| measured.ink_bounds else null))
    else
        null;

    if (contentVisualFrame(state, node, render, requirement)) |content| {
        visual = unionVisualFrames(visual, content);
    }

    return visual;
}

fn frameToVisual(frame: model.Frame) VisualFrame {
    return .{
        .x = frame.x,
        .y = frame.y,
        .width = frame.width,
        .height = frame.height,
    };
}

/// The renderer's measurement carries the ink it draws. Without ink
/// geometry, the measured content is placed in the content frame as the
/// renderer places it.
fn contentVisualFrame(state: *Workspace, node: *const Node, render: render_paint.ResolvedRender, requirement: ?FrameRequirement) ?VisualFrame {
    const frame = state.frame(node.id).*;
    const measured = requirement orelse return switch (render.kind()) {
        .chrome_only => null,
        else => frameToVisual(frame),
    };
    if (measured.ink_bounds) |ink| {
        if (ink.width <= 0 or ink.height <= 0) return null;
        return frameToVisual(ink.inFrame(frame));
    }
    const content_frame = placement.contentFrame(frame, render);
    const size = placement.Size{
        .width = @max(@as(f32, 1.0), measured.width - 2.0 * render.chrome.pad_x),
        .height = @max(@as(f32, 1.0), measured.height - 2.0 * render.chrome.pad_y),
    };
    return switch (render.content) {
        .latex => |latex| frameToVisual(placement.fittedFrame(content_frame, size, latex.horizontal_align)),
        .vector_asset, .raster_asset => |asset| frameToVisual(placement.fittedFrame(content_frame, size, asset.horizontal_align)),
        .text, .code => frameToVisual(placement.topAnchoredFrame(content_frame, size)),
        .vector_path, .chrome_only => null,
    };
}

fn hasFrameInk(render: render_paint.ResolvedRender) bool {
    return render.chrome.hasInk();
}

fn unionVisualFrames(current: ?VisualFrame, incoming: VisualFrame) VisualFrame {
    const existing = current orelse return incoming;
    const left = @min(existing.x, incoming.x);
    const bottom = @min(existing.y, incoming.y);
    const right = @max(existing.x + existing.width, incoming.x + incoming.width);
    const top = @max(existing.y + existing.height, incoming.y + incoming.height);
    return .{
        .x = left,
        .y = bottom,
        .width = @max(right - left, 1),
        .height = @max(top - bottom, 1),
    };
}

const OverflowPolicy = settings.OverflowPolicy;

fn shouldCheckContentOverflow(node: *const Node) bool {
    return node.kind == .object;
}

fn overflowPolicy(state: *Workspace, page_id: NodeId) OverflowPolicy {
    const page = state.source.getNode(page_id) orelse return .warn;
    return settings.overflow(state.source, page);
}

fn appendOverflowDiagnostic(
    allocator: std.mem.Allocator,
    overflows: *std.ArrayList(OverflowDiagnostic),
    incoming: OverflowDiagnostic,
) !void {
    for (overflows.items) |*existing| {
        if (existing.policy != incoming.policy) continue;
        if (!sameOriginOrNode(existing.*, incoming)) continue;
        existing.overflow_left = @max(existing.overflow_left, incoming.overflow_left);
        existing.overflow_right = @max(existing.overflow_right, incoming.overflow_right);
        existing.overflow_top = @max(existing.overflow_top, incoming.overflow_top);
        existing.overflow_bottom = @max(existing.overflow_bottom, incoming.overflow_bottom);
        return;
    }
    try overflows.append(allocator, incoming);
}

fn sameOriginOrNode(a: OverflowDiagnostic, b: OverflowDiagnostic) bool {
    if (a.origin) |a_origin| {
        if (b.origin) |b_origin| return a_origin.eql(b_origin);
    } else if (b.origin == null) {
        return a.node_id == b.node_id;
    }
    return false;
}
