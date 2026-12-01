const std = @import("std");
const model = @import("model");

const Allocator = model.Allocator;
const NodeId = model.NodeId;
const Anchor = model.Anchor;
const Constraint = model.Constraint;
const ConstraintSource = model.ConstraintSource;
const ConstraintRole = model.ConstraintRole;

/// Layout relations carry only finite offsets and extent factors.
pub fn isFinite(constraint: Constraint) bool {
    return std.math.isFinite(constraint.offset) and std.math.isFinite(constraint.source_extent_factor);
}

pub const DocumentConstraints = struct {
    active: std.ArrayList(Constraint) = .empty,
    updates: std.ArrayList(model.ConstraintUpdate) = .empty,
    overridden: std.ArrayList(Constraint) = .empty,
    default_alignments_collected: bool = false,

    pub fn deinit(self: *DocumentConstraints, allocator: Allocator) void {
        self.active.deinit(allocator);
        self.updates.deinit(allocator);
        self.overridden.deinit(allocator);
    }

    pub fn addAnchor(
        self: *DocumentConstraints,
        allocator: Allocator,
        target_node: NodeId,
        target_anchor: Anchor,
        source: ConstraintSource,
        offset: f32,
        origin: ?model.SourceOrigin,
    ) !void {
        try self.addAnchorAtScope(allocator, target_node, target_anchor, source, offset, origin, 0);
    }

    pub fn addAnchorAtScope(
        self: *DocumentConstraints,
        allocator: Allocator,
        target_node: NodeId,
        target_anchor: Anchor,
        source: ConstraintSource,
        offset: f32,
        origin: ?model.SourceOrigin,
        scope_depth: u32,
    ) !void {
        if (!std.math.isFinite(offset)) return error.NonFiniteConstraintOffset;
        const constraint = Constraint{
            .target_node = target_node,
            .target_anchor = target_anchor,
            .source = source,
            .offset = offset,
            .origin = origin,
            .role = model.constraintRoleForRelation(target_node, target_anchor, source),
            .scope_depth = scope_depth,
        };
        try self.active.append(allocator, constraint);
    }

    pub fn addUpdate(
        self: *DocumentConstraints,
        allocator: Allocator,
        target_node: NodeId,
        target_anchor: Anchor,
        role: ConstraintRole,
        scope_depth: u32,
        replacement_source: ?ConstraintSource,
        replacement_offset: f32,
        origin: ?model.SourceOrigin,
    ) !void {
        const replacement: ?Constraint = if (replacement_source) |source| .{
            .target_node = target_node,
            .target_anchor = target_anchor,
            .source = source,
            .offset = replacement_offset,
        } else null;
        try self.addUpdateReplacing(allocator, target_node, target_anchor, role, scope_depth, replacement, origin);
    }

    /// Record an update of the slot of `target_node.target_anchor`. A
    /// replacement keeps its endpoints and takes the update's scope and origin.
    pub fn addUpdateReplacing(
        self: *DocumentConstraints,
        allocator: Allocator,
        target_node: NodeId,
        target_anchor: Anchor,
        role: ConstraintRole,
        scope_depth: u32,
        replacement: ?Constraint,
        origin: ?model.SourceOrigin,
    ) !void {
        if (replacement) |rule| if (!isFinite(rule)) return error.NonFiniteConstraintOffset;
        try self.updates.append(allocator, .{
            .target_node = target_node,
            .target_anchor = target_anchor,
            .role = role,
            .scope_depth = scope_depth,
            .replacement = if (replacement) |rule| blk: {
                var value = rule;
                value.origin = origin;
                value.role = role;
                value.scope_depth = scope_depth;
                value.from_update = true;
                break :blk value;
            } else null,
            .origin = origin,
        });
    }
};
