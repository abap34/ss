const std = @import("std");
const model = @import("model");
const document_state = @import("document_state.zig");

const Slot = struct {
    target_node: model.NodeId,
    axis: model.Axis,
    role: model.ConstraintRole,

    fn init(target_node: model.NodeId, target_anchor: model.Anchor, role: model.ConstraintRole) Slot {
        return .{
            .target_node = target_node,
            .axis = model.anchorAxis(target_anchor),
            .role = role,
        };
    }
};

const WinnerMap = std.AutoHashMap(Slot, usize);

/// The placements inside each group that an active position update moves.
const MovedGroups = struct {
    allocator: std.mem.Allocator,
    subtrees: std.AutoHashMapUnmanaged(usize, Subtree) = .empty,
    /// The updates whose group holds the placement.
    containing: std.AutoHashMapUnmanaged(model.NodeId, std.ArrayList(usize)) = .empty,

    const Subtree = std.AutoHashMapUnmanaged(model.NodeId, void);

    fn deinit(self: *MovedGroups) void {
        var subtrees = self.subtrees.valueIterator();
        while (subtrees.next()) |nodes| nodes.deinit(self.allocator);
        self.subtrees.deinit(self.allocator);
        var lists = self.containing.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.containing.deinit(self.allocator);
    }

    fn add(self: *MovedGroups, state: *document_state.DocumentState, update_index: usize, group: model.NodeId) !void {
        const entry = try self.subtrees.getOrPutValue(self.allocator, update_index, .empty);
        try self.collect(state, group, entry.value_ptr);
        var nodes = entry.value_ptr.keyIterator();
        while (nodes.next()) |node| {
            const list = try self.containing.getOrPutValue(self.allocator, node.*, .empty);
            try list.value_ptr.append(self.allocator, update_index);
        }
    }

    fn collect(self: *MovedGroups, state: *document_state.DocumentState, node_id: model.NodeId, nodes: *Subtree) !void {
        if ((try nodes.getOrPut(self.allocator, node_id)).found_existing) return;
        for (state.childrenOf(node_id) orelse return) |child_id| try self.collect(state, child_id, nodes);
    }

    fn updatesAround(self: *const MovedGroups, node_id: model.NodeId) []const usize {
        return if (self.containing.get(node_id)) |list| list.items else &.{};
    }

    fn holds(self: *const MovedGroups, update_index: usize, node_id: model.NodeId) bool {
        const nodes = self.subtrees.get(update_index) orelse return false;
        return nodes.contains(node_id);
    }
};

pub fn resolve(state: *document_state.DocumentState) !void {
    state.constraints.overridden.clearRetainingCapacity();
    for (state.constraints.updates.items) |*update| update.active = false;
    if (state.constraints.updates.items.len == 0) return;

    var winners = WinnerMap.init(state.allocator);
    defer winners.deinit();
    try winners.ensureTotalCapacity(@intCast(state.constraints.updates.items.len));
    for (state.constraints.updates.items, 0..) |update, index| {
        const result = winners.getOrPutAssumeCapacity(Slot.init(update.target_node, update.target_anchor, update.role));
        if (!result.found_existing or update.scope_depth <= state.constraints.updates.items[result.value_ptr.*].scope_depth) {
            result.value_ptr.* = index;
        }
    }
    for (state.constraints.updates.items, 0..) |*update, index| {
        update.active = winners.get(Slot.init(update.target_node, update.target_anchor, update.role)) == index;
    }

    var groups = MovedGroups{ .allocator = state.allocator };
    defer groups.deinit();
    for (state.constraints.updates.items, 0..) |update, index| {
        if (!update.active or update.role != .position) continue;
        const node = state.getNode(update.target_node) orelse continue;
        if (model.isGroupNode(node)) try groups.add(state, index, update.target_node);
    }
    try resolveOverlappingUpdates(state.constraints.updates.items, &groups, state.allocator);

    var active_constraints = std.ArrayList(model.Constraint).empty;
    errdefer active_constraints.deinit(state.allocator);
    for (state.constraints.active.items) |constraint| {
        if (isMaskedByWinner(state.constraints.updates.items, &winners, &groups, constraint)) {
            try state.constraints.overridden.append(state.allocator, constraint);
        } else {
            try active_constraints.append(state.allocator, constraint);
        }
    }
    for (state.constraints.updates.items) |update| {
        const replacement = update.replacement orelse continue;
        if (update.active) {
            try active_constraints.append(state.allocator, replacement);
        } else {
            try state.constraints.overridden.append(state.allocator, replacement);
        }
    }
    state.constraints.active.deinit(state.allocator);
    state.constraints.active = active_constraints;
}

fn isMaskedByWinner(
    updates: []const model.ConstraintUpdate,
    winners: *const WinnerMap,
    groups: *const MovedGroups,
    constraint: model.Constraint,
) bool {
    const slot = Slot.init(constraint.target_node, constraint.target_anchor, constraint.role);
    if (winners.get(slot)) |winner_index| {
        if (updates[winner_index].active and updates[winner_index].scope_depth <= constraint.scope_depth) return true;
    }
    if (constraint.role != .position) return false;

    for (groups.updatesAround(constraint.target_node)) |update_index| {
        const update = updates[update_index];
        if (!update.active) continue;
        if (model.anchorAxis(update.target_anchor) != model.anchorAxis(constraint.target_anchor)) continue;
        if (update.scope_depth > constraint.scope_depth) continue;
        switch (constraint.source) {
            .page => return true,
            .node => |source| if (!groups.holds(update_index, source.node_id)) return true,
        }
    }
    return false;
}

/// Of two updates that move the same placement along an axis, directly or with
/// its group, only the one with the greater authority stays active.
fn resolveOverlappingUpdates(
    updates: []model.ConstraintUpdate,
    groups: *const MovedGroups,
    allocator: std.mem.Allocator,
) !void {
    const suppressed = try allocator.alloc(bool, updates.len);
    defer allocator.free(suppressed);
    @memset(suppressed, false);

    for (updates, 0..) |inner, inner_index| {
        if (!inner.active or inner.role != .position) continue;
        const axis = model.anchorAxis(inner.target_anchor);
        for (groups.updatesAround(inner.target_node)) |outer_index| {
            const outer = updates[outer_index];
            if (outer_index == inner_index or model.anchorAxis(outer.target_anchor) != axis) continue;
            const weaker = if (hasGreaterAuthority(outer, outer_index, inner, inner_index)) inner_index else outer_index;
            suppressed[weaker] = true;
        }
    }
    for (updates, suppressed) |*update, is_suppressed| {
        if (is_suppressed) update.active = false;
    }
}

fn hasGreaterAuthority(
    candidate: model.ConstraintUpdate,
    candidate_index: usize,
    update: model.ConstraintUpdate,
    update_index: usize,
) bool {
    if (candidate.scope_depth != update.scope_depth) return candidate.scope_depth < update.scope_depth;
    return candidate_index > update_index;
}
