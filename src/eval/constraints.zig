//! Constraint statements: relation values, their pages, registration and
//! updates.
const std = @import("std");
const core = @import("core");
const ast = @import("ast");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const toplevel = @import("toplevel.zig");
const eval_expressions = @import("expressions.zig");
const eval_primitive_calls = @import("primitive_calls.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const evalExpr = eval_expressions.evalExpr;
const reportNonFiniteNumber = eval_primitive_calls.reportNonFiniteNumber;

pub fn singleConstraintSet(state: *core.DocumentState, constraint: core.Constraint) !core.ConstraintSet {
    var bundle = core.ConstraintSet.init();
    errdefer bundle.deinit(state.allocator);
    try bundle.items.append(state.allocator, constraint);
    return bundle;
}

/// The dynamic semantics of `target == source` on layout geometry, after
/// static typing has accepted the operands (see `analysis/infer.zig`).
/// A position relation keeps both anchors; a dimension relation constrains the
/// target's end anchor against its start anchor, optionally scaled by another
/// node's extent.
pub fn relationConstraint(state: *core.DocumentState, target: core.Value, source: core.Value, origin: core.SourceOrigin) !core.Constraint {
    switch (target) {
        .anchor => |anchor| {
            const source_anchor = switch (source) {
                .anchor => |value| value,
                else => return error.InvalidConstraint,
            };
            const node = switch (anchor) {
                .page => return error.PageCannotBeConstraintTarget,
                .node => |node| node,
            };
            const endpoint = switch (source_anchor) {
                .page => |page| page.anchor,
                .node => |source_node| source_node.anchor,
            };
            if (core.anchorAxis(node.anchor) != core.anchorAxis(endpoint)) return error.ConstraintAxisMismatch;
            const constraint_source = source_anchor.toConstraintSource();
            return .{
                .target_node = node.node_id,
                .target_anchor = node.anchor,
                .source = constraint_source,
                .offset = try finiteOffset(state, source_anchor.offset() - anchor.offset(), origin),
                .origin = origin,
                .role = core.constraintRoleForRelation(node.node_id, node.anchor, constraint_source),
                .page_id = if (source_anchor == .page) source_anchor.page.page_id else null,
            };
        },
        .dimension => |dimension| {
            if (dimension.page) return error.PageCannotBeConstraintTarget;
            if (dimension.scale == 0) return error.DegenerateDimensionConstraint;
            const target_anchor: core.Anchor = if (dimension.axis == .horizontal) .right else .top;
            const start_anchor: core.Anchor = if (dimension.axis == .horizontal) .left else .bottom;
            var constraint = core.Constraint{
                .target_node = dimension.node_id,
                .target_anchor = target_anchor,
                .source = .{ .node = .{ .node_id = dimension.node_id, .anchor = start_anchor } },
                .offset = 0,
                .origin = origin,
                .role = .size,
            };
            // scale * extent + offset == rhs, solved for the target extent.
            switch (source) {
                .number => |number| constraint.offset = try finiteOffset(state, (number - dimension.offset) / dimension.scale, origin),
                .dimension => |extent| {
                    if (extent.axis != dimension.axis) return error.ConstraintAxisMismatch;
                    if (!extent.page and extent.node_id == dimension.node_id) return error.SelfDimensionConstraint;
                    constraint.offset = try finiteOffset(state, (extent.offset - dimension.offset) / dimension.scale, origin);
                    constraint.source_extent_factor = try finiteOffset(state, extent.scale / dimension.scale, origin);
                    constraint.extent_node = extent.node_id;
                    if (extent.page) constraint.page_id = extent.node_id;
                },
                else => return error.InvalidConstraint,
            }
            return constraint;
        },
        else => return error.InvalidConstraint,
    }
}

fn finiteOffset(state: *core.DocumentState, value: f32, origin: core.SourceOrigin) !f32 {
    if (std.math.isFinite(value)) return value;
    try reportNonFiniteNumber(state, origin);
    return error.DiagnosticsFailed;
}

/// A constraint is registered on the page of its target placement. Its
/// source, a page anchor or extent, and any scaling placement must belong to
/// that page as well.
fn constraintPage(state: *core.DocumentState, rule: core.Constraint, origin: core.SourceOrigin) !core.NodeId {
    const page_id = placementPage(state, rule.target_node) orelse return error.ExpectedObject;
    var other: ?core.NodeId = rule.page_id;
    if (other == null or other.? == page_id) other = switch (rule.source) {
        .page => null,
        .node => |source| placementPage(state, source.node_id),
    };
    if (other == null or other.? == page_id) if (rule.extent_node) |extent| {
        const node = state.getNode(extent) orelse return error.UnknownNode;
        other = if (node.kind == .page) extent else placementPage(state, extent);
    };
    if (other) |found| if (found != page_id) {
        const message = try std.fmt.allocPrint(state.allocator, "constraint endpoints belong to page {d} and page {d}; relate placements on one page", .{ state.pageIndexOf(page_id), state.pageIndexOf(found) });
        try state.addValidationDiagnostic(.@"error", page_id, rule.target_node, origin, .{
            .report = .{ .code = .ConstraintAcrossPages, .message = message },
        });
        return error.DiagnosticsFailed;
    };
    return page_id;
}

fn placementPage(state: *core.DocumentState, node_id: core.NodeId) ?core.NodeId {
    const node = state.getNode(node_id) orelse return null;
    const placement = node.placement orelse return null;
    return placement.page_id;
}

pub fn registerConstraints(evaluation: *EvalContext, rules: []const core.Constraint, origin: core.SourceOrigin) !void {
    const state = evaluation.state;
    const pages = try state.allocator.alloc(core.NodeId, rules.len);
    defer state.allocator.free(pages);
    for (rules, pages) |rule, *page| page.* = try constraintPage(state, rule, origin);
    try state.constraints.active.ensureUnusedCapacity(state.allocator, rules.len);
    for (rules, pages) |rule, page_id| {
        var registered = rule;
        registered.page_id = page_id;
        registered.scope_depth = evaluation.frames.depth;
        registered.origin = origin;
        state.constraints.active.appendAssumeCapacity(registered);
    }
}

/// `~!~ member [== source]` releases the member's update slot in this scope
/// and optionally registers the replacement relation.
pub fn updateConstraint(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    origin: core.SourceOrigin,
    decl: ast.ConstraintDecl,
) !void {
    const state = evaluation.state;
    var target = try evalExpr(evaluation, page_id, scope, env, origin, decl.expr);
    defer target.deinit(state.allocator);
    const slot: struct { node_id: core.NodeId, anchor: core.Anchor, role: core.ConstraintRole } = switch (target) {
        .anchor => |anchor| switch (anchor) {
            .page => return error.PageCannotBeConstraintTarget,
            .node => |node| .{ .node_id = node.node_id, .anchor = node.anchor, .role = .position },
        },
        .dimension => |dimension| blk: {
            if (dimension.page) return error.PageCannotBeConstraintTarget;
            break :blk .{ .node_id = dimension.node_id, .anchor = if (dimension.axis == .horizontal) .right else .top, .role = .size };
        },
        else => return error.InvalidConstraint,
    };
    var replacement: ?core.Constraint = null;
    if (decl.replacement) |expr| {
        var source = try evalExpr(evaluation, page_id, scope, env, origin, expr);
        defer source.deinit(state.allocator);
        var rule = try relationConstraint(state, target, source, origin);
        rule.page_id = try constraintPage(state, rule, origin);
        replacement = rule;
    }
    const role = if (replacement) |rule| rule.role else slot.role;
    try state.constraints.addUpdateReplacing(state.allocator, slot.node_id, slot.anchor, role, evaluation.frames.depth, replacement, origin);
}
