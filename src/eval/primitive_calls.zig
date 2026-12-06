//! Primitive and operator calls: the context primitives evaluate against,
//! argument coercion, user reports and asset path validation.
const std = @import("std");
const core = @import("core");
const builtin = @import("builtin.zig");
const arguments_api = @import("../language/arguments.zig");
const eval_value = @import("value.zig");
const utils = @import("utils");
const fs_utils = utils.fs;
const ast = @import("ast");
const semantic_env = @import("../language/env.zig");
const registry = @import("../language/registry.zig");
const value_contracts = @import("value_contracts.zig");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const Expr = ast.Expr;
const CallExpr = ast.CallExpr;
const SemanticEnv = semantic_env.SemanticEnv;
const toplevel = @import("toplevel.zig");
const eval_expressions = @import("expressions.zig");
const eval_constraints = @import("constraints.zig");
const eval_invocation = @import("invocation.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const evalExpr = eval_expressions.evalExpr;
const singleConstraintSet = eval_constraints.singleConstraintSet;
const relationConstraint = eval_constraints.relationConstraint;
const invokeFunctionRef = eval_invocation.invokeFunctionRef;

const MAX_READ_TEXT_BYTES = 1024 * 1024;

const BuiltinContext = struct {
    evaluation: *EvalContext,
    state: *core.DocumentState,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    /// Argument values by parameter, evaluated in source order before the
    /// primitive runs, for a call with named arguments.
    prepared: ?[]core.Value = null,

    /// The value of parameter `index`, owned by the caller. A call with
    /// named arguments has evaluated it already; otherwise it is evaluated
    /// now, in the parameter order the primitive reads its arguments in.
    pub fn argument(self: *BuiltinContext, call: CallExpr, index: usize) anyerror!core.Value {
        if (self.prepared) |values| {
            const value = values[index];
            values[index] = .{ .void = {} };
            return value;
        }
        return self.evalExprValue(call.args.items[index]);
    }

    pub fn currentPageValue(self: *const BuiltinContext) !core.Value {
        std.debug.assert(self.scope == .page);
        return .{ .page = self.page_id };
    }

    pub fn currentDocumentValue(self: *const BuiltinContext) core.Value {
        return .{ .document = self.state.graph.document_id };
    }

    /// The page of a page unit or the document of a document unit.
    pub fn currentScopeValue(self: *const BuiltinContext) core.Value {
        return if (self.scope == .page) .{ .page = self.page_id } else self.currentDocumentValue();
    }

    pub fn runSelectCall(self: *BuiltinContext, call: CallExpr) anyerror!core.Value {
        var base = try self.argument(call, 0);
        defer base.deinit(self.state.allocator);
        return .{ .selection = try self.state.selectTypedPlacements(self.state.allocator, base, call.type_args.items[0]) };
    }

    pub fn runDrawingCall(self: *BuiltinContext, call: CallExpr) anyerror!core.Value {
        var predicate = try self.evalExprValue(call.args.items[1]);
        defer predicate.deinit(self.state.allocator);
        if (predicate != .function) return error.InvalidValueTag;
        const index = self.evaluation.pending_drawings.items.len;
        try self.evaluation.pending_drawings.append(self.state.allocator, .{
            .producer = self.evaluation.execution_unit orelse return error.InvalidDrawingScope,
            .key = call.callee.call_id orelse return error.InvalidDrawingScope,
            .module_id = self.evaluation.module_id,
            .page_id = self.page_id,
            .scope = self.scope,
            .predicate = predicate.function,
            .origin = if (call.callee.span) |span| self.state.sourceOrigin(self.evaluation.module_id, span) else self.current_origin,
            .parent = self.evaluation.active_drawing,
        });
        const previous = self.evaluation.active_drawing;
        self.evaluation.active_drawing = index;
        defer self.evaluation.active_drawing = previous;
        return self.evalExprValue(call.args.items[0]);
    }

    pub fn evalExprValue(self: *BuiltinContext, expr: Expr) anyerror!core.Value {
        return try evalExpr(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, expr);
    }

    pub fn evalStringArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror![]const u8 {
        return try resolveValueString(try self.argument(call, index));
    }

    pub fn evalNumberArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror!f32 {
        return try resolveValueNumber(try self.argument(call, index));
    }

    pub fn evalObjectArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror!core.NodeId {
        return try resolveValueObjectId(try self.argument(call, index));
    }

    pub fn ownString(self: *BuiltinContext, text: []u8) ![]const u8 {
        return try self.state.ownString(text);
    }

    pub fn ownStringWithProvenance(self: *BuiltinContext, text: []u8, entries: []const core.ContentProvenance) ![]const u8 {
        return try self.state.ownStringWithProvenance(text, entries);
    }

    pub fn readText(self: *BuiltinContext, requested: []const u8) ![]const u8 {
        if (self.state.file_inputs) |inputs| try inputs.record(self.state.asset_base_dir, requested, .file);
        const resolved = try resolveAssetPath(self.state.allocator, self.state.asset_base_dir, requested);
        defer self.state.allocator.free(resolved);

        const bytes = utils.fs.readFileAllocWithOptions(self.evaluation.io, self.state.allocator, resolved, .{
            // Reader limits exclude the boundary; read_text allows this exact size.
            .limit = .limited(MAX_READ_TEXT_BYTES + 1),
            .cancellation = self.evaluation.cancellation,
        }) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            var reason_buf: [320]u8 = undefined;
            const reason = switch (err) {
                error.StreamTooLong => std.fmt.bufPrint(
                    &reason_buf,
                    "the file exceeds the {d}-byte read_text limit",
                    .{MAX_READ_TEXT_BYTES},
                ) catch "the file exceeds the read_text size limit",
                else => utils.err.formatErrorReason(&reason_buf, err),
            };
            try self.state.addValidationDiagnostic(.@"error", self.page_id, null, self.current_origin, .{ .report = .{
                .code = .ReadTextFailed,
                .message = try core.catalog.format(self.state.allocator, .ReadTextFailed, .{ requested, resolved, reason }),
            } });
            return try self.state.copyString("");
        };
        return try self.state.ownString(bytes);
    }

    pub fn assetPath(self: *BuiltinContext, requested: []const u8) ![]const u8 {
        const module = self.state.moduleById(self.evaluation.module_id).?;
        const base = if (module.kind == .project) self.state.asset_base_dir else if (module.path) |path| std.fs.path.dirname(path) orelse "." else self.state.asset_base_dir;
        const resolved = try resolveAssetPath(self.state.allocator, base, requested);
        return self.ownString(resolved);
    }

    pub fn makePage(self: *BuiltinContext, title: []const u8) !core.NodeId {
        return try self.state.addPage(title);
    }

    pub fn registerPlacement(self: *BuiltinContext, page_id: core.NodeId, input: core.Value, call_id: ?u64) !core.NodeId {
        const call = call_id orelse return error.UnpreparedDisplay;
        const plan_index = self.state.displays.call_targets.get(call) orelse return error.UnpreparedDisplay;
        const plan = self.state.displays.plans.items[plan_index];
        if (!ast.Type.eql(input.presentationType() orelse return error.InvalidValueTag, plan.steps.items[0].input)) return error.InvalidValueTag;
        const producer = self.evaluation.execution_unit orelse return error.UnpreparedDisplay;
        const unit = self.evaluation.display_entries.get(.{ .producer = producer, .call_id = call }) orelse return error.UnpreparedDisplay;
        const inputs = &self.evaluation.display_inputs.items[unit];
        try inputs.ensureUnusedCapacity(self.evaluation.allocator, 1);
        const id = try self.state.registerPlacement(page_id, input, self.current_origin);
        inputs.appendAssumeCapacity(id);
        if (self.evaluation.active_drawing) |index| try self.evaluation.pending_drawings.items[index].nodes.append(self.evaluation.allocator, id);
        return id;
    }

    pub fn adoptGroup(self: *BuiltinContext, ids: []const core.NodeId, composition: ast.GroupComposition, gap: f32) !core.NodeId {
        const id = try self.state.adoptGroup(self.page_id, ids, composition, gap, self.current_origin);
        if (self.evaluation.active_drawing) |index| try self.evaluation.pending_drawings.items[index].nodes.append(self.evaluation.allocator, id);
        return id;
    }

    pub fn invokeCallback(self: *BuiltinContext, function: core.FunctionRef, args: []const core.Value) !core.Value {
        return try invokeFunctionRef(self.evaluation, self.page_id, self.scope, function, self.current_origin, args);
    }

    pub fn pageIndex(self: *BuiltinContext, page_id: core.NodeId) usize {
        return self.state.pageIndexOf(page_id);
    }

    pub fn pageCount(self: *BuiltinContext) usize {
        return self.state.pageCount();
    }

    /// Reject a non-finite result of the operator `call`.
    pub fn finite(self: *BuiltinContext, call: CallExpr, value: f32) !f32 {
        if (std.math.isFinite(value)) return value;
        try reportNonFiniteNumber(self.state, self.operatorOrigin(call));
        return error.DiagnosticsFailed;
    }

    pub fn reportAtOperator(self: *BuiltinContext, call: CallExpr, code: core.catalog.Code, message: []const u8) !void {
        try self.state.addValidationDiagnostic(.@"error", null, null, self.operatorOrigin(call), .{
            .report = .{ .code = code, .message = try self.state.allocator.dupe(u8, message) },
        });
    }

    fn operatorOrigin(self: *const BuiltinContext, call: CallExpr) core.SourceOrigin {
        const span = call.callee.span orelse return self.current_origin;
        return if (self.current_origin.span != null) self.current_origin.withSpan(span) else self.current_origin;
    }

    pub fn relationConstraintSet(self: *BuiltinContext, target: core.Value, source: core.Value) !core.ConstraintSet {
        return try singleConstraintSet(self.state, try relationConstraint(self.state, target, source, self.current_origin));
    }

    pub fn emitDiagnosticReport(self: *BuiltinContext, severity: core.DiagnosticSeverity, message: []const u8) !void {
        try emitUserReport(self.state, self.page_id, self.current_origin, severity, message);
    }

    pub fn assertArgumentConforms(self: *BuiltinContext, descriptor: registry.PrimitiveDescriptor, index: usize, value: core.Value) !void {
        const sema = SemanticEnv.init(self.state, self.evaluation.declarations, self.evaluation.functions).forModule(self.evaluation.module_id);
        try assertConforms(self.state, value, sema.primitiveArgType(descriptor, index) orelse return);
    }
};

pub fn evalPrimitiveCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    descriptor: registry.PrimitiveDescriptor,
) anyerror!core.Value {
    const state = evaluation.state;
    // The static page capability check in analysis/interp rejects every
    // page requirement reachable from document scope.
    std.debug.assert(!descriptor.effects.requires_current_page or scope == .page);
    var ctx = BuiltinContext{
        .evaluation = evaluation,
        .state = state,
        .page_id = page_id,
        .scope = scope,
        .env = env,
        .current_origin = current_origin,
    };
    // Named arguments run in source order; the primitive then reads them
    // by parameter.
    defer if (ctx.prepared) |values| {
        for (values) |*value| value.deinit(state.allocator);
        state.allocator.free(values);
    };
    if (state.argumentMap(call)) |sources| {
        const values = try state.allocator.alloc(core.Value, sources.len);
        @memset(values, .{ .void = {} });
        ctx.prepared = values;
        for (call.args.items, 0..) |arg, position| {
            const parameter = arguments_api.parameterOf(sources, position) orelse continue;
            values[parameter] = try evalExpr(evaluation, page_id, scope, env, current_origin, arg);
        }
    }
    return try builtin.evalCall(&ctx, call, descriptor);
}

pub fn evalOperatorCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
) anyerror!core.Value {
    // Checking records the overload of every operator use it accepts.
    const id = call.callee.call_id orelse return error.UncheckedOperator;
    const implementation = evaluation.state.operator_overloads.get(id) orelse return error.UncheckedOperator;
    var ctx = BuiltinContext{
        .evaluation = evaluation,
        .state = evaluation.state,
        .page_id = page_id,
        .scope = scope,
        .env = env,
        .current_origin = current_origin,
    };
    return try builtin.evalOperator(&ctx, call, implementation);
}

/// Checking guarantees that values conform to their static types. Safe
/// builds verify this invariant; a violation is an internal failure, not a
/// diagnostic about the document.
pub fn assertConforms(state: *core.DocumentState, value: core.Value, ty: ast.Type) !void {
    if (std.debug.runtime_safety and !value_contracts.valueConformsToType(state, value, ty)) return error.ValueContractViolation;
}

/// Numbers are finite. An operation that would produce an infinity or NaN
/// is rejected at its source span instead of flowing into layout or output.
pub fn reportNonFiniteNumber(state: *core.DocumentState, origin: core.SourceOrigin) !void {
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .report = .{ .code = .NonFiniteNumber, .message = try state.allocator.dupe(u8, "this computation does not produce a finite number") },
    });
}

fn emitUserReport(
    state: *core.DocumentState,
    page_id: core.NodeId,
    origin: core.SourceOrigin,
    severity: core.DiagnosticSeverity,
    message: []const u8,
) !void {
    try state.addValidationDiagnostic(
        severity,
        page_id,
        null,
        origin,
        .{ .user_report = .{ .message = try state.allocator.dupe(u8, message) } },
    );
}

pub fn validateAssetPath(
    state: *core.DocumentState,
    page_id: core.NodeId,
    object_id: core.NodeId,
    requested: []const u8,
    origin: ?core.SourceOrigin,
) !void {
    if (state.file_inputs) |inputs| try inputs.record(state.asset_base_dir, requested, .file);
    const resolved = try resolveAssetPath(state.allocator, state.asset_base_dir, requested);
    var resolved_owned = true;
    defer if (resolved_owned) state.allocator.free(resolved);
    if (!try fs_utils.fileExists(state.allocator, resolved)) {
        const requested_path = try state.allocator.dupe(u8, requested);
        resolved_owned = false;
        try state.addValidationDiagnostic(.@"error", page_id, object_id, origin, .{
            .asset_not_found = .{
                .requested_path = requested_path,
                .resolved_path = resolved,
            },
        });
        return;
    }
}

const resolveAssetPath = utils.fs.resolveAssetPath;

fn resolveValueString(value: core.Value) ![]const u8 {
    return eval_value.string(value);
}

fn resolveValueNumber(value: core.Value) !f32 {
    return eval_value.number(value);
}

pub fn resolveValueBoolean(value: core.Value) !bool {
    return eval_value.boolean(value);
}

fn resolveValueObjectId(value: core.Value) !core.NodeId {
    return switch (value) {
        .object => |id| id,
        else => return error.ExpectedObject,
    };
}
