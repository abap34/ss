//! Function invocation: call frames, argument binding and calls of function
//! references, closures and user functions.
const std = @import("std");
const core = @import("core");
const arguments_api = @import("../language/arguments.zig");
const eval_functions = @import("functions.zig");
const ast = @import("ast");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const Binding = environment.Binding;
const FunctionDecl = ast.FunctionDecl;
const call_frames = @import("frames.zig");
const toplevel = @import("toplevel.zig");
const eval_expressions = @import("expressions.zig");
const eval_primitive_calls = @import("primitive_calls.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const checkCancellation = toplevel.checkCancellation;
const executeStatement = toplevel.executeStatement;
const evalExpr = eval_expressions.evalExpr;
const evalArgument = eval_expressions.evalArgument;
const assertConforms = eval_primitive_calls.assertConforms;

fn enterCall(
    evaluation: *EvalContext,
    module_id: core.SourceModuleId,
    origin: core.SourceOrigin,
    captured: ?*const Environment,
) !*call_frames.Frame {
    try checkCancellation(evaluation);
    const frame = evaluation.frames.push(module_id, evaluation.module_id, origin, captured) catch |err| {
        if (err == error.EvaluationResourceLimit) {
            try evaluation.state.addValidationDiagnostic(.@"error", null, null, origin, .{
                .report = .{
                    .code = .EvaluationResourceLimit,
                    .message = try std.fmt.allocPrint(evaluation.state.allocator, "evaluation exceeded its limit of {d} active call frames", .{evaluation.frames.maximum}),
                },
            });
        }
        return err;
    };
    evaluation.module_id = frame.module_id;
    return frame;
}

fn leaveCall(evaluation: *EvalContext, frame: *call_frames.Frame) void {
    evaluation.module_id = frame.caller_module_id;
    evaluation.frames.pop(frame);
}

fn bindFunctionArgument(
    state: *core.DocumentState,
    page_id: core.NodeId,
    local_env: *Environment,
    param: ast.ParamDecl,
    current_origin: core.SourceOrigin,
    binding: Binding,
) !void {
    _ = page_id;
    _ = current_origin;
    assertConforms(state, binding.value, param.ty) catch |err| {
        var owned = binding;
        owned.deinit(state.allocator);
        return err;
    };
    try local_env.put(param.name, binding);
}

fn bindUserFunctionValueArgs(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    local_env: *Environment,
    module_id: core.SourceModuleId,
    func: FunctionDecl,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
    sources: ?[]const ast.ParamSource,
) !void {
    const state = evaluation.state;
    std.debug.assert(sources != null or (args.len >= eval_functions.arity(func).min and args.len <= func.params.items.len));
    // The caller evaluated the arguments in source order. Parameters bind
    // in declaration order afterwards: each takes its argument, or else its
    // default, which runs in the callee's module with the earlier
    // parameters in scope.
    for (func.params.items, 0..) |param, index| {
        const binding: Binding = if (arguments_api.argumentFor(sources, index, args.len)) |position|
            .{ .value = args[position], .owned = false }
        else blk: {
            const previous_module_id = evaluation.module_id;
            evaluation.module_id = module_id;
            defer evaluation.module_id = previous_module_id;
            break :blk try evalArgument(evaluation, page_id, scope, local_env, current_origin, (param.default_value orelse return error.InvalidArity).*);
        };
        try bindFunctionArgument(state, page_id, local_env, param, current_origin, binding);
    }
}

pub fn invokeFunctionRef(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    function: core.FunctionRef,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) anyerror!core.Value {
    if (function.closure_id) |closure_id| {
        return try invokeClosureValues(evaluation, page_id, scope, function.module_id, closure_id, current_origin, args);
    }
    const key = function.key orelse return error.UnresolvedReference;
    const decl = evaluation.functions.get(key) orelse return error.UnresolvedReference;
    return try invokeUserFunctionValues(evaluation, page_id, scope, key.module_id, decl, current_origin, args, null);
}

fn invokeClosureValues(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    module_id: core.SourceModuleId,
    closure_id: usize,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) anyerror!core.Value {
    const state = evaluation.state;
    const closures = &evaluation.closures;
    const closure = closures.get(closure_id) orelse return error.UnresolvedReference;
    std.debug.assert(args.len == closure.lambda.params.items.len);

    const frame = try enterCall(evaluation, module_id, current_origin, &closure.env);
    defer leaveCall(evaluation, frame);
    const local_env = &frame.environment;
    for (closure.lambda.params.items, 0..) |param, index| {
        const value = args[index];
        try assertConforms(state, value, param.ty);
        try local_env.putBorrowed(param.name, value);
    }
    const start_node_count = state.nodeCount();
    var value = try evalExpr(evaluation, page_id, scope, local_env, current_origin, closure.lambda.body.*);
    errdefer value.deinit(state.allocator);
    try state.markCreatedObjectOrigins(start_node_count, current_origin);
    return value;
}

pub fn invokeUserFunctionValues(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    module_id: core.SourceModuleId,
    func: FunctionDecl,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
    sources: ?[]const ast.ParamSource,
) anyerror!core.Value {
    const state = evaluation.state;
    const frame = try enterCall(evaluation, module_id, current_origin, null);
    defer leaveCall(evaluation, frame);
    const local_env = &frame.environment;
    const start_node_count = state.nodeCount();
    try bindUserFunctionValueArgs(evaluation, page_id, scope, local_env, module_id, func, current_origin, args, sources);
    for (func.statements.items) |inner| {
        const flow = try executeStatement(evaluation, page_id, scope, local_env, inner);
        switch (flow) {
            .none => {},
            .returned => |result| {
                var value = result;
                errdefer value.deinit(state.allocator);
                try assertConforms(state, value, func.result_type);
                try state.markCreatedObjectOrigins(start_node_count, current_origin);
                return value;
            },
        }
    }

    if (func.result_type.kind == .void) {
        try state.markCreatedObjectOrigins(start_node_count, current_origin);
        return .{ .void = {} };
    }
    return error.FunctionDidNotReturnValue;
}
