//! Conflict explanations: the propagation traces recorded while solving an
//! axis, and the paths and result lines a layout conflict diagnostic shows.
const Workspace = @import("workspace.zig").Workspace;
const std = @import("std");
const model = @import("model");
const graph = @import("graph.zig");
const NodeId = model.NodeId;
const AxisState = model.AxisState;
const Constraint = model.Constraint;
const ConstraintEndpoint = graph.ConstraintEndpoint;
const solver = @import("solver.zig");
const finalConstraintSourceValue = solver.finalConstraintSourceValue;

pub fn recordDefaultSizePropagation(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize, value: f32) !void {
    const tracker = workspace.propagation orelse return;
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    const size_label = try nodeSlotLabel(state.allocator, state, workspace, index, .size);
    defer state.allocator.free(size_label);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
        state.allocator,
        "{s} = {f}",
        .{ size_label, model.length(value) },
    ));
    tracker.setTrace(index, .size, trace);
}

pub fn recordAnchorConstraintPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize, constraint: Constraint, value: f32) !void {
    const tracker = workspace.propagation orelse return;
    var trace = try sourceTraceForConstraint(state, workspace, constraint);
    errdefer trace.deinit(state.allocator);
    try appendConstraintLine(state, &trace, constraint, value, false);
    tracker.setTrace(target_index, anchorSlot(constraint.target_anchor), trace);
}

pub fn recordReverseAnchorConstraintPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, source_index: usize, constraint: Constraint, value: f32) !void {
    const tracker = workspace.propagation orelse return;
    const target_value = graph.axisAnchorValue(workspace.states[workspace.indexOf(constraint.target_node) orelse return], constraint.target_anchor) orelse value + constraint.offset;
    var trace = try traceForNodeAnchorOrSeed(state, workspace, constraint.target_node, constraint.target_anchor, target_value);
    errdefer trace.deinit(state.allocator);
    try appendConstraintLine(state, &trace, constraint, value, true);
    const node_source = switch (constraint.source) {
        .page => return,
        .node => |source| source,
    };
    tracker.setTrace(source_index, anchorSlot(node_source.anchor), trace);
}

pub fn shouldRecordSizeConstraintPropagation(workspace: *graph.AxisWorkspace, target_index: usize) bool {
    const tracker = workspace.propagation orelse return false;
    const trace = tracker.trace(target_index, .size) orelse return true;
    for (trace.line_sources.items) |source| {
        if (source != null) return false;
    }
    return true;
}

pub fn recordSizeConstraintPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize, constraint: Constraint, value: f32) !void {
    const tracker = workspace.propagation orelse return;
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    try appendSizeLine(state, workspace, &trace, target_index, constraint, value);
    tracker.setTrace(target_index, .size, trace);
    try recordReconciledPropagation(state, workspace, target_index);
}

pub fn recordReconciledPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize) !void {
    if (workspace.propagation == null) return;
    try recordDerivedSlot(state, workspace, index, .start);
    try recordDerivedSlot(state, workspace, index, .end);
}

fn recordDerivedSlot(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize, slot: graph.PropagationSlot) !void {
    const tracker = workspace.propagation orelse return;
    const axis_state = workspace.states[index];
    if (tracker.trace(index, slot) != null) return;
    if (slotConstraintSource(axis_state, slot) != null) return;
    if (slot == .size and axis_state.size_is_default) return;
    const after_value = slotValue(axis_state, slot) orelse return;

    const pair = derivationPair(axis_state, slot) orelse return;
    const first_trace = tracker.trace(index, pair.first) orelse return;
    const second_trace = tracker.trace(index, pair.second) orelse return;
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    try trace.appendTrace(state.allocator, first_trace);
    try trace.appendTrace(state.allocator, second_trace);
    try appendDerivedLine(state, workspace, &trace, index, slot, pair, after_value);
    tracker.setTrace(index, slot, trace);
}

fn slotConstraintSource(state: AxisState, slot: graph.PropagationSlot) ?Constraint {
    return switch (slot) {
        .start => state.start_source,
        .end => state.end_source,
        .center => state.center_source,
        .size => state.size_source,
    };
}

const DerivationPair = struct {
    first: graph.PropagationSlot,
    second: graph.PropagationSlot,
};

fn derivationPair(state: AxisState, slot: graph.PropagationSlot) ?DerivationPair {
    return switch (slot) {
        .size => if (state.start != null and state.end != null)
            .{ .first = .start, .second = .end }
        else if (state.start != null and state.center != null)
            .{ .first = .start, .second = .center }
        else if (state.end != null and state.center != null)
            .{ .first = .end, .second = .center }
        else
            null,
        .start => if (state.end != null and state.size != null)
            .{ .first = .end, .second = .size }
        else if (state.center != null and state.size != null)
            .{ .first = .center, .second = .size }
        else
            null,
        .end => if (state.start != null and state.size != null)
            .{ .first = .start, .second = .size }
        else if (state.center != null and state.size != null)
            .{ .first = .center, .second = .size }
        else
            null,
        .center => if (state.start != null and state.end != null)
            .{ .first = .start, .second = .end }
        else if (state.start != null and state.size != null)
            .{ .first = .start, .second = .size }
        else if (state.end != null and state.size != null)
            .{ .first = .end, .second = .size }
        else
            null,
    };
}

fn slotValue(state: AxisState, slot: graph.PropagationSlot) ?f32 {
    return switch (slot) {
        .start => state.start,
        .end => state.end,
        .center => state.center,
        .size => state.size,
    };
}

fn sourceTraceForConstraint(state: *Workspace, workspace: *graph.AxisWorkspace, constraint: Constraint) !graph.PropagationTrace {
    return switch (constraint.source) {
        .page => |anchor| try pageAnchorTrace(state, workspace, anchor),
        .node => |source| blk: {
            const source_value = (try graph.constraintSourceValue(state, workspace, constraint.source)) orelse 0;
            break :blk try traceForNodeAnchorOrSeed(state, workspace, source.node_id, source.anchor, source_value);
        },
    };
}

fn traceForNodeAnchorOrSeed(state: *Workspace, workspace: *graph.AxisWorkspace, node_id: NodeId, anchor: model.Anchor, value: f32) !graph.PropagationTrace {
    if (workspace.propagation) |tracker| {
        if (workspace.indexOf(node_id)) |index| {
            if (tracker.trace(index, anchorSlot(anchor))) |existing| return try existing.clone(state.allocator);
        }
    }
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    const label = try nodeAnchorLabel(state.allocator, state, node_id, anchor);
    defer state.allocator.free(label);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
        state.allocator,
        "{s} = {f}",
        .{ label, model.length(value) },
    ));
    return trace;
}

fn pageAnchorTrace(state: *Workspace, workspace: *graph.AxisWorkspace, anchor: model.Anchor) !graph.PropagationTrace {
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    const page = state.source.getNode(workspace.graph.page_id) orelse return error.UnknownNode;
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
        state.allocator,
        "page.{s} = {f}",
        .{ @tagName(anchor), model.length(graph.anchorValue(state.frame(page.id).*, anchor)) },
    ));
    return trace;
}

fn appendConstraintLine(state: *Workspace, trace: *graph.PropagationTrace, constraint: Constraint, value: f32, reverse: bool) !void {
    const prefix = if (trace.lines.items.len == 0) "" else "→ ";
    const shown = if (reverse) reversedConstraint(constraint) orelse constraint else constraint;
    const expression = try shown.formatExpression(state.allocator, state.source);
    defer state.allocator.free(expression);
    const source_text = try constraintOriginLabel(state.allocator, state, constraint);
    const line = std.fmt.allocPrint(
        state.allocator,
        "{s}{s} = {f}",
        .{ prefix, expression, model.length(value) },
    ) catch |err| {
        state.allocator.free(source_text);
        return err;
    };
    try trace.appendOwnedLineWithSource(state.allocator, line, source_text);
}

/// `target = source + factor * extent + offset` solved for the source, as
/// the trace shows a value propagated backwards through the constraint.
fn reversedConstraint(constraint: Constraint) ?Constraint {
    const source = switch (constraint.source) {
        .page => return null,
        .node => |node| node,
    };
    var reversed = constraint;
    reversed.target_node = source.node_id;
    reversed.target_anchor = source.anchor;
    reversed.source = .{ .node = .{ .node_id = constraint.target_node, .anchor = constraint.target_anchor } };
    reversed.source_extent_factor = -constraint.source_extent_factor;
    reversed.extent_node = constraint.extent_node orelse source.node_id;
    reversed.offset = -constraint.offset;
    return reversed;
}

fn appendSizeLine(state: *Workspace, workspace: *graph.AxisWorkspace, trace: *graph.PropagationTrace, target_index: usize, constraint: Constraint, value: f32) !void {
    const prefix = if (trace.lines.items.len == 0) "" else "→ ";
    const size_label = try nodeSlotLabel(state.allocator, state, workspace, target_index, .size);
    defer state.allocator.free(size_label);
    if (constraint.source == .node) {
        const source = constraint.source.node;
        if (source.node_id == constraint.target_node and graph.anchorAxis(source.anchor) == workspace.axis) {
            const expression = try constraint.formatExpression(state.allocator, state.source);
            defer state.allocator.free(expression);
            const start_label = try nodeSlotLabel(state.allocator, state, workspace, target_index, .start);
            defer state.allocator.free(start_label);
            const end_label = try nodeSlotLabel(state.allocator, state, workspace, target_index, .end);
            defer state.allocator.free(end_label);
            const source_text = try constraintOriginLabel(state.allocator, state, constraint);
            const constraint_line = std.fmt.allocPrint(
                state.allocator,
                "{s}{s}",
                .{ prefix, expression },
            ) catch |err| {
                state.allocator.free(source_text);
                return err;
            };
            try trace.appendOwnedLineWithSource(state.allocator, constraint_line, source_text);
            try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
                state.allocator,
                "→ {s} = {s} - {s} = {f}",
                .{ size_label, end_label, start_label, model.length(value) },
            ));
            return;
        }
    }
    const source_text = try constraintOriginLabel(state.allocator, state, constraint);
    const line = std.fmt.allocPrint(
        state.allocator,
        "{s}{s} = {f}",
        .{ prefix, size_label, model.length(value) },
    ) catch |err| {
        state.allocator.free(source_text);
        return err;
    };
    try trace.appendOwnedLineWithSource(state.allocator, line, source_text);
}

fn appendDerivedLine(state: *Workspace, workspace: *graph.AxisWorkspace, trace: *graph.PropagationTrace, index: usize, slot: graph.PropagationSlot, pair: DerivationPair, value: f32) !void {
    const target_label = try nodeSlotLabel(state.allocator, state, workspace, index, slot);
    defer state.allocator.free(target_label);
    const first_label = try nodeSlotLabel(state.allocator, state, workspace, index, pair.first);
    defer state.allocator.free(first_label);
    const second_label = try nodeSlotLabel(state.allocator, state, workspace, index, pair.second);
    defer state.allocator.free(second_label);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
        state.allocator,
        "→ {s} = {s}, {s} = {f}",
        .{ target_label, first_label, second_label, model.length(value) },
    ));
}

fn constraintOriginLabel(allocator: std.mem.Allocator, state: *Workspace, constraint: Constraint) ![]const u8 {
    const origin_text = constraint.origin orelse return allocator.dupe(u8, "fallback");
    const located = origin_text.location() orelse return allocator.dupe(u8, "unknown");
    var path = state.source.projectPath();
    var source = state.source.projectModule().line_index;
    if (located.path) |origin_path| {
        if (state.source.moduleByPathOrSpec(origin_path)) |module| {
            path = module.originPath();
            source = module.line_index;
        } else {
            path = origin_path;
        }
    } else {
        const module = state.source.projectModule();
        path = module.originPath();
        source = module.line_index;
    }
    const loc = source.locationAt(located.span.start);
    return std.fmt.allocPrint(allocator, "{s}:{d}", .{ path, loc.line });
}

fn anchorSlot(anchor: model.Anchor) graph.PropagationSlot {
    return switch (anchor) {
        .left, .bottom => .start,
        .right, .top => .end,
        .center_x, .center_y => .center,
    };
}

fn nodeSlotLabel(allocator: std.mem.Allocator, state: *Workspace, workspace: *const graph.AxisWorkspace, index: usize, slot: graph.PropagationSlot) ![]const u8 {
    const node_id = workspace.nodeAt(index);
    const suffix = switch (slot) {
        .start => if (workspace.axis == .horizontal) "left" else "bottom",
        .end => if (workspace.axis == .horizontal) "right" else "top",
        .center => if (workspace.axis == .horizontal) "center_x" else "center_y",
        .size => if (workspace.axis == .horizontal) "width" else "height",
    };
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ model.nodeLabel(state.source, node_id), suffix });
}

fn nodeAnchorLabel(allocator: std.mem.Allocator, state: *Workspace, node_id: NodeId, anchor: model.Anchor) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ model.nodeLabel(state.source, node_id), @tagName(anchor) });
}

pub fn anchorConflictPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize, constraint: Constraint, incoming_value: f32) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    const current_value = graph.axisAnchorValue(workspace.states[target_index], constraint.target_anchor) orelse return null;
    var current = try traceForNodeAnchorOrSeed(state, workspace, constraint.target_node, constraint.target_anchor, current_value);
    defer current.deinit(state.allocator);
    var incoming = try sourceTraceForConstraint(state, workspace, constraint);
    defer incoming.deinit(state.allocator);
    try appendConstraintLine(state, &incoming, constraint, incoming_value, false);
    const target_label = try nodeAnchorLabel(state.allocator, state, constraint.target_node, constraint.target_anchor);
    defer state.allocator.free(target_label);
    return try twoPathPropagation(
        state.allocator,
        target_label,
        "current value",
        &current,
        "incoming value",
        &incoming,
        try std.fmt.allocPrint(
            state.allocator,
            "{s} is already fixed at {f}, but this propagation requires {f}.",
            .{ target_label, model.length(current_value), model.length(incoming_value) },
        ),
        null,
    );
}

pub fn reverseAnchorConflictPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, source_index: usize, constraint: Constraint, incoming_value: f32) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    const node_source = switch (constraint.source) {
        .page => return null,
        .node => |source| source,
    };
    const current_value = graph.axisAnchorValue(workspace.states[source_index], node_source.anchor) orelse return null;
    var current = try traceForNodeAnchorOrSeed(state, workspace, node_source.node_id, node_source.anchor, current_value);
    defer current.deinit(state.allocator);
    const target_value = graph.axisAnchorValue(workspace.states[workspace.indexOf(constraint.target_node) orelse return null], constraint.target_anchor) orelse return null;
    var incoming = try traceForNodeAnchorOrSeed(state, workspace, constraint.target_node, constraint.target_anchor, target_value);
    defer incoming.deinit(state.allocator);
    try appendConstraintLine(state, &incoming, constraint, incoming_value, true);
    const target_label = try nodeAnchorLabel(state.allocator, state, node_source.node_id, node_source.anchor);
    defer state.allocator.free(target_label);
    return try twoPathPropagation(
        state.allocator,
        target_label,
        "current value",
        &current,
        "incoming value",
        &incoming,
        try std.fmt.allocPrint(
            state.allocator,
            "{s} is already fixed at {f}, but this propagation requires {f}.",
            .{ target_label, model.length(current_value), model.length(incoming_value) },
        ),
        null,
    );
}

pub fn sizeConflictPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize, constraint: Constraint, current_value: ?f32, incoming_value: f32) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    const current_size = current_value orelse return null;
    var current = try traceForSlotOrSeed(state, workspace, target_index, .size, current_size);
    defer current.deinit(state.allocator);
    var incoming = graph.PropagationTrace{};
    defer incoming.deinit(state.allocator);
    try appendSizeLine(state, workspace, &incoming, target_index, constraint, incoming_value);
    const target_label = try nodeSlotLabel(state.allocator, state, workspace, target_index, .size);
    defer state.allocator.free(target_label);
    return try twoPathPropagation(
        state.allocator,
        target_label,
        "current value",
        &current,
        "incoming value",
        &incoming,
        try std.fmt.allocPrint(
            state.allocator,
            "{s} is already fixed at {f}, but this propagation requires {f}.",
            .{ target_label, model.length(current_size), model.length(incoming_value) },
        ),
        null,
    );
}

pub fn negativeSizePropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize, constraint: Constraint, size: f32) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    var trace = graph.PropagationTrace{};
    defer trace.deinit(state.allocator);
    if (workspace.propagation.?.trace(target_index, .size)) |existing| {
        trace = try existing.clone(state.allocator);
    } else {
        try appendSizeLine(state, workspace, &trace, target_index, constraint, size);
    }
    const target_label = try nodeSlotLabel(state.allocator, state, workspace, target_index, .size);
    defer state.allocator.free(target_label);
    return try onePathPropagation(
        state.allocator,
        target_label,
        if (workspace.axis == .horizontal) "width" else "height",
        &trace,
        try std.fmt.allocPrint(state.allocator, "{s} = {f}", .{ target_label, model.length(size) }),
    );
}

pub fn negativeAnchorPropagation(state: *Workspace, workspace: *graph.AxisWorkspace, target_index: usize) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    const start_value = workspace.states[target_index].start;
    const end_value = workspace.states[target_index].end;
    if (start_value == null or end_value == null) return null;
    return try frameEdgePropagation(state, workspace, target_index, start_value.?, end_value.?);
}

pub fn reconciliationFailurePropagation(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize, axis_state: *const AxisState, err: anyerror) !?model.ConstraintPropagation {
    if (workspace.propagation == null) return null;
    if (err == error.NegativeFrameSize and axis_state.start != null and axis_state.end != null) {
        return try frameEdgePropagation(state, workspace, index, axis_state.start.?, axis_state.end.?);
    }
    return null;
}

fn frameEdgePropagation(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize, start_value: f32, end_value: f32) !?model.ConstraintPropagation {
    var start_trace = try traceForSlotOrSeed(state, workspace, index, .start, start_value);
    defer start_trace.deinit(state.allocator);
    var end_trace = try traceForSlotOrSeed(state, workspace, index, .end, end_value);
    defer end_trace.deinit(state.allocator);
    const size_label = try nodeSlotLabel(state.allocator, state, workspace, index, .size);
    defer state.allocator.free(size_label);
    const start_label = try nodeSlotLabel(state.allocator, state, workspace, index, .start);
    defer state.allocator.free(start_label);
    const end_label = try nodeSlotLabel(state.allocator, state, workspace, index, .end);
    defer state.allocator.free(end_label);
    return try twoPathPropagation(
        state.allocator,
        size_label,
        if (workspace.axis == .horizontal) "left" else "bottom",
        &start_trace,
        if (workspace.axis == .horizontal) "right" else "top",
        &end_trace,
        try std.fmt.allocPrint(
            state.allocator,
            "{s} = {s} - {s} = {f} - {f} = {f}",
            .{ size_label, end_label, start_label, model.length(end_value), model.length(start_value), model.length(end_value - start_value) },
        ),
        null,
    );
}

fn traceForSlotOrSeed(state: *Workspace, workspace: *graph.AxisWorkspace, index: usize, slot: graph.PropagationSlot, value: f32) !graph.PropagationTrace {
    if (workspace.propagation) |tracker| {
        if (tracker.trace(index, slot)) |existing| return try existing.clone(state.allocator);
    }
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    const label = try nodeSlotLabel(state.allocator, state, workspace, index, slot);
    defer state.allocator.free(label);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(state.allocator, "{s} = {f}", .{ label, model.length(value) }));
    return trace;
}

fn onePathPropagation(
    allocator: std.mem.Allocator,
    target: []const u8,
    title: []const u8,
    trace: *const graph.PropagationTrace,
    result_line: []const u8,
) !?model.ConstraintPropagation {
    errdefer allocator.free(result_line);
    var paths = try allocator.alloc(model.PropagationPath, 1);
    errdefer allocator.free(paths);
    paths[0] = try modelPathFromTrace(allocator, title, trace);
    errdefer paths[0].deinit(allocator);

    var result = try allocator.alloc([]const u8, 1);
    errdefer allocator.free(result);
    result[0] = result_line;

    return .{
        .target = try allocator.dupe(u8, target),
        .paths = paths,
        .result = result,
    };
}

fn twoPathPropagation(
    allocator: std.mem.Allocator,
    target: []const u8,
    first_title: []const u8,
    first_trace: *const graph.PropagationTrace,
    second_title: []const u8,
    second_trace: *const graph.PropagationTrace,
    first_result_line: []const u8,
    second_result_line: ?[]const u8,
) !?model.ConstraintPropagation {
    errdefer allocator.free(first_result_line);
    if (second_result_line) |line| {
        errdefer allocator.free(line);
    }
    var paths = try allocator.alloc(model.PropagationPath, 2);
    errdefer allocator.free(paths);
    paths[0] = try modelPathFromTrace(allocator, first_title, first_trace);
    errdefer paths[0].deinit(allocator);
    paths[1] = try modelPathFromTrace(allocator, second_title, second_trace);
    errdefer paths[1].deinit(allocator);

    const result_len: usize = if (second_result_line == null) 1 else 2;
    var result = try allocator.alloc([]const u8, result_len);
    errdefer allocator.free(result);
    result[0] = first_result_line;
    if (second_result_line) |line| result[1] = line;

    return .{
        .target = try allocator.dupe(u8, target),
        .paths = paths,
        .result = result,
    };
}

fn modelPathFromTrace(allocator: std.mem.Allocator, title: []const u8, trace: *const graph.PropagationTrace) !model.PropagationPath {
    const lines = try allocator.alloc([]const u8, trace.lines.items.len);
    const line_sources = allocator.alloc(?[]const u8, trace.lines.items.len) catch |err| {
        allocator.free(lines);
        return err;
    };
    var copied: usize = 0;
    errdefer {
        for (lines[0..copied], line_sources[0..copied]) |line, source| {
            allocator.free(line);
            if (source) |text| allocator.free(text);
        }
        allocator.free(lines);
        allocator.free(line_sources);
    }
    for (trace.lines.items, 0..) |line, index| {
        const copied_line = try allocator.dupe(u8, line);
        const source = if (index < trace.line_sources.items.len) trace.line_sources.items[index] else null;
        const copied_source = if (source) |text| allocator.dupe(u8, text) catch |err| {
            allocator.free(copied_line);
            return err;
        } else null;
        lines[index] = copied_line;
        line_sources[index] = copied_source;
        copied += 1;
    }
    return .{
        .title = try allocator.dupe(u8, title),
        .lines = lines,
        .line_sources = line_sources,
    };
}

pub fn constraintCyclePropagation(state: *Workspace, page_graph: *const graph.PageLayoutGraph, start_constraint: Constraint) !?model.ConstraintPropagation {
    const axis = graph.anchorAxis(start_constraint.target_anchor);
    const start_endpoint: ConstraintEndpoint = .{ .node_id = start_constraint.target_node, .anchor = start_constraint.target_anchor };
    var current = start_constraint;
    var accumulated_offset: f32 = 0;
    var trace = graph.PropagationTrace{};
    defer trace.deinit(state.allocator);

    var steps: usize = 0;
    while (steps <= page_graph.constraints.len) : (steps += 1) {
        if (graph.anchorAxis(current.target_anchor) != axis) return null;
        accumulated_offset += current.offset;
        try appendCycleConstraintLine(state, &trace, current, accumulated_offset);

        const source_endpoint = ConstraintEndpoint.fromSource(current.source) orelse return null;
        if (graph.anchorAxis(source_endpoint.anchor) != axis) return null;
        if (source_endpoint.eql(start_endpoint)) {
            const target_label = try nodeAnchorLabel(state.allocator, state, start_endpoint.node_id, start_endpoint.anchor);
            defer state.allocator.free(target_label);
            return try onePathPropagation(
                state.allocator,
                target_label,
                "cycle",
                &trace,
                try std.fmt.allocPrint(
                    state.allocator,
                    "{s} depends on itself; accumulated offset = {f}",
                    .{ target_label, model.length(accumulated_offset) },
                ),
            );
        }

        current = page_graph.constraintTargetingAnchor(source_endpoint.node_id, source_endpoint.anchor) orelse return null;
    }
    return null;
}

pub fn validationConflictPropagation(
    state: *Workspace,
    page_id: NodeId,
    page_graph: *const graph.PageLayoutGraph,
    constraint: Constraint,
    related_constraint: ?Constraint,
    target_value: f32,
    expected: f32,
) !?model.ConstraintPropagation {
    var current = if (related_constraint) |related|
        try finalConstraintTrace(state, page_id, page_graph, related, target_value, 0)
    else
        graph.PropagationTrace{};
    defer current.deinit(state.allocator);
    const target_label = try nodeAnchorLabel(state.allocator, state, constraint.target_node, constraint.target_anchor);
    defer state.allocator.free(target_label);
    if (current.lines.items.len == 0) {
        try current.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
            state.allocator,
            "{s} = {f}",
            .{ target_label, model.length(target_value) },
        ));
    }

    var incoming = try finalConstraintTrace(state, page_id, page_graph, constraint, expected, 0);
    defer incoming.deinit(state.allocator);

    return try twoPathPropagation(
        state.allocator,
        target_label,
        "current value",
        &current,
        "incoming value",
        &incoming,
        try std.fmt.allocPrint(
            state.allocator,
            "{s} is already fixed at {f}, but this propagation requires {f}.",
            .{ target_label, model.length(target_value), model.length(expected) },
        ),
        null,
    );
}

fn finalConstraintTrace(state: *Workspace, page_id: NodeId, page_graph: *const graph.PageLayoutGraph, constraint: Constraint, value: f32, depth: usize) anyerror!graph.PropagationTrace {
    if (depth > page_graph.constraints.len) return finalNodeAnchorTrace(state, constraint.target_node, constraint.target_anchor, value);
    var anchor_constraint = constraint;
    anchor_constraint.source_extent_factor = 0;
    const source_value = switch (try finalConstraintSourceValue(state, page_id, anchor_constraint)) {
        .known => |known| known,
        .unknown => value - constraint.offset,
    };
    var trace = try finalConstraintSourceTrace(state, page_id, page_graph, constraint.source, source_value, depth + 1);
    errdefer trace.deinit(state.allocator);
    try appendConstraintLine(state, &trace, constraint, value, false);
    return trace;
}

fn finalConstraintSourceTrace(state: *Workspace, page_id: NodeId, page_graph: *const graph.PageLayoutGraph, source: model.ConstraintSource, value: f32, depth: usize) anyerror!graph.PropagationTrace {
    return switch (source) {
        .page => |anchor| try finalPageAnchorTrace(state, anchor, value),
        .node => |node_source| blk: {
            if (page_graph.constraintTargetingAnchor(node_source.node_id, node_source.anchor)) |source_constraint| {
                break :blk try finalConstraintTrace(state, page_id, page_graph, source_constraint, value, depth);
            }
            break :blk try finalNodeAnchorTrace(state, node_source.node_id, node_source.anchor, value);
        },
    };
}

fn finalPageAnchorTrace(state: *Workspace, anchor: model.Anchor, value: f32) !graph.PropagationTrace {
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(
        state.allocator,
        "page.{s} = {f}",
        .{ @tagName(anchor), model.length(value) },
    ));
    return trace;
}

fn finalNodeAnchorTrace(state: *Workspace, node_id: NodeId, anchor: model.Anchor, value: f32) !graph.PropagationTrace {
    var trace = graph.PropagationTrace{};
    errdefer trace.deinit(state.allocator);
    const label = try nodeAnchorLabel(state.allocator, state, node_id, anchor);
    defer state.allocator.free(label);
    try trace.appendOwnedLine(state.allocator, try std.fmt.allocPrint(state.allocator, "{s} = {f}", .{ label, model.length(value) }));
    return trace;
}

fn appendCycleConstraintLine(state: *Workspace, trace: *graph.PropagationTrace, constraint: Constraint, accumulated_offset: f32) !void {
    const prefix = if (trace.lines.items.len == 0) "" else "→ ";
    const expression = try constraint.formatExpression(state.allocator, state.source);
    defer state.allocator.free(expression);
    const source_text = try constraintOriginLabel(state.allocator, state, constraint);
    const line = std.fmt.allocPrint(
        state.allocator,
        "{s}{s}; accumulated offset = {f}",
        .{ prefix, expression, model.length(accumulated_offset) },
    ) catch |err| {
        state.allocator.free(source_text);
        return err;
    };
    try trace.appendOwnedLineWithSource(state.allocator, line, source_text);
}
