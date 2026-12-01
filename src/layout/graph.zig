const Workspace = @import("workspace.zig").Workspace;
const std = @import("std");
const model = @import("model");
const utils = @import("utils");
const partition = @import("partition.zig");

const NodeId = model.NodeId;
const Axis = model.Axis;
const AxisState = model.AxisState;
const Anchor = model.Anchor;
const Constraint = model.Constraint;
const ConstraintSource = model.ConstraintSource;
const Frame = model.Frame;

pub const ConstraintTolerance: f32 = 0.01;

pub const ConstraintEndpoint = struct {
    node_id: NodeId,
    anchor: Anchor,

    pub fn fromSource(source: ConstraintSource) ?ConstraintEndpoint {
        return switch (source) {
            .page => null,
            .node => |endpoint| .{ .node_id = endpoint.node_id, .anchor = endpoint.anchor },
        };
    }

    pub fn eql(self: ConstraintEndpoint, other: ConstraintEndpoint) bool {
        return self.node_id == other.node_id and self.anchor == other.anchor;
    }
};

/// Only surviving, non-composition size constraints determine an explicit size.
pub fn explicitAxisSize(workspace: *const AxisWorkspace, node_id: NodeId) ?f32 {
    const current = workspace.stateOfConst(node_id) orelse return null;
    if (current.size_source) |source| if (!source.group_split) return current.size;
    var anchors: usize = 0;
    for ([_]?Constraint{ current.start_source, current.end_source, current.center_source }) |source| {
        if (source) |constraint| if (!constraint.group_split and !constraint.default_alignment) {
            anchors += 1;
        };
    }
    return if (anchors >= 2 and !current.size_is_default) current.size else null;
}

/// Parallel anchor relations determine an extent without an absolute origin.
/// For example, two insets from a fixed panel determine the text width even
/// before the panel itself has been positioned.
pub fn resolveRelativeAxisSizes(state: *Workspace, workspace: *AxisWorkspace) !bool {
    var any_changed = false;
    for (0..workspace.graph.len()) |_| {
        var changed = false;
        for (workspace.graph.child_ids) |id| {
            if (explicitAxisSize(workspace, id) != null) continue;
            const indexes = workspace.graph.targetConstraintIndexes(id);
            outer: for (indexes, 0..) |first_index, first_position| {
                const first = workspace.graph.constraints[first_index];
                if (first.group_split or first.default_alignment or anchorAxis(first.target_anchor) != workspace.axis or first.source != .node) continue;
                const source_id = first.source.node.node_id;
                if (source_id == id) continue;
                const source_state = workspace.stateOfConst(source_id) orelse continue;
                const source_size = source_state.size orelse continue;
                const source_node = state.source.getNode(source_id).?;
                if (explicitAxisSize(workspace, source_id) == null and
                    (model.isGroupNode(source_node) or @import("style.zig").shouldWrapNode(state.source, source_node))) continue;
                for (indexes[first_position + 1 ..]) |second_index| {
                    const second = workspace.graph.constraints[second_index];
                    if (second.group_split or second.default_alignment or anchorAxis(second.target_anchor) != workspace.axis or second.source != .node or second.source.node.node_id != source_id) continue;
                    const target_delta = anchorExtentFactor(second.target_anchor) - anchorExtentFactor(first.target_anchor);
                    if (target_delta == 0) continue;
                    const source_delta = anchorExtentFactor(second.source.node.anchor) + second.source_extent_factor -
                        anchorExtentFactor(first.source.node.anchor) - first.source_extent_factor;
                    const size = (source_delta * source_size + second.offset - first.offset) / target_delta;
                    if (!std.math.isFinite(size) or size < 0) continue;
                    const current = workspace.stateOf(id).?;
                    _ = try setAxisSize(current, size, second);
                    current.size_source = second;
                    current.size_is_default = false;
                    _ = try reconcileAxisState(current);
                    changed = true;
                    break :outer;
                }
            }
        }
        any_changed = any_changed or changed;
        if (!changed) break;
    }
    return any_changed;
}

fn anchorExtentFactor(anchor: Anchor) f32 {
    return switch (anchor) {
        .left, .bottom => 0,
        .center_x, .center_y => 0.5,
        .right, .top => 1,
    };
}

/// Change a default extent while preserving the anchor that positioned it.
pub fn assignDefaultAxisSize(workspace: *AxisWorkspace, node_id: NodeId, size: f32) !bool {
    const current = workspace.stateOf(node_id) orelse return error.UnknownNode;
    if (explicitAxisSize(workspace, node_id) != null) return false;
    if (current.size) |previous| if (@abs(previous - size) <= ConstraintTolerance) return false;
    current.size = size;
    current.size_source = null;
    current.size_is_default = true;
    if (current.start_source != null) {
        current.end = null;
        current.center = null;
        current.end_source = null;
        current.center_source = null;
    } else if (current.end_source != null) {
        current.start = null;
        current.center = null;
        current.start_source = null;
        current.center_source = null;
    } else if (current.center_source != null) {
        current.start = null;
        current.end = null;
        current.start_source = null;
        current.end_source = null;
    } else {
        current.end = null;
        current.center = null;
    }
    _ = try reconcileAxisState(current);
    return true;
}

pub const ConstraintClass = enum {
    self_size,
    self_anchor,
    normal,
    page_source,
    external_source,
    group_target,
    group_source,
    wrong_axis,
};

pub const ComponentPolicy = struct {
    include_containment: bool = false,
    group_targets: GroupTargetPolicy = .include,
};

pub const GroupTargetPolicy = enum {
    include,
    ignore,
    group_dependencies,
};

pub const SolveOptions = struct {
    record_diagnostics: bool = true,
    record_propagation: bool = false,
    measurement_provider: ?@import("workspace.zig").MeasurementProvider = null,
    progress: ?LayoutProgress = null,
    jobs: ?usize = null,
    cancellation: ?utils.Cancellation = null,
    trace_failure: ?*TraceFailure = null,
    page_inputs: ?[]const partition.Page = null,
};

pub const TraceFailureKind = enum {
    materialization,
    output,
};

pub const TraceFailure = struct {
    kind: TraceFailureKind = .materialization,
    operation: []const u8 = "generate layout trace",
    cause: ?anyerror = null,
};

pub fn checkCancellation(options: SolveOptions) !void {
    if (options.cancellation) |cancellation| try cancellation.check();
}

pub const LayoutProgress = struct {
    context: *anyopaque,
    pageStarted: *const fn (context: *anyopaque, completed: usize, total: usize) void,
    pageCompleted: *const fn (context: *anyopaque, completed: usize, total: usize) void,
};

pub const PropagationSlot = enum {
    start,
    end,
    center,
    size,
};

pub const PropagationTrace = struct {
    lines: std.ArrayList([]const u8) = .empty,
    line_sources: std.ArrayList(?[]const u8) = .empty,

    pub fn deinit(self: *PropagationTrace, allocator: std.mem.Allocator) void {
        for (self.lines.items) |line| allocator.free(line);
        self.lines.deinit(allocator);
        for (self.line_sources.items) |source| {
            if (source) |text| allocator.free(text);
        }
        self.line_sources.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: *const PropagationTrace, allocator: std.mem.Allocator) !PropagationTrace {
        var copied = PropagationTrace{};
        errdefer copied.deinit(allocator);
        for (self.lines.items, 0..) |line, index| {
            const source = if (index < self.line_sources.items.len) self.line_sources.items[index] else null;
            const copied_line = try allocator.dupe(u8, line);
            const copied_source = if (source) |text| allocator.dupe(u8, text) catch |err| {
                allocator.free(copied_line);
                return err;
            } else null;
            try copied.appendOwnedLineWithSource(allocator, copied_line, copied_source);
        }
        return copied;
    }

    pub fn appendOwnedLine(self: *PropagationTrace, allocator: std.mem.Allocator, line: []const u8) !void {
        errdefer allocator.free(line);
        try self.lines.append(allocator, line);
        errdefer _ = self.lines.pop();
        try self.line_sources.append(allocator, null);
    }

    pub fn appendOwnedLineWithSource(self: *PropagationTrace, allocator: std.mem.Allocator, line: []const u8, source: ?[]const u8) !void {
        errdefer allocator.free(line);
        errdefer if (source) |text| allocator.free(text);
        try self.lines.append(allocator, line);
        errdefer _ = self.lines.pop();
        try self.line_sources.append(allocator, source);
    }

    pub fn appendTrace(self: *PropagationTrace, allocator: std.mem.Allocator, other: *const PropagationTrace) !void {
        for (other.lines.items, 0..) |line, index| {
            const source = if (index < other.line_sources.items.len) other.line_sources.items[index] else null;
            const copied_line = try allocator.dupe(u8, line);
            const copied_source = if (source) |text| allocator.dupe(u8, text) catch |err| {
                allocator.free(copied_line);
                return err;
            } else null;
            try self.appendOwnedLineWithSource(allocator, copied_line, copied_source);
        }
    }
};

const NodePropagationTraces = struct {
    start: ?PropagationTrace = null,
    end: ?PropagationTrace = null,
    center: ?PropagationTrace = null,
    size: ?PropagationTrace = null,

    fn deinit(self: *NodePropagationTraces, allocator: std.mem.Allocator) void {
        if (self.start) |*trace| trace.deinit(allocator);
        if (self.end) |*trace| trace.deinit(allocator);
        if (self.center) |*trace| trace.deinit(allocator);
        if (self.size) |*trace| trace.deinit(allocator);
        self.* = .{};
    }
};

pub const PropagationTracker = struct {
    allocator: std.mem.Allocator,
    nodes: []NodePropagationTraces,

    pub fn init(allocator: std.mem.Allocator, len: usize) !PropagationTracker {
        const nodes = try allocator.alloc(NodePropagationTraces, len);
        @memset(nodes, .{});
        return .{ .allocator = allocator, .nodes = nodes };
    }

    pub fn deinit(self: *PropagationTracker) void {
        for (self.nodes) |*node| node.deinit(self.allocator);
        self.allocator.free(self.nodes);
        self.* = .{ .allocator = self.allocator, .nodes = &.{} };
    }

    pub fn trace(self: *const PropagationTracker, index: usize, slot: PropagationSlot) ?*const PropagationTrace {
        const node = &self.nodes[index];
        return switch (slot) {
            .start => if (node.start) |*trace_value| trace_value else null,
            .end => if (node.end) |*trace_value| trace_value else null,
            .center => if (node.center) |*trace_value| trace_value else null,
            .size => if (node.size) |*trace_value| trace_value else null,
        };
    }

    pub fn setTrace(self: *PropagationTracker, index: usize, slot: PropagationSlot, trace_value: PropagationTrace) void {
        const slot_ptr = self.slotPtr(index, slot);
        if (slot_ptr.*) |*old| old.deinit(self.allocator);
        slot_ptr.* = trace_value;
    }

    fn slotPtr(self: *PropagationTracker, index: usize, slot: PropagationSlot) *?PropagationTrace {
        const node = &self.nodes[index];
        return switch (slot) {
            .start => &node.start,
            .end => &node.end,
            .center => &node.center,
            .size => &node.size,
        };
    }
};

pub const NodeAdjacency = struct {
    starts: []usize = &.{},
    values: []usize = &.{},

    pub const Edge = struct { node: usize, value: usize };

    pub fn init(allocator: std.mem.Allocator, node_count: usize, edges: []const Edge) !NodeAdjacency {
        const starts = try allocator.alloc(usize, node_count + 1);
        errdefer allocator.free(starts);
        @memset(starts, 0);
        for (edges) |edge| starts[edge.node + 1] += 1;
        for (1..starts.len) |index| starts[index] += starts[index - 1];
        const values = try allocator.alloc(usize, edges.len);
        errdefer allocator.free(values);
        const next = try allocator.dupe(usize, starts[0..node_count]);
        defer allocator.free(next);
        for (edges) |edge| {
            values[next[edge.node]] = edge.value;
            next[edge.node] += 1;
        }
        return .{ .starts = starts, .values = values };
    }

    pub fn deinit(self: *NodeAdjacency, allocator: std.mem.Allocator) void {
        allocator.free(self.starts);
        allocator.free(self.values);
    }

    pub fn forNode(self: *const NodeAdjacency, node_index: usize) []const usize {
        return self.values[self.starts[node_index]..self.starts[node_index + 1]];
    }
};

fn orderGroups(allocator: std.mem.Allocator, state: *Workspace, child_ids: []const NodeId, index_by_node: *const std.AutoHashMap(NodeId, usize), parents: *const NodeAdjacency) ![]usize {
    const remaining = try allocator.alloc(usize, child_ids.len);
    defer allocator.free(remaining);
    @memset(remaining, 0);
    var order = std.ArrayList(usize).empty;
    errdefer order.deinit(allocator);
    var group_count: usize = 0;
    for (child_ids, 0..) |id, index| {
        const node = state.source.getNode(id) orelse return error.UnknownNode;
        if (!isGroupNode(node)) continue;
        group_count += 1;
        for (state.source.childrenOf(id) orelse &.{}) |child_id| {
            if (!index_by_node.contains(child_id)) continue;
            const child = state.source.getNode(child_id) orelse return error.UnknownNode;
            if (isGroupNode(child)) remaining[index] += 1;
        }
        if (remaining[index] == 0) try order.append(allocator, index);
    }
    var cursor: usize = 0;
    while (cursor < order.items.len) : (cursor += 1) {
        for (parents.forNode(order.items[cursor])) |parent| {
            remaining[parent] -= 1;
            if (remaining[parent] == 0) try order.append(allocator, parent);
        }
    }
    if (order.items.len != group_count) return error.CyclicGroupContainment;
    return order.toOwnedSlice(allocator);
}

pub const PageLayoutGraph = struct {
    allocator: std.mem.Allocator,
    page_id: NodeId,
    child_ids: []NodeId,
    placement_root_ids: []NodeId,
    constraints: []Constraint,
    horizontal_constraints: []Constraint,
    vertical_constraints: []Constraint,
    default_alignment_constraints: []Constraint,
    index_by_node: std.AutoHashMap(NodeId, usize),
    target_constraints: NodeAdjacency,
    parent_groups: NodeAdjacency,
    /// Child groups precede their parents, independently of declaration order.
    group_order: []usize,
    has_horizontal_target_constraint: []bool,
    has_vertical_target_constraint: []bool,
    horizontal_target_anchor_mask: []u8,
    vertical_target_anchor_mask: []u8,

    pub fn init(allocator: std.mem.Allocator, state: *Workspace, page: partition.Page) !PageLayoutGraph {
        const page_id = page.page_id;
        const child_ids = try allocator.dupe(NodeId, page.node_ids);
        errdefer allocator.free(child_ids);
        const placement_root_ids = try allocator.dupe(NodeId, state.source.placementRootsOf(page_id));
        errdefer allocator.free(placement_root_ids);

        var index_by_node = std.AutoHashMap(NodeId, usize).init(allocator);
        errdefer index_by_node.deinit();
        try index_by_node.ensureTotalCapacity(@intCast(child_ids.len));
        for (child_ids, 0..) |node_id, index| {
            index_by_node.putAssumeCapacity(node_id, index);
        }
        const has_horizontal_target_constraint = try allocator.alloc(bool, child_ids.len);
        errdefer allocator.free(has_horizontal_target_constraint);
        const has_vertical_target_constraint = try allocator.alloc(bool, child_ids.len);
        errdefer allocator.free(has_vertical_target_constraint);
        const horizontal_target_anchor_mask = try allocator.alloc(u8, child_ids.len);
        errdefer allocator.free(horizontal_target_anchor_mask);
        const vertical_target_anchor_mask = try allocator.alloc(u8, child_ids.len);
        errdefer allocator.free(vertical_target_anchor_mask);
        @memset(has_horizontal_target_constraint, false);
        @memset(has_vertical_target_constraint, false);
        @memset(horizontal_target_anchor_mask, 0);
        @memset(vertical_target_anchor_mask, 0);
        var constraint_list = std.ArrayList(Constraint).empty;
        errdefer constraint_list.deinit(allocator);
        var horizontal_constraint_list = std.ArrayList(Constraint).empty;
        errdefer horizontal_constraint_list.deinit(allocator);
        var vertical_constraint_list = std.ArrayList(Constraint).empty;
        errdefer vertical_constraint_list.deinit(allocator);
        var default_alignment_list = std.ArrayList(Constraint).empty;
        errdefer default_alignment_list.deinit(allocator);
        for (page.constraint_indexes) |constraint_index| {
            const constraint = state.source.constraints.active.items[constraint_index];
            const target_index = index_by_node.get(constraint.target_node) orelse continue;
            if (constraint.default_alignment) {
                try default_alignment_list.append(allocator, constraint);
                continue;
            }
            try constraint_list.append(allocator, constraint);
            const axis = anchorAxis(constraint.target_anchor);
            switch (axis) {
                .horizontal => {
                    horizontal_target_anchor_mask[target_index] |= anchorMaskBit(constraint.target_anchor);
                    try horizontal_constraint_list.append(allocator, constraint);
                },
                .vertical => {
                    vertical_target_anchor_mask[target_index] |= anchorMaskBit(constraint.target_anchor);
                    try vertical_constraint_list.append(allocator, constraint);
                },
            }
            switch (classifySelfConstraint(constraint, axis)) {
                .none, .size, .relative_size => {},
                .tautology, .conflict => continue,
            }
            switch (axis) {
                .horizontal => has_horizontal_target_constraint[target_index] = true,
                .vertical => has_vertical_target_constraint[target_index] = true,
            }
        }
        const constraints = try constraint_list.toOwnedSlice(allocator);
        errdefer allocator.free(constraints);
        var edges = std.ArrayList(NodeAdjacency.Edge).empty;
        defer edges.deinit(allocator);
        try edges.ensureTotalCapacity(allocator, constraints.len);
        for (constraints, 0..) |constraint, index| {
            edges.appendAssumeCapacity(.{ .node = index_by_node.get(constraint.target_node).?, .value = index });
        }
        var target_constraints = try NodeAdjacency.init(allocator, child_ids.len, edges.items);
        errdefer target_constraints.deinit(allocator);
        edges.clearRetainingCapacity();
        for (child_ids, 0..) |node_id, parent_index| {
            const node = state.source.getNode(node_id) orelse continue;
            if (!isGroupNode(node)) continue;
            const children = state.source.childrenOf(node_id) orelse continue;
            for (children) |child_id| {
                const child_index = index_by_node.get(child_id) orelse continue;
                try edges.append(allocator, .{ .node = child_index, .value = parent_index });
            }
        }
        var parent_groups = try NodeAdjacency.init(allocator, child_ids.len, edges.items);
        errdefer parent_groups.deinit(allocator);
        const group_order = try orderGroups(allocator, state, child_ids, &index_by_node, &parent_groups);
        errdefer allocator.free(group_order);
        const horizontal_constraints = try horizontal_constraint_list.toOwnedSlice(allocator);
        errdefer allocator.free(horizontal_constraints);
        const vertical_constraints = try vertical_constraint_list.toOwnedSlice(allocator);
        errdefer allocator.free(vertical_constraints);
        const default_alignment_constraints = try default_alignment_list.toOwnedSlice(allocator);
        errdefer allocator.free(default_alignment_constraints);

        return .{
            .allocator = allocator,
            .page_id = page_id,
            .child_ids = child_ids,
            .placement_root_ids = placement_root_ids,
            .constraints = constraints,
            .horizontal_constraints = horizontal_constraints,
            .vertical_constraints = vertical_constraints,
            .default_alignment_constraints = default_alignment_constraints,
            .index_by_node = index_by_node,
            .target_constraints = target_constraints,
            .parent_groups = parent_groups,
            .group_order = group_order,
            .has_horizontal_target_constraint = has_horizontal_target_constraint,
            .has_vertical_target_constraint = has_vertical_target_constraint,
            .horizontal_target_anchor_mask = horizontal_target_anchor_mask,
            .vertical_target_anchor_mask = vertical_target_anchor_mask,
        };
    }

    pub fn deinit(self: *PageLayoutGraph) void {
        self.target_constraints.deinit(self.allocator);
        self.parent_groups.deinit(self.allocator);
        self.allocator.free(self.group_order);
        self.index_by_node.deinit();
        self.allocator.free(self.child_ids);
        self.allocator.free(self.placement_root_ids);
        self.allocator.free(self.constraints);
        self.allocator.free(self.horizontal_constraints);
        self.allocator.free(self.vertical_constraints);
        self.allocator.free(self.default_alignment_constraints);
        self.allocator.free(self.has_horizontal_target_constraint);
        self.allocator.free(self.has_vertical_target_constraint);
        self.allocator.free(self.horizontal_target_anchor_mask);
        self.allocator.free(self.vertical_target_anchor_mask);
    }

    pub fn len(self: *const PageLayoutGraph) usize {
        return self.child_ids.len;
    }

    pub fn impliedBySplitEdges(self: *const PageLayoutGraph, constraint: Constraint) bool {
        if (constraint.group_split or constraint.source_extent_factor != 0) return false;
        const source = switch (constraint.source) {
            .page => return false,
            .node => |value| value,
        };
        if (source.node_id == constraint.target_node) return false;
        for (self.targetConstraintIndexes(constraint.target_node)) |target_index| {
            const target_cut = self.constraints[target_index];
            if (!target_cut.group_split or target_cut.target_anchor != constraint.target_anchor) continue;
            for (self.targetConstraintIndexes(source.node_id)) |source_index| {
                const source_cut = self.constraints[source_index];
                if (!source_cut.group_split or source_cut.target_anchor != source.anchor) continue;
                if (!target_cut.source.eql(source_cut.source)) continue;
                if (target_cut.source_extent_factor != source_cut.source_extent_factor) continue;
                if (approxEq(target_cut.offset, source_cut.offset + constraint.offset)) return true;
            }
        }
        return false;
    }

    pub fn hasSplitTargetAnchor(self: *const PageLayoutGraph, node_id: NodeId, anchor: Anchor) bool {
        for (self.targetConstraintIndexes(node_id)) |index| {
            const constraint = self.constraints[index];
            if (constraint.group_split and constraint.target_anchor == anchor) return true;
        }
        return false;
    }

    fn hasSplitChildrenOnAxis(self: *const PageLayoutGraph, node_id: NodeId, axis: Axis) bool {
        for (self.constraints) |constraint| {
            if (!constraint.group_split or constraint.default_alignment or constraint.role == .size) continue;
            if (anchorAxis(constraint.target_anchor) != axis) continue;
            switch (constraint.source) {
                .page => {},
                .node => |source| if (source.node_id == node_id) return true,
            }
        }
        return false;
    }

    pub fn hasSplitChildren(self: *const PageLayoutGraph, node_id: NodeId) bool {
        for (self.constraints) |constraint| {
            if (!constraint.group_split or constraint.role == .size) continue;
            switch (constraint.source) {
                .page => {},
                .node => |source| if (source.node_id == node_id) return true,
            }
        }
        return false;
    }

    pub fn indexOf(self: *const PageLayoutGraph, node_id: NodeId) ?usize {
        return self.index_by_node.get(node_id);
    }

    pub fn nodeAt(self: *const PageLayoutGraph, index: usize) NodeId {
        return self.child_ids[index];
    }

    pub fn childrenOf(self: *const PageLayoutGraph, state: *Workspace, node_id: NodeId) []const NodeId {
        _ = self;
        return state.source.childrenOf(node_id) orelse &.{};
    }

    pub fn parentGroupIndexes(self: *const PageLayoutGraph, child_id: NodeId) []const usize {
        return self.parent_groups.forNode(self.indexOf(child_id) orelse return &.{});
    }

    pub fn hasTargetConstraint(self: *const PageLayoutGraph, node_id: NodeId, axis: Axis, extra_constraints: []const Constraint) bool {
        if (self.indexOf(node_id)) |index| {
            switch (axis) {
                .horizontal => if (self.has_horizontal_target_constraint[index]) return true,
                .vertical => if (self.has_vertical_target_constraint[index]) return true,
            }
        }
        for (extra_constraints) |constraint| {
            if (constraint.target_node != node_id) continue;
            if (anchorAxis(constraint.target_anchor) == axis) return true;
        }
        return false;
    }

    pub fn hardTargetAnchorCount(self: *const PageLayoutGraph, node_id: NodeId, axis: Axis) usize {
        const index = self.indexOf(node_id) orelse return 0;
        return switch (axis) {
            .horizontal => anchorMaskCount(self.horizontal_target_anchor_mask[index]),
            .vertical => anchorMaskCount(self.vertical_target_anchor_mask[index]),
        };
    }

    pub fn constraintsOnAxis(self: *const PageLayoutGraph, axis: Axis) []const Constraint {
        return switch (axis) {
            .horizontal => self.horizontal_constraints,
            .vertical => self.vertical_constraints,
        };
    }

    pub fn targetConstraintIndexes(self: *const PageLayoutGraph, node_id: NodeId) []const usize {
        return self.target_constraints.forNode(self.indexOf(node_id) orelse return &.{});
    }

    pub fn constraintTargetingAnchor(self: *const PageLayoutGraph, node_id: NodeId, anchor: Anchor) ?Constraint {
        for (self.targetConstraintIndexes(node_id)) |index| {
            const constraint = self.constraints[index];
            if (constraint.target_anchor == anchor) return constraint;
        }
        return null;
    }

    pub fn groupChildren(self: *const PageLayoutGraph, state: *Workspace, group_id: NodeId) []const NodeId {
        return self.childrenOf(state, group_id);
    }

    pub fn groupSubgraph(self: *const PageLayoutGraph, allocator: std.mem.Allocator, state: *Workspace, group_id: NodeId) !NodeSubgraph {
        var subgraph = NodeSubgraph.init(allocator);
        errdefer subgraph.deinit();
        try self.collectGroupSubgraph(state, group_id, &subgraph);
        return subgraph;
    }

    fn collectGroupSubgraph(self: *const PageLayoutGraph, state: *Workspace, group_id: NodeId, subgraph: *NodeSubgraph) !void {
        const children = state.source.childrenOf(group_id) orelse return;
        for (children) |child_id| {
            if (self.indexOf(child_id)) |index| {
                if (subgraph.seen.contains(index)) continue;
                try subgraph.add(index);
            }
            const child = state.source.getNode(child_id) orelse return error.UnknownNode;
            if (isGroupNode(child)) try self.collectGroupSubgraph(state, child_id, subgraph);
        }
    }

    pub fn translateSubgraph(self: *const PageLayoutGraph, workspace: *AxisWorkspace, state: *Workspace, group_id: NodeId, delta: f32) !bool {
        if (approxEq(delta, 0)) return false;
        var subgraph = try self.groupSubgraph(self.allocator, state, group_id);
        defer subgraph.deinit();
        var changed = false;
        for (subgraph.indexes.items) |index| {
            changed = shiftAxisState(&workspace.states[index], delta) or changed;
        }
        return changed;
    }

    pub fn constraintClass(self: *const PageLayoutGraph, state: *Workspace, constraint: Constraint, axis: Axis) ConstraintClass {
        if (anchorAxis(constraint.target_anchor) != axis) return .wrong_axis;
        const target_index = self.indexOf(constraint.target_node) orelse return .external_source;
        _ = target_index;
        const target_node = state.source.getNode(constraint.target_node) orelse return .external_source;
        switch (classifySelfConstraint(constraint, axis)) {
            .none => {},
            .size, .relative_size => return .self_size,
            .tautology, .conflict => return .self_anchor,
        }
        if (isGroupNode(target_node)) return .group_target;
        return switch (constraint.source) {
            .page => .page_source,
            .node => |source| blk: {
                if (anchorAxis(source.anchor) != axis) break :blk .wrong_axis;
                const source_node = state.source.getNode(source.node_id) orelse break :blk .external_source;
                if (isGroupNode(source_node)) break :blk .group_source;
                if (self.indexOf(source.node_id) == null) break :blk .external_source;
                break :blk .normal;
            },
        };
    }
};

fn anchorMaskBit(anchor: Anchor) u8 {
    return switch (anchor) {
        .left, .bottom => 1 << 0,
        .right, .top => 1 << 1,
        .center_x, .center_y => 1 << 2,
    };
}

fn anchorMaskCount(mask: u8) usize {
    var value = mask;
    var count: usize = 0;
    while (value != 0) : (value >>= 1) {
        if ((value & 1) != 0) count += 1;
    }
    return count;
}

pub const AxisWorkspace = struct {
    allocator: std.mem.Allocator,
    graph: *const PageLayoutGraph,
    axis: Axis,
    states: []AxisState,
    hard_constraints: []const Constraint,
    soft_constraints: []const Constraint = &.{},
    propagation: ?*PropagationTracker = null,
    owns_states: bool = true,

    pub fn init(allocator: std.mem.Allocator, state: *Workspace, page_graph: *const PageLayoutGraph, axis: Axis) !AxisWorkspace {
        const states = try allocator.alloc(AxisState, page_graph.len());
        errdefer allocator.free(states);

        for (page_graph.child_ids, states) |child_id, *axis_state| {
            const node = state.source.getNode(child_id) orelse return error.UnknownNode;
            axis_state.* = .{};
            if (isGroupNode(node)) continue;
            if (page_graph.hasTargetConstraint(child_id, axis, &.{})) continue;
            switch (axis) {
                .horizontal => if (state.frame(node.id).*.x_set) {
                    axis_state.size = state.frame(node.id).*.width;
                    axis_state.start = state.frame(node.id).*.x;
                    axis_state.end = state.frame(node.id).*.x + state.frame(node.id).*.width;
                    axis_state.center = state.frame(node.id).*.x + state.frame(node.id).*.width / 2;
                },
                .vertical => if (state.frame(node.id).*.y_set) {
                    axis_state.size = state.frame(node.id).*.height;
                    axis_state.start = state.frame(node.id).*.y;
                    axis_state.end = state.frame(node.id).*.y + state.frame(node.id).*.height;
                    axis_state.center = state.frame(node.id).*.y + state.frame(node.id).*.height / 2;
                },
            }
        }

        return .{
            .allocator = allocator,
            .graph = page_graph,
            .axis = axis,
            .states = states,
            .hard_constraints = page_graph.constraintsOnAxis(axis),
        };
    }

    pub fn borrow(parent: *const AxisWorkspace, states: []AxisState, soft_constraints: []const Constraint) AxisWorkspace {
        return .{
            .allocator = parent.allocator,
            .graph = parent.graph,
            .axis = parent.axis,
            .states = states,
            .hard_constraints = parent.hard_constraints,
            .soft_constraints = soft_constraints,
            .propagation = null,
            .owns_states = false,
        };
    }

    pub fn deinit(self: *AxisWorkspace) void {
        if (self.owns_states) self.allocator.free(self.states);
    }

    pub fn indexOf(self: *const AxisWorkspace, node_id: NodeId) ?usize {
        return self.graph.indexOf(node_id);
    }

    pub fn nodeAt(self: *const AxisWorkspace, index: usize) NodeId {
        return self.graph.nodeAt(index);
    }

    pub fn stateOf(self: *AxisWorkspace, node_id: NodeId) ?*AxisState {
        const index = self.indexOf(node_id) orelse return null;
        return &self.states[index];
    }

    pub fn stateOfConst(self: *const AxisWorkspace, node_id: NodeId) ?*const AxisState {
        const index = self.indexOf(node_id) orelse return null;
        return &self.states[index];
    }

    pub fn dependencyComponents(self: *const AxisWorkspace, allocator: std.mem.Allocator, state: *Workspace, policy: ComponentPolicy) !ComponentSet {
        return try ComponentSet.init(allocator, state, self, policy);
    }
};

pub const ComponentSet = struct {
    allocator: std.mem.Allocator,
    workspace: *const AxisWorkspace,
    parent: []usize,
    page_dependent: []bool,
    members: NodeAdjacency = .{},
    roots: []usize = &.{},

    pub fn init(allocator: std.mem.Allocator, state: *Workspace, workspace: *const AxisWorkspace, policy: ComponentPolicy) !ComponentSet {
        const len = workspace.graph.len();
        const parent = try allocator.alloc(usize, len);
        errdefer allocator.free(parent);
        const page_dependent = try allocator.alloc(bool, len);
        errdefer allocator.free(page_dependent);

        var set = ComponentSet{
            .allocator = allocator,
            .workspace = workspace,
            .parent = parent,
            .page_dependent = page_dependent,
        };
        for (set.parent, set.page_dependent, 0..) |*p, *dependent, index| {
            p.* = index;
            dependent.* = false;
        }

        if (policy.include_containment) try set.unionContainment(state);
        set.markKnownAnchors();
        try set.unionConstraintSlice(state, workspace.hard_constraints, policy);
        try set.unionConstraintSlice(state, workspace.soft_constraints, policy);
        const edges = try allocator.alloc(NodeAdjacency.Edge, len);
        defer allocator.free(edges);
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, len);
        defer seen.deinit(allocator);
        var roots = std.ArrayList(usize).empty;
        defer roots.deinit(allocator);
        for (edges, 0..) |*edge, index| {
            const root = set.find(index);
            edge.* = .{ .node = root, .value = index };
            if (!seen.isSet(root)) {
                try roots.append(allocator, root);
                seen.set(root);
            }
        }
        set.members = try NodeAdjacency.init(allocator, len, edges);
        errdefer set.members.deinit(allocator);
        set.roots = try roots.toOwnedSlice(allocator);
        return set;
    }

    pub fn deinit(self: *ComponentSet) void {
        self.members.deinit(self.allocator);
        self.allocator.free(self.roots);
        self.allocator.free(self.parent);
        self.allocator.free(self.page_dependent);
    }

    fn find(self: *ComponentSet, index: usize) usize {
        var root = index;
        while (self.parent[root] != root) root = self.parent[root];
        var current = index;
        while (self.parent[current] != root) {
            const next = self.parent[current];
            self.parent[current] = root;
            current = next;
        }
        return root;
    }

    pub fn findConst(self: *const ComponentSet, index: usize) usize {
        var current = index;
        while (self.parent[current] != current) {
            current = self.parent[current];
        }
        return current;
    }

    pub fn contains(self: *const ComponentSet, component_root: usize, index: usize) bool {
        return self.findConst(index) == component_root;
    }

    pub fn isPageDependent(self: *const ComponentSet, component_root: usize) bool {
        return self.page_dependent[self.findConst(component_root)];
    }

    fn markPageDependent(self: *ComponentSet, index: usize) void {
        self.page_dependent[self.find(index)] = true;
    }

    fn merge(self: *ComponentSet, a: usize, b: usize) void {
        const a_root = self.find(a);
        const b_root = self.find(b);
        if (a_root == b_root) return;
        self.parent[b_root] = a_root;
        self.page_dependent[a_root] = self.page_dependent[a_root] or self.page_dependent[b_root];
    }

    pub fn rootIndexes(self: *const ComponentSet) []const usize {
        return self.roots;
    }

    pub fn memberIndexes(self: *const ComponentSet, component_root: usize) []const usize {
        return self.members.forNode(self.findConst(component_root));
    }

    pub fn fallbackRootIndex(self: *const ComponentSet, state: *Workspace, component_root: usize) ?usize {
        for (self.memberIndexes(component_root)) |index| {
            const node = state.source.getNode(self.workspace.nodeAt(index)) orelse continue;
            if (isGroupNode(node)) continue;
            return index;
        }
        return null;
    }

    pub fn axisFallbackRootIndex(self: *const ComponentSet, state: *Workspace, component_root: usize) ?usize {
        var fallback: ?usize = null;
        var split_frame: ?usize = null;
        for (self.memberIndexes(component_root)) |index| {
            const child_id = self.workspace.nodeAt(index);
            const axis_state = self.workspace.states[index];
            const node = state.source.getNode(child_id) orelse continue;
            if (isGroupNode(node)) {
                // Equal cuts position every child relative to their frame. Seed
                // that frame when it has a width but no horizontal origin;
                // choosing an arbitrary cell can place earlier cells off-page.
                if (self.workspace.axis == .horizontal and axis_state.size != null and
                    axis_state.start == null and axis_state.end == null and axis_state.center == null and
                    self.workspace.graph.hasSplitChildrenOnAxis(child_id, .horizontal))
                {
                    split_frame = index;
                }
                continue;
            }
            if (fallback == null) fallback = index;
            if (axis_state.start == null and !self.workspace.graph.hasTargetConstraint(child_id, self.workspace.axis, self.workspace.soft_constraints)) return index;
        }
        return split_frame orelse fallback;
    }

    fn unionContainment(self: *ComponentSet, state: *Workspace) !void {
        for (self.workspace.graph.child_ids, 0..) |node_id, index| {
            const node = state.source.getNode(node_id) orelse return error.UnknownNode;
            if (!isGroupNode(node)) continue;
            const children = state.source.childrenOf(node_id) orelse continue;
            for (children) |child_id| {
                const child_index = self.workspace.indexOf(child_id) orelse continue;
                self.merge(index, child_index);
            }
        }
    }

    fn markKnownAnchors(self: *ComponentSet) void {
        for (self.workspace.states, 0..) |axis_state, index| {
            if (axis_state.start != null or axis_state.end != null or axis_state.center != null) {
                self.markPageDependent(index);
            }
        }
    }

    fn unionConstraintSlice(self: *ComponentSet, state: *Workspace, constraints: []const Constraint, policy: ComponentPolicy) !void {
        for (constraints) |constraint| {
            const class = self.workspace.graph.constraintClass(state, constraint, self.workspace.axis);
            switch (class) {
                .wrong_axis, .self_size, .self_anchor => continue,
                .external_source => {
                    if (self.workspace.indexOf(constraint.target_node)) |target_index| {
                        self.markPageDependent(target_index);
                    }
                    continue;
                },
                .group_target => switch (policy.group_targets) {
                    .include => {},
                    .ignore => continue,
                    .group_dependencies => {
                        try self.mergeGroupTargetDependency(state, constraint);
                        continue;
                    },
                },
                .normal, .page_source, .group_source => {},
            }
            if (self.workspace.indexOf(constraint.target_node)) |target_index| {
                switch (constraint.source) {
                    .page => self.markPageDependent(target_index),
                    .node => |source| {
                        const source_index = self.workspace.indexOf(source.node_id) orelse {
                            self.markPageDependent(target_index);
                            continue;
                        };
                        self.merge(target_index, source_index);
                    },
                }
            }
        }
    }

    fn mergeGroupTargetDependency(self: *ComponentSet, state: *Workspace, constraint: Constraint) !void {
        const target_index = self.workspace.indexOf(constraint.target_node) orelse return;
        const target_node = state.source.getNode(constraint.target_node) orelse return error.UnknownNode;
        if (!isGroupNode(target_node)) return;

        const source = switch (constraint.source) {
            .page => {
                self.markPageDependent(target_index);
                return;
            },
            .node => |node_source| node_source,
        };
        if (anchorAxis(source.anchor) != self.workspace.axis) return;

        const source_index = self.workspace.indexOf(source.node_id) orelse return;
        self.merge(target_index, source_index);
    }
};

pub const NodeSubgraph = struct {
    allocator: std.mem.Allocator,
    indexes: std.ArrayList(usize),
    seen: std.AutoHashMap(usize, void),

    pub fn init(allocator: std.mem.Allocator) NodeSubgraph {
        return .{ .allocator = allocator, .indexes = .empty, .seen = std.AutoHashMap(usize, void).init(allocator) };
    }

    pub fn deinit(self: *NodeSubgraph) void {
        self.seen.deinit();
        self.indexes.deinit(self.allocator);
    }

    pub fn add(self: *NodeSubgraph, index: usize) !void {
        if (self.seen.contains(index)) return;
        try self.indexes.ensureUnusedCapacity(self.allocator, 1);
        try self.seen.put(index, {});
        self.indexes.appendAssumeCapacity(index);
    }
};

pub const isGroupNode = model.isGroupNode;

pub const anchorAxis = model.anchorAxis;

pub const SelfConstraint = union(enum) {
    none: void,
    tautology: void,
    conflict: void,
    size: f32,
    /// The size equals `offset + factor * extent(node)` on the same axis.
    relative_size: RelativeSize,
};

pub const RelativeSize = struct {
    offset: f32,
    factor: f32,
    node: NodeId,
};

pub fn classifySelfConstraint(constraint: Constraint, axis: Axis) SelfConstraint {
    const node_source = switch (constraint.source) {
        .node => |ns| ns,
        .page => return .{ .none = {} },
    };
    if (node_source.node_id != constraint.target_node) return .{ .none = {} };
    if (anchorAxis(node_source.anchor) != axis) return .{ .none = {} };
    if (anchorAxis(constraint.target_anchor) != axis) return .{ .none = {} };
    if (node_source.anchor == constraint.target_anchor) {
        return if (approxEq(constraint.offset, 0))
            .{ .tautology = {} }
        else
            .{ .conflict = {} };
    }
    if (sizeFromAnchorPair(constraint.target_anchor, node_source.anchor, constraint.offset)) |size| {
        if (constraint.extent_node) |node| {
            // The anchor pair scales the whole affine source term alike.
            const scale = sizeFromAnchorPair(constraint.target_anchor, node_source.anchor, 1).?;
            return .{ .relative_size = .{ .offset = size, .factor = scale * constraint.source_extent_factor, .node = node } };
        }
        return .{ .size = size };
    }
    return .{ .none = {} };
}

/// The current extent of a placement or the page on the workspace axis.
pub fn axisExtent(state: *Workspace, workspace: *const AxisWorkspace, id: NodeId) !?f32 {
    if (id == workspace.graph.page_id) {
        const frame = state.frame(id).*;
        return if (workspace.axis == .horizontal) frame.width else frame.height;
    }
    if (workspace.indexOf(id)) |index| return workspace.states[index].size;
    const node = state.source.getNode(id) orelse return error.UnknownNode;
    const geometry = state.geometry.get(node.id) orelse return null;
    return if (workspace.axis == .horizontal) geometry.frame.width else geometry.frame.height;
}

pub fn relativeSize(state: *Workspace, workspace: *const AxisWorkspace, relative: RelativeSize) !?f32 {
    const extent = (try axisExtent(state, workspace, relative.node)) orelse return null;
    return relative.offset + relative.factor * extent;
}

pub fn constraintSourceValue(state: *Workspace, workspace: *const AxisWorkspace, source: ConstraintSource) !?f32 {
    return switch (source) {
        .page => |anchor| blk: {
            if (anchorAxis(anchor) != workspace.axis) return error.ConstraintAxisMismatch;
            const page = state.source.getNode(workspace.graph.page_id) orelse return error.UnknownNode;
            break :blk anchorValue(state.frame(page.id).*, anchor);
        },
        .node => |node_source| blk: {
            if (anchorAxis(node_source.anchor) != workspace.axis) return error.ConstraintAxisMismatch;
            if (workspace.indexOf(node_source.node_id)) |index| {
                break :blk axisAnchorValue(workspace.states[index], node_source.anchor);
            }

            const source_node = state.source.getNode(node_source.node_id) orelse return error.UnknownNode;
            const geometry = state.geometry.get(source_node.id) orelse break :blk null;
            if (!anchorKnown(geometry.frame, node_source.anchor)) break :blk null;
            break :blk anchorValue(geometry.frame, node_source.anchor);
        },
    };
}

pub fn constraintAffineSourceValue(state: *Workspace, workspace: *const AxisWorkspace, constraint: Constraint) !?f32 {
    const anchor = (try constraintSourceValue(state, workspace, constraint.source)) orelse return null;
    if (constraint.source_extent_factor == 0) return anchor;
    const id = constraint.extent_node orelse switch (constraint.source) {
        .page => workspace.graph.page_id,
        .node => |node| node.node_id,
    };
    const extent = (try axisExtent(state, workspace, id)) orelse return null;
    return anchor + constraint.source_extent_factor * extent;
}

pub fn axisAnchorValue(state: AxisState, anchor: Anchor) ?f32 {
    return switch (anchor) {
        .left, .bottom => state.start,
        .right, .top => state.end,
        .center_x, .center_y => state.center,
    };
}

pub fn axisAnchorSource(state: AxisState, anchor: Anchor) ?Constraint {
    return switch (anchor) {
        .left, .bottom => state.start_source,
        .right, .top => state.end_source,
        .center_x, .center_y => state.center_source,
    };
}

pub fn setAxisAnchor(state: *AxisState, anchor: Anchor, value: f32, source: ?Constraint) !bool {
    if (updateSourcedAxisAnchor(state, anchor, value, source)) |changed| return changed;
    if (try overrideDefaultDerivedAnchor(state, anchor, value, source)) return true;
    return switch (anchor) {
        .left, .bottom => try setOptionalFloat(&state.start, &state.start_source, value, source),
        .right, .top => try setOptionalFloat(&state.end, &state.end_source, value, source),
        .center_x, .center_y => try setOptionalFloat(&state.center, &state.center_source, value, source),
    };
}

fn updateSourcedAxisAnchor(state: *AxisState, anchor: Anchor, value: f32, source: ?Constraint) ?bool {
    if (source == null) return null;
    const source_value = source.?;
    const current = switch (anchor) {
        .left, .bottom => state.start,
        .right, .top => state.end,
        .center_x, .center_y => state.center,
    } orelse return null;
    if (approxEq(current, value)) return false;

    const current_source = switch (anchor) {
        .left, .bottom => state.start_source,
        .right, .top => state.end_source,
        .center_x, .center_y => state.center_source,
    } orelse return null;
    if (!constraintsEquivalent(current_source, source_value)) return null;

    switch (anchor) {
        .left, .bottom => {
            state.start = value;
            state.start_source = source;
        },
        .right, .top => {
            state.end = value;
            state.end_source = source;
        },
        .center_x, .center_y => {
            state.center = value;
            state.center_source = source;
        },
    }
    clearDerivedAnchorsAfterSourcedUpdate(state, anchor);
    return true;
}

fn clearDerivedAnchorsAfterSourcedUpdate(state: *AxisState, changed_anchor: Anchor) void {
    const preserve_size = state.size_is_default or state.size_source != null;
    if (!preserve_size) {
        if (state.size_source == null) state.size = null;
        if (state.center_source == null) state.center = null;
        return;
    }

    switch (changed_anchor) {
        .left, .bottom => {
            if (state.end_source == null) state.end = null;
            if (state.center_source == null) state.center = null;
        },
        .right, .top => {
            if (state.start_source == null) state.start = null;
            if (state.center_source == null) state.center = null;
        },
        .center_x, .center_y => {
            if (state.start_source == null) state.start = null;
            if (state.end_source == null) state.end = null;
        },
    }
}

fn overrideDefaultDerivedAnchor(state: *AxisState, anchor: Anchor, value: f32, source: ?Constraint) !bool {
    if (!state.size_is_default) return false;

    return switch (anchor) {
        .left, .bottom => blk: {
            if (state.start) |current| {
                if (approxEq(current, value)) break :blk false;
                if (state.start_source != null) break :blk false;
                if (state.end != null) {
                    state.start = value;
                    state.start_source = source;
                    state.size = null;
                    state.size_source = null;
                    state.size_is_default = false;
                    state.center = null;
                    state.center_source = null;
                    break :blk true;
                }
            }
            break :blk false;
        },
        .right, .top => blk: {
            if (state.end) |current| {
                if (approxEq(current, value)) break :blk false;
                if (state.end_source != null) break :blk false;
                if (state.start != null) {
                    state.end = value;
                    state.end_source = source;
                    state.size = null;
                    state.size_source = null;
                    state.size_is_default = false;
                    state.center = null;
                    state.center_source = null;
                    break :blk true;
                }
            }
            break :blk false;
        },
        .center_x, .center_y => false,
    };
}

pub fn moveDefaultSizedAnchor(state: *AxisState, anchor: Anchor, value: f32, source: ?Constraint) !bool {
    if (!state.size_is_default or state.size == null) return false;

    return switch (anchor) {
        .left, .bottom => blk: {
            if (state.start) |current| if (approxEq(current, value)) break :blk false;
            state.start = value;
            state.start_source = source;
            state.end = null;
            state.end_source = null;
            state.center = null;
            state.center_source = null;
            break :blk true;
        },
        .right, .top => blk: {
            if (state.end) |current| if (approxEq(current, value)) break :blk false;
            state.end = value;
            state.end_source = source;
            state.start = null;
            state.start_source = null;
            state.center = null;
            state.center_source = null;
            break :blk true;
        },
        .center_x, .center_y => blk: {
            if (state.center) |current| if (approxEq(current, value)) break :blk false;
            state.center = value;
            state.center_source = source;
            state.start = null;
            state.start_source = null;
            state.end = null;
            state.end_source = null;
            break :blk true;
        },
    };
}

pub fn replaceAxisAnchor(state: *AxisState, anchor: Anchor, value: f32, source: ?Constraint) bool {
    switch (anchor) {
        .left, .bottom => {
            if (state.start) |current| {
                if (approxEq(current, value) and constraintsEquivalentOptional(state.start_source, source)) return false;
            }
            state.start = value;
            state.start_source = source;
            state.end = null;
            state.end_source = null;
            state.size = null;
            state.size_source = null;
            state.size_is_default = false;
            state.center = null;
            state.center_source = null;
        },
        .right, .top => {
            if (state.end) |current| {
                if (approxEq(current, value) and constraintsEquivalentOptional(state.end_source, source)) return false;
            }
            state.end = value;
            state.end_source = source;
            state.start = null;
            state.start_source = null;
            state.size = null;
            state.size_source = null;
            state.size_is_default = false;
            state.center = null;
            state.center_source = null;
        },
        .center_x, .center_y => {
            if (state.center) |current| {
                if (approxEq(current, value) and constraintsEquivalentOptional(state.center_source, source)) return false;
            }
            state.center = value;
            state.center_source = source;
            state.start = null;
            state.start_source = null;
            state.end = null;
            state.end_source = null;
            state.size = null;
            state.size_source = null;
            state.size_is_default = false;
        },
    }
    return true;
}

pub fn reconcileAxisState(state: *AxisState) !bool {
    var changed = false;
    var progress = true;

    while (progress) {
        progress = false;

        if (state.start != null and state.end != null) {
            const size = state.end.? - state.start.?;
            try ensureNonNegativeSize(size);
            progress = (try setAxisSize(state, size, null)) or progress;
            progress = (try setOptionalFloat(&state.center, &state.center_source, state.start.? + size / 2, null)) or progress;
        }

        if (state.start != null and state.size != null) {
            progress = (try setOptionalFloat(&state.end, &state.end_source, state.start.? + state.size.?, null)) or progress;
            progress = (try setOptionalFloat(&state.center, &state.center_source, state.start.? + state.size.? / 2, null)) or progress;
        }

        if (state.end != null and state.size != null) {
            progress = (try setOptionalFloat(&state.start, &state.start_source, state.end.? - state.size.?, null)) or progress;
            progress = (try setOptionalFloat(&state.center, &state.center_source, state.start.? + state.size.? / 2, null)) or progress;
        }

        if (state.center != null and state.size != null) {
            progress = (try setOptionalFloat(&state.start, &state.start_source, state.center.? - state.size.? / 2, null)) or progress;
            progress = (try setOptionalFloat(&state.end, &state.end_source, state.center.? + state.size.? / 2, null)) or progress;
        }

        if (state.start != null and state.center != null) {
            const half = state.center.? - state.start.?;
            const size = half * 2;
            try ensureNonNegativeSize(size);
            progress = (try setAxisSize(state, size, null)) or progress;
            progress = (try setOptionalFloat(&state.end, &state.end_source, state.start.? + size, null)) or progress;
        }

        if (state.end != null and state.center != null) {
            const half = state.end.? - state.center.?;
            const size = half * 2;
            try ensureNonNegativeSize(size);
            progress = (try setAxisSize(state, size, null)) or progress;
            progress = (try setOptionalFloat(&state.start, &state.start_source, state.end.? - size, null)) or progress;
        }

        changed = progress or changed;
    }

    return changed;
}

fn ensureNonNegativeSize(size: f32) !void {
    if (size < -ConstraintTolerance) return error.NegativeFrameSize;
}

fn setOptionalFloat(slot: *?f32, source_slot: *?Constraint, value: f32, source: ?Constraint) !bool {
    if (slot.*) |current| {
        if (approxEq(current, value)) return false;
        return error.ConstraintConflict;
    }
    slot.* = value;
    source_slot.* = source;
    return true;
}

fn constraintsEquivalent(a: Constraint, b: Constraint) bool {
    if (a.target_node != b.target_node) return false;
    if (a.target_anchor != b.target_anchor) return false;
    if (!approxEq(a.offset, b.offset)) return false;
    if (a.source_extent_factor != b.source_extent_factor) return false;
    if (a.extent_node != b.extent_node) return false;
    return a.source.eql(b.source);
}

fn constraintsEquivalentOptional(a: ?Constraint, b: ?Constraint) bool {
    if (a == null or b == null) return a == null and b == null;
    return constraintsEquivalent(a.?, b.?);
}

/// Apply a size that depends on another extent. Anchors that were only
/// derived from an earlier default or relative size are recomputed.
pub fn setRelativeAxisSize(state: *AxisState, value: f32, source: Constraint) !bool {
    if (state.size) |current| {
        if (approxEq(current, value)) return false;
        const same_source = if (state.size_source) |existing| constraintsEquivalent(existing, source) else false;
        if (!state.size_is_default and !same_source) return error.ConstraintConflict;
    }
    if (state.start_source == null) state.start = null;
    if (state.end_source == null) state.end = null;
    if (state.center_source == null) state.center = null;
    state.size = value;
    state.size_source = source;
    state.size_is_default = false;
    _ = try reconcileAxisState(state);
    return true;
}

pub fn setAxisSize(state: *AxisState, value: f32, source: ?Constraint) !bool {
    if (state.size) |current| {
        if (approxEq(current, value)) {
            return false;
        }
        if (state.size_is_default) {
            state.size = value;
            state.size_source = source;
            state.size_is_default = false;
            return true;
        }
        return error.ConstraintConflict;
    }

    state.size = value;
    state.size_source = source;
    state.size_is_default = false;
    return true;
}

pub fn anchorKnown(frame: Frame, anchor: Anchor) bool {
    return switch (anchor) {
        .left, .right, .center_x => frame.x_set,
        .top, .bottom, .center_y => frame.y_set,
    };
}

pub fn anchorValue(frame: Frame, anchor: Anchor) f32 {
    return switch (anchor) {
        .left => frame.x,
        .right => frame.x + frame.width,
        .top => frame.y + frame.height,
        .bottom => frame.y,
        .center_x => frame.x + frame.width / 2,
        .center_y => frame.y + frame.height / 2,
    };
}

const AnchorRole = enum { start, end, center };

fn anchorRole(anchor: Anchor) AnchorRole {
    return switch (anchor) {
        .left, .bottom => .start,
        .right, .top => .end,
        .center_x, .center_y => .center,
    };
}

fn sizeFromAnchorPair(target: Anchor, source: Anchor, offset: f32) ?f32 {
    return switch (anchorRole(target)) {
        .end => switch (anchorRole(source)) {
            .start => offset,
            .center => offset * 2,
            .end => null,
        },
        .start => switch (anchorRole(source)) {
            .end => -offset,
            .center => -offset * 2,
            .start => null,
        },
        .center => switch (anchorRole(source)) {
            .start => offset * 2,
            .end => -offset * 2,
            .center => null,
        },
    };
}

pub fn shiftAxisState(state: *AxisState, delta: f32) bool {
    if (approxEq(delta, 0)) return false;
    var changed = false;
    if (state.start) |value| {
        state.start = value + delta;
        changed = true;
    }
    if (state.end) |value| {
        state.end = value + delta;
        changed = true;
    }
    if (state.center) |value| {
        state.center = value + delta;
        changed = true;
    }
    return changed;
}

pub fn approxEq(a: f32, b: f32) bool {
    const diff = if (a > b) a - b else b - a;
    return diff < ConstraintTolerance;
}
