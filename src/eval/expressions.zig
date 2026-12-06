//! Expression evaluation: names, constants, members, calls, lambdas,
//! applications and call arguments.
const std = @import("std");
const core = @import("core");
const eval_value = @import("value.zig");
const ast = @import("ast");
const names = @import("../language/names.zig");
const semantic_env = @import("../language/env.zig");
const registry = @import("../language/registry.zig");
const value_contracts = @import("value_contracts.zig");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const Binding = environment.Binding;
const Expr = ast.Expr;
const CallExpr = ast.CallExpr;
const toplevel = @import("toplevel.zig");
const eval_records = @import("records.zig");
const eval_primitive_calls = @import("primitive_calls.zig");
const eval_invocation = @import("invocation.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const checkCancellation = toplevel.checkCancellation;
const evalRecord = eval_records.evalRecord;
const evalRecordUpdate = eval_records.evalRecordUpdate;
const evalPatchBody = eval_records.evalPatchBody;
const evalPrimitiveCall = eval_primitive_calls.evalPrimitiveCall;
const evalOperatorCall = eval_primitive_calls.evalOperatorCall;
const assertConforms = eval_primitive_calls.assertConforms;
const invokeFunctionRef = eval_invocation.invokeFunctionRef;
const invokeUserFunctionValues = eval_invocation.invokeUserFunctionValues;

pub fn evalExpr(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) anyerror!core.Value {
    const state = evaluation.state;
    try checkCancellation(evaluation);
    return switch (expr) {
        .hole => error.HoleExpression,
        .ident => |ident| switch (try resolvedReference(evaluation, ident.ref_id)) {
            .local => try (env.get(ident.name) orelse return error.UnresolvedReference).clone(state.allocator),
            .constant => |key| try evalConstValue(evaluation, current_origin, try resolvedConstant(evaluation, key)),
            .function => |key| .{ .function = .{ .name = key.name, .module_id = key.module_id, .key = key } },
            .primitive, .operator => error.UnresolvedReference,
        },
        .string => |literal| blk: {
            try registerStringLiteralProvenance(evaluation, literal);
            break :blk .{ .string = literal.text };
        },
        .color => |text| .{ .string = text },
        .number => |value| .{ .number = value },
        .boolean => |value| .{ .boolean = value },
        .none => .{ .none = {} },
        .enum_case => |case| .{ .enum_case = .{
            .enum_name = case.enum_name,
            .module_id = case.module_id,
            .case_name = case.case_name,
        } },
        .call => |call| try evalCall(evaluation, page_id, scope, env, current_origin, call),
        .apply => |apply| try evalApply(evaluation, page_id, scope, env, current_origin, apply),
        .lambda => |lambda| try evalLambda(evaluation, env, lambda),
        .record => |record| try evalRecord(evaluation, page_id, scope, env, current_origin, record),
        .record_update => |update| try evalRecordUpdate(evaluation, page_id, scope, env, current_origin, update),
        .patch => |literal| try evalPatchBody(evaluation, page_id, scope, env, current_origin, literal.analysis_id, literal.fields.items, null),
        .member => |member| try evalMember(evaluation, page_id, scope, env, current_origin, member),
        .binding_ref => |ref| .{ .binding_ref = ref.binding_id orelse return error.InvalidReferenceTarget },
        .dereference => |operand| blk: {
            var handle = try evalExpr(evaluation, page_id, scope, env, current_origin, operand.target.*);
            defer handle.deinit(evaluation.allocator);
            if (handle != .binding_ref) return error.ExpectedPlacementReference;
            if (handle.binding_ref >= evaluation.placements_by_binding.len) return error.InvalidReferenceTarget;
            break :blk .{ .object = evaluation.placements_by_binding[handle.binding_ref] orelse return error.UnscheduledPlacementReference };
        },
        .optional_check => |check| blk: {
            var value = try evalExpr(evaluation, page_id, scope, env, current_origin, check.target.*);
            defer value.deinit(state.allocator);
            break :blk .{ .boolean = value_contracts.runtimeKind(value) != .none };
        },
        .coalesce => |coalesce| blk: {
            var value = try evalExpr(evaluation, page_id, scope, env, current_origin, coalesce.target.*);
            if (value_contracts.runtimeKind(value) != .none) break :blk value;
            value.deinit(state.allocator);
            break :blk try evalExpr(evaluation, page_id, scope, env, current_origin, coalesce.fallback.*);
        },
    };
}

fn registerStringLiteralProvenance(evaluation: *EvalContext, literal: ast.StringLiteral) !void {
    const state = evaluation.state;
    const source_span = literal.source_span orelse return;
    const origin = state.sourceOrigin(evaluation.module_id, source_span);
    const provenance = [_]core.ContentProvenance{.{
        .content_start = 0,
        .content_end = literal.text.len,
        .origin = origin,
    }};
    try state.setStringProvenance(literal.text, &provenance);
}

fn evalConstValue(
    evaluation: *EvalContext,
    current_origin: core.SourceOrigin,
    resolved: semantic_env.ResolvedConst,
) anyerror!core.Value {
    const value = try borrowConstValue(evaluation, current_origin, resolved);
    return value.clone(evaluation.state.allocator);
}

// Constants own their cached values until DocumentState is released. Return a
// shallow value, not a pointer into the map: evaluating later arguments may
// grow that map, while the cached aggregate's backing storage stays valid.
fn borrowConstValue(
    evaluation: *EvalContext,
    current_origin: core.SourceOrigin,
    resolved: semantic_env.ResolvedConst,
) anyerror!core.Value {
    const state = evaluation.state;
    if (state.constants.values.get(resolved.key)) |value| return value;
    if (state.constants.eval_states.get(resolved.key)) |eval_state| {
        if (eval_state == 1) return error.RecursiveConst;
    }
    try state.constants.eval_states.put(resolved.key, 1);
    var state_committed = false;
    errdefer {
        if (!state_committed) _ = state.constants.eval_states.remove(resolved.key);
    }

    var local_env = Environment.init(state.allocator);
    defer local_env.deinit();

    const previous_module_id = evaluation.module_id;
    evaluation.module_id = resolved.module_id;
    defer evaluation.module_id = previous_module_id;

    const start_node_count = state.nodeCount();
    // A document constant has one store entry. The page that forces it cannot
    // provide an implicit page for its initializer; a closure gets one at call time.
    const document = state.graph.document_id;
    var value = try evalExpr(evaluation, document, .document, &local_env, current_origin, resolved.decl.value);
    var value_moved = false;
    errdefer if (!value_moved) value.deinit(state.allocator);
    try assertConforms(state, value, resolved.decl.value_type);
    try state.markCreatedObjectOrigins(start_node_count, current_origin);
    try state.constants.values.put(resolved.key, value);
    value_moved = true;
    try state.constants.eval_states.put(resolved.key, 2);
    state_committed = true;
    return state.constants.values.get(resolved.key).?;
}

fn evalMember(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    member: ast.MemberExpr,
) !core.Value {
    const state = evaluation.state;
    if (try borrowValue(evaluation, page_id, scope, env, current_origin, member.target.*)) |target| {
        if (member.optional and target == .none) return .{ .none = {} };
        return evalMemberValue(state, target, member.name);
    }
    var target = try evalExpr(evaluation, page_id, scope, env, current_origin, member.target.*);
    defer target.deinit(state.allocator);
    if (member.optional and target == .none) return .{ .none = {} };
    return evalMemberValue(state, target, member.name);
}

fn borrowValue(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *const Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) anyerror!?core.Value {
    return switch (expr) {
        .ident => |ident| switch (try resolvedReference(evaluation, ident.ref_id)) {
            .local => env.get(ident.name) orelse return error.UnresolvedReference,
            .constant => |key| try borrowConstValue(evaluation, current_origin, try resolvedConstant(evaluation, key)),
            else => null,
        },
        .member => |member| blk: {
            const target = (try borrowValue(evaluation, page_id, scope, env, current_origin, member.target.*)) orelse break :blk null;
            if (member.optional and target == .none) break :blk .{ .none = {} };
            if (target != .record) break :blk null;
            break :blk target.record.field(member.name) orelse .{ .none = {} };
        },
        else => null,
    };
}

pub fn evalMemberValue(
    state: *core.DocumentState,
    target: core.Value,
    name: []const u8,
) !core.Value {
    if (target == .group) {
        if (std.mem.eql(u8, name, "gap")) return .{ .number = target.group.gap };
        return error.UnknownField;
    }
    if (target == .record) {
        const value = target.record.field(name) orelse return .{ .none = {} };
        return try value.clone(state.allocator);
    }
    if (target == .object) return eval_value.placementMember(state, target.object, name);
    if (target == .page) {
        if (names.parseAnchorName(name)) |anchor| {
            return .{ .anchor = .{ .page = .{ .page_id = target.page, .anchor = anchor } } };
        }
        if (@import("../language/placement.zig").dimensionAxis(name)) |axis| {
            return .{ .dimension = .{ .node_id = target.page, .page = true, .axis = axis } };
        }
    }
    const node_id = switch (target) {
        .document => |id| id,
        .page => |id| id,
        else => return error.InvalidValueTag,
    };
    const node = state.getNode(node_id) orelse return error.UnknownNode;
    var value = (try core.fields.get(state.allocator, state, node, name)) orelse return .{ .none = {} };
    defer value.deinit(state.allocator);
    return try value.value.clone(state.allocator);
}

fn evalCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
) anyerror!core.Value {
    const state = evaluation.state;
    return switch (try resolvedReference(evaluation, call.callee.call_id)) {
        .local => blk: {
            const value = env.get(call.callee.name) orelse return error.UnresolvedReference;
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeFunctionRef(evaluation, page_id, scope, value.function, current_origin, args.items(.value));
        },
        .constant => |key| blk: {
            const function = (try borrowConstValue(evaluation, current_origin, try resolvedConstant(evaluation, key))).function;
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeFunctionRef(evaluation, page_id, scope, function, current_origin, args.items(.value));
        },
        .function => |key| blk: {
            const decl = evaluation.functions.get(key) orelse return error.UnresolvedReference;
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeUserFunctionValues(evaluation, page_id, scope, key.module_id, decl, current_origin, args.items(.value), state.argumentMap(call));
        },
        .primitive => |op| try evalPrimitiveCall(evaluation, page_id, scope, env, current_origin, call, registry.descriptorFor(@enumFromInt(op))),
        .operator => try evalOperatorCall(evaluation, page_id, scope, env, current_origin, call),
    };
}

/// What the checker resolved a name occurrence to. Every evaluated
/// occurrence has been checked, so a missing record is an internal error.
fn resolvedReference(evaluation: *const EvalContext, id: ?u64) !core.ResolvedReference {
    return evaluation.state.resolved_references.get(id orelse return error.UnresolvedReference) orelse error.UnresolvedReference;
}

fn resolvedConstant(evaluation: *const EvalContext, key: core.FunctionKey) !semantic_env.ResolvedConst {
    const decl = evaluation.state.constants.declarations.get(key) orelse return error.UnresolvedReference;
    return .{ .key = key, .module_id = key.module_id, .decl = decl };
}

fn evalLambda(
    evaluation: *EvalContext,
    env: *Environment,
    lambda: ast.LambdaExpr,
) !core.Value {
    const closures = &evaluation.closures;
    const free_names = evaluation.captures.names(lambda) orelse return error.MissingLambdaCaptures;
    const id = try closures.add(lambda, env, free_names);
    return .{ .function = .{
        .name = "#lambda",
        .module_id = evaluation.module_id,
        .closure_id = id,
    } };
}

fn evalApply(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    apply: ast.ApplyExpr,
) anyerror!core.Value {
    const state = evaluation.state;
    var callee = try evalExpr(evaluation, page_id, scope, env, current_origin, apply.callee.*);
    defer callee.deinit(state.allocator);
    const function = switch (callee) {
        .function => |function| function,
        else => return error.InvalidValueTag,
    };
    var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, apply.args.items);
    defer deinitCallArgs(state.allocator, &args);
    return try invokeFunctionRef(evaluation, page_id, scope, function, current_origin, args.items(.value));
}

const CallArguments = std.MultiArrayList(Binding);

fn deinitCallArgs(allocator: std.mem.Allocator, args: *CallArguments) void {
    for (args.items(.value), args.items(.owned)) |*value, owned| {
        if (owned) value.deinit(allocator);
    }
    args.deinit(allocator);
}

pub fn evalArgument(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) !Binding {
    try checkCancellation(evaluation);
    if (try borrowValue(evaluation, page_id, scope, env, current_origin, expr)) |value| return .{ .value = value, .owned = false };
    return .{ .value = try evalExpr(evaluation, page_id, scope, env, current_origin, expr), .owned = true };
}

fn evalCallArgs(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    args: []const Expr,
) !CallArguments {
    const state = evaluation.state;
    var values = CallArguments{};
    errdefer deinitCallArgs(state.allocator, &values);
    try values.ensureTotalCapacity(state.allocator, args.len);
    for (args) |arg| {
        values.appendAssumeCapacity(try evalArgument(evaluation, page_id, scope, env, current_origin, arg));
    }
    return values;
}
