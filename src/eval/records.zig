//! Record evaluation: literals with field defaults, record updates, patch
//! bodies and nested field paths.
const std = @import("std");
const core = @import("core");
const ast = @import("ast");
const declarations = @import("core").declarations;
const environment = @import("environment.zig");
const Environment = environment.Environment;
const toplevel = @import("toplevel.zig");
const eval_expressions = @import("expressions.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const evalExpr = eval_expressions.evalExpr;

pub fn evalRecord(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    record: ast.RecordExpr,
) !core.Value {
    const state = evaluation.state;
    const instance = state.type_instances.construction(record);
    const resolved = (if (instance) |concrete| declarations.RecordDescriptor{
        .decl = &concrete.declaration,
        .name = concrete.declaration.name,
        .module_id = concrete.ty.nominal_module_id.?,
    } else findRecordDecl(state, record.module_id, record.type_name)) orelse return error.UnresolvedReference;
    const caller_module_id = evaluation.module_id;
    defer evaluation.module_id = caller_module_id;

    if (resolved.decl.type_params.items.len != 0) return error.InvalidType;
    var value = core.RecordValue.init(if (instance) |concrete|
        try concrete.ty.clone(state.allocator)
    else
        ast.Type.recordType(resolved.decl.name).inModule(resolved.module_id));
    errdefer value.deinit(state.allocator);

    var default_env = Environment.init(state.allocator);
    defer default_env.deinit();
    evaluation.module_id = resolved.module_id;
    for (resolved.decl.fields.items) |field| {
        if (record.hasField(field.name)) continue;
        // Checking requires a value for every field without a default.
        const default_expr = field.default_value orelse return error.InvalidValueTag;
        const field_value = try evalExpr(evaluation, page_id, scope, &default_env, current_origin, default_expr.*);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, false);
    }

    evaluation.module_id = caller_module_id;
    for (record.fields.items) |field| {
        const field_value = try evalExpr(evaluation, page_id, scope, env, current_origin, field.value);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, true);
    }
    return .{ .record = value };
}

fn evalRecordDefaults(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    current_origin: core.SourceOrigin,
    record_id: core.NominalId,
) !core.RecordValue {
    const state = evaluation.state;
    const resolved = findRecordDecl(state, record_id.module_id, record_id.name) orelse return error.UnresolvedReference;
    const caller_module_id = evaluation.module_id;
    defer evaluation.module_id = caller_module_id;

    var value = core.RecordValue.init(ast.Type.recordType(resolved.decl.name).inModule(resolved.module_id));
    errdefer value.deinit(state.allocator);

    var default_env = Environment.init(state.allocator);
    defer default_env.deinit();
    evaluation.module_id = resolved.module_id;
    for (resolved.decl.fields.items) |field| {
        const default_expr = field.default_value orelse continue;
        const field_value = try evalExpr(evaluation, page_id, scope, &default_env, current_origin, default_expr.*);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, false);
    }
    return value;
}

pub fn evalRecordUpdate(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    update: ast.RecordUpdateExpr,
) !core.Value {
    const state = evaluation.state;
    var target = try evalExpr(evaluation, page_id, scope, env, current_origin, update.target.*);
    if (target == .group) {
        // Checking admits only `gap` on a Group.
        errdefer target.deinit(state.allocator);
        for (update.fields.items) |field| {
            var field_value = try evalExpr(evaluation, page_id, scope, env, current_origin, field.value);
            var field_value_moved = false;
            errdefer if (!field_value_moved) field_value.deinit(state.allocator);
            try updateRecordFieldPath(state.allocator, &target, field.path.items, field_value);
            field_value_moved = true;
        }
        return target;
    }
    defer target.deinit(state.allocator);
    if (update.operand) |operand| {
        var patch = try evalExpr(evaluation, page_id, scope, env, current_origin, operand.*);
        defer patch.deinit(state.allocator);
        return core.patch.apply(state.allocator, target, patch);
    }
    return evalPatchBody(evaluation, page_id, scope, env, current_origin, update.analysis_id, update.fields.items, target);
}

/// Evaluates a checked `with` body: the patch it denotes, or that patch
/// applied to `base`. Entry values are evaluated in source order.
pub fn evalPatchBody(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    analysis_id: ?u64,
    fields: []const ast.RecordUpdateFieldExpr,
    base: ?core.Value,
) !core.Value {
    const state = evaluation.state;
    // Holes in a path leave the body without a layout; they never evaluate.
    const layout = state.patch_layouts.get(analysis_id orelse return error.HoleExpression) orelse return error.HoleExpression;
    const values = try state.allocator.alloc(core.Value, fields.len);
    var count: usize = 0;
    defer {
        for (values[0..count]) |*value| value.deinit(state.allocator);
        state.allocator.free(values);
    }
    const ops = try state.allocator.alloc(core.patch.Op, fields.len);
    defer state.allocator.free(ops);
    for (fields, ops) |field, *op| {
        values[count] = try evalExpr(evaluation, page_id, scope, env, current_origin, field.value);
        count += 1;
        op.* = switch (field.op) {
            .set => .set,
            .apply => .apply,
        };
    }
    if (base) |value| return core.patch.applyLiteral(state.allocator, value, layout, ops, values);
    return core.patch.literalValue(state.allocator, layout, ops, values);
}

pub fn updateRecordFieldPath(
    allocator: std.mem.Allocator,
    target: *core.Value,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    if (path.len == 0) return error.UnknownField;
    if (target.* == .group) {
        if (!std.mem.eql(u8, path[0].name, "gap")) return error.UnknownField;
        if (path.len != 1 or value != .number) return error.InvalidValueTag;
        target.group.gap = value.number;
        return;
    }
    if (target.* != .record) return error.InvalidValueTag;
    if (path.len == 1) {
        try putRecordFieldValue(allocator, &target.record, path[0].name, value, true);
        return;
    }
    for (target.record.fields.items) |*field| {
        if (!std.mem.eql(u8, field.name, path[0].name)) continue;
        try updateRecordFieldPath(allocator, &field.value, path[1..], value);
        return;
    }
    return error.UnknownField;
}

fn findRecordDecl(state: *const core.DocumentState, module_id: ?core.SourceModuleId, type_name: []const u8) ?declarations.RecordDescriptor {
    return state.declaration_index.record(.{ .module_id = module_id orelse return null, .name = type_name });
}

fn putRecordFieldValue(allocator: std.mem.Allocator, record: *core.RecordValue, name: []const u8, value: core.Value, explicit: bool) !void {
    var owned = value;
    errdefer owned.deinit(allocator);
    for (record.fields.items) |*field| {
        if (!std.mem.eql(u8, field.name, name)) continue;
        field.value.deinit(allocator);
        field.value = owned;
        field.explicit = explicit;
        return;
    }
    try record.fields.append(allocator, .{
        .name = name,
        .value = owned,
        .explicit = explicit,
    });
}

pub fn materializePropertyRecord(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    node: *const core.Node,
    key: []const u8,
    ty: ast.Type,
) !core.RecordValue {
    const state = evaluation.state;
    if (try core.fields.get(state.allocator, state, node, key)) |slot_value| {
        var slot = slot_value;
        defer slot.deinit(state.allocator);
        if (slot.value != .record) return error.InvalidValueTag;
        return try slot.value.record.clone(state.allocator);
    }
    const record_id = ty.nominalId() orelse return error.UnresolvedReference;
    return evalRecordDefaults(evaluation, page_id, scope, origin, record_id);
}
