const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const declarations = @import("core").declarations;
const language_names = @import("../language/names.zig");
const semantic_env = @import("../language/env.zig");
const registry = @import("../language/registry.zig");
const kernel = @import("../language/kernel.zig");
const arguments_api = @import("../language/arguments.zig");
const contracts = @import("contracts.zig");
const semantic_types = @import("types.zig");
const check_context = @import("check_context.zig");

const Type = ast.Type;
const SemanticEnv = semantic_env.SemanticEnv;
const TypeEnv = semantic_types.TypeEnv;
const TypeInfo = semantic_types.TypeInfo;
const ensureType = semantic_types.ensureType;
const infoFromHole = semantic_types.infoFromHole;
const infoFromType = semantic_types.infoFromType;
const isPropertyTarget = semantic_types.isPropertyTarget;
const typeInfoLabelAlloc = semantic_types.typeInfoLabelAlloc;
const typeLabelAlloc = semantic_types.typeLabelAlloc;
pub const Context = check_context.Cache;

const InferenceOptions = struct {
    context: *Context,
    validate_contracts: bool = true,
    binding_query: ?*@import("binding_types.zig").Solver = null,
    declaration_scope: bool = true,
};

const addUserReport = @import("diagnostics.zig").addUserReport;
const reportAmbiguousName = @import("diagnostics.zig").reportAmbiguousName;

/// Whether a qualifier names a page of the module: `::` qualifies import
/// aliases everywhere and page names only in placement references.
fn isPageQualifier(sema: *const SemanticEnv, qualifier: []const u8) bool {
    const state = sema.state orelse return false;
    const module = state.moduleById(sema.module_id) orelse return false;
    for (module.syntax.pages.items) |page| {
        if (std.mem.eql(u8, page.source_name orelse page.name, qualifier)) return true;
    }
    return false;
}

fn spanOrigin(origin: core.SourceOrigin, span: ?ast.Span) core.SourceOrigin {
    const value = span orelse return origin;
    return if (origin.span != null) origin.withSpan(value) else origin;
}

fn preferredDiagnosticSpan(primary: ?ast.Span, fallback: ?ast.Span) ?ast.Span {
    return if (primary) |span| span else fallback;
}

fn addUserReportAtSpan(
    state: ?*core.DocumentState,
    origin: core.SourceOrigin,
    span: ?ast.Span,
    code: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    if (state == null or span == null) return addUserReport(state, origin, code, fmt, args);
    const precise_origin = if (origin.span != null) origin.withSpan(span.?) else origin;

    return addUserReport(state, precise_origin, code, fmt, args);
}

/// Records what a checked name occurrence denotes, for evaluation.
fn recordReference(state: ?*core.DocumentState, options: InferenceOptions, id: ?u64, reference: core.ResolvedReference) !void {
    if (options.binding_query != null) return;
    const owner = state orelse return;
    try owner.resolved_references.put(owner.allocator, id orelse return, reference);
}

fn firstHoleInArgs(args: []const ast.Expr) ?ast.HoleId {
    for (args) |arg| {
        if (firstHoleInExpr(arg)) |hole_id| return hole_id;
    }
    return null;
}

fn firstHoleInExpr(expr: ast.Expr) ?ast.HoleId {
    if (expr == .hole) return expr.hole;
    var children = expr.children();
    while (children.next()) |child| if (firstHoleInExpr(child.*)) |hole_id| return hole_id;
    return null;
}


pub fn exprInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    origin: core.SourceOrigin,
) anyerror!TypeInfo {
    var context = Context.init(allocator);
    defer context.deinit();
    return exprInfoWithContext(&context, allocator, state, sema, env, expr, origin);
}

pub fn exprInfoWithContext(
    context: *Context,
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    origin: core.SourceOrigin,
) anyerror!TypeInfo {
    return exprInfoWithOptions(allocator, state, sema, env, expr, origin, .{ .context = context });
}

fn exprInfoWithOptions(
    caller_allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) anyerror!TypeInfo {
    const info = try synthesize(caller_allocator, state, sema, env, expr, origin, options);
    if (state) |owner| if (options.binding_query == null and sema.record_source_facts and info.hole == null and !info.failed) {
        if (expressionSpan(expr)) |span| {
            try owner.source_map.expression_types.put(owner.allocator, .{ .module_id = sema.module_id, .start = span.start, .end = span.end }, info.ty);
        }
    };
    return info;
}

/// Checks an expression against the type its position expects.
pub fn checkExprWithContext(
    context: *Context,
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    expected: Type,
    origin: core.SourceOrigin,
) anyerror!TypeInfo {
    return checkWithOptions(allocator, state, sema, env, expr, expected, origin, .{ .context = context });
}

/// Checking mode of bidirectional checking. Only a base-less patch literal
/// needs its expected type; every other expression is synthesized and
/// compared with `Type.accepts`. Positions that pass an expected type are
/// arguments, record fields, `with` entries, annotated bindings, returns,
/// defaults and the fallback of `??`.
fn checkWithOptions(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    expected: Type,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) anyerror!TypeInfo {
    if (expr == .patch) return checkPatchLiteral(allocator, state, sema, env, expr.patch, expected, origin, options);
    const info = try exprInfoWithOptions(allocator, state, sema, env, expr, origin, options);
    try ensureType(state, allocator, info, expected, origin);
    return info;
}

/// The span that identifies an expression for editor queries.
pub fn expressionSpan(expr: ast.Expr) ?ast.Span {
    return switch (expr) {
        .ident => |ident| ident.name_span,
        .call => |call| call.callee.span,
        .member => |member| member.name_span,
        .record => |record| record.type_name_span,
        .lambda => |lambda| lambda.span,
        .patch => |literal| literal.keyword_span,
        else => null,
    };
}

fn synthesize(
    caller_allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: ast.Expr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) anyerror!TypeInfo {
    if (state) |owner| try owner.checkAnalysisCanceled();
    options.context.expression_visits += 1;
    const allocator = if (state) |owner| owner.inferenceAllocator() else caller_allocator;
    return switch (expr) {
        .hole => |id| infoFromHole(id),
        .string => infoFromType(Type.string),
        .color => infoFromType(Type.color),
        .number => infoFromType(Type.number),
        .boolean => infoFromType(Type.boolean),
        .none => infoFromType(Type.none),
        .enum_case => |case| infoFromType(Type.enumType(case.enum_name).inModule(case.module_id orelse sema.module_id)),
        .ident => |ident| blk: {
            const name = ident.name;
            switch (try options.context.name_resolution.resolveValue(sema, TypeInfo, ident.reference(), try lexicalValue(env, ident.reference(), options))) {
                .local => |info| {
                    try info.requireValid();
                    try recordReference(state, options, ident.ref_id, .local);
                    break :blk info;
                },
                .constant => |resolved| {
                    try recordReference(state, options, ident.ref_id, .{ .constant = resolved.key });
                    if (options.binding_query != null) break :blk infoFromType(resolved.decl.value_type);
                    if (options.context.invalid_declarations.contains(resolved.key)) return error.AlreadyDiagnosed;
                    if (options.context.visiting.contains(resolved.key)) break :blk infoFromType(resolved.decl.value_type);
                    try options.context.visiting.put(resolved.key, {});
                    defer _ = options.context.visiting.remove(resolved.key);
                    var constant_env = TypeEnv.init(allocator);
                    defer constant_env.deinit();
                    const constant_sema = sema.forModule(resolved.module_id);
                    const constant_origin = core.SourceOrigin.at(constant_sema.originPath(), resolved.decl.span);
                    var nested = options;
                    nested.declaration_scope = false;
                    const value = if (resolved.decl.value == .patch)
                        try checkWithOptions(allocator, state, &constant_sema, &constant_env, resolved.decl.value, resolved.decl.value_type, constant_origin, nested)
                    else
                        try exprInfoWithOptions(allocator, state, &constant_sema, &constant_env, resolved.decl.value, constant_origin, nested);
                    break :blk semantic_types.refineTypeInfo(infoFromType(resolved.decl.value_type), value);
                },
                .function => |resolved| {
                    if (resolved.decl.type_params.items.len != 0 and resolved.decl.instance_id == null) {
                        try addUserReport(state, origin, "UninstantiatedFunction", "generic function '{s}' requires a concrete call", .{resolved.decl.name});
                        return error.InvalidType;
                    }
                    try recordReference(state, options, ident.ref_id, .{ .function = resolved.key });
                    break :blk infoFromType(try functionTypeForDecl(allocator, resolved.decl));
                },
                .primitive, .operator, .unknown => {},
            }
            if (!ident.reference().isQualified() and try reportAmbiguousName(state, sema, spanOrigin(origin, ident.name_span), .value, name)) return error.UnknownIdentifier;
            if (ident.reference().qualifier) |qualifier| if (isPageQualifier(sema, qualifier)) {
                try addUserReportAtSpan(state, origin, ident.name_span, "UnknownIdentifier", "'{s}' qualifies a page; a page qualifies only placement references, as in '&{s}'", .{ qualifier, name });
                return error.UnknownIdentifier;
            };
            try addUserReportAtSpan(state, origin, ident.name_span, "UnknownIdentifier", "unknown identifier: {s}", .{name});
            return error.UnknownIdentifier;
        },
        .binding_ref => |ref| try placementReferenceInfo(allocator, state, sema, env, ref, origin, options),
        .dereference => |operand| blk: {
            const info = try exprInfoWithOptions(allocator, state, sema, env, operand.target.*, origin, options);
            if (info.hole != null) break :blk info;
            if (info.ty.kind != .reference or info.ty.arguments.len != 1) {
                try addUserReport(state, origin, "ExpectedPlacementReference", "prefix '*' requires a Ref to a placement", .{});
                return error.InvalidType;
            }
            break :blk infoFromType(info.ty.arguments[0]);
        },
        .call => |call| try inferCallInfo(allocator, state, sema, env, call, origin, options),
        .apply => |apply| blk: {
            try rejectNamedArguments(state, origin, apply.arg_names, apply.arg_spans.items);
            break :blk try inferApplyInfo(allocator, state, sema, env, apply.callee.*, apply.args.items, origin, options);
        },
        .lambda => |lambda| try inferLambdaInfo(allocator, state, sema, env, lambda, origin, options),
        .record => |record| try inferRecordInfo(allocator, state, sema, env, record, origin, options),
        .record_update => |update| try inferRecordUpdateInfo(allocator, state, sema, env, update, origin, options),
        .patch => |literal| {
            try addUserReportAtSpan(state, origin, literal.keyword_span, "PatchTypeRequired", "cannot determine the type patched by 'with {{ … }}'; use it where a Patch<T> is expected or annotate the binding", .{});
            return error.InvalidType;
        },
        .member => |member| try inferMemberInfo(allocator, state, sema, env, member, origin, options),
        .optional_check => |check| if (options.binding_query != null) infoFromType(Type.boolean) else try inferOptionalCheckInfo(allocator, state, sema, env, check.target.*, origin, options),
        .coalesce => |coalesce| try inferCoalesceInfo(allocator, state, sema, env, coalesce, origin, options),
    };
}

// Trial inference uses the same lexical lookup and result-type rules as normal
// checking. It cannot instantiate functions, record editor facts or emit errors.
pub fn bindingResult(allocator: std.mem.Allocator, sema: *const SemanticEnv, stmt: *const ast.Statement, solver: *@import("binding_types.zig").Solver) !TypeInfo {
    var trial = Context.init(allocator);
    defer trial.deinit();
    var env = TypeEnv.init(allocator);
    defer env.deinit();
    // A patch literal has the type of its annotation.
    if (stmt.kind.let_binding.expr == .patch) {
        const annotation = stmt.kind.let_binding.type_annotation orelse return error.InvalidType;
        return infoFromType(annotation);
    }
    return exprInfoWithOptions(allocator, null, sema, &env, stmt.kind.let_binding.expr, core.SourceOrigin.at(sema.originPath(), stmt.span), .{
        .context = &trial,
        .validate_contracts = false,
        .binding_query = solver,
    });
}

fn lexicalValue(env: *const TypeEnv, name: ast.CallableName, options: InferenceOptions) !?TypeInfo {
    if (name.isQualified()) return null;
    if (env.get(name.name)) |value| return value;
    if (options.declaration_scope) if (options.binding_query) |q| return q.local(name.name);
    return null;
}

fn placementReferenceInfo(allocator: std.mem.Allocator, state: ?*core.DocumentState, sema: *const SemanticEnv, env: *const TypeEnv, ref: ast.BindingRefExpr, origin: core.SourceOrigin, options: InferenceOptions) !TypeInfo {
    const owner = sema.state orelse return error.InvalidType;
    if (ref.ambiguous_page) {
        try addUserReportAtSpan(state, origin, ref.ident.name_span, "AmbiguousReferencePage", "'{s}' does not identify a single stage page", .{ref.ident.name});
        return error.InvalidType;
    }
    const local = if (ref.ident.reference().isQualified()) null else env.get(ref.ident.name);
    if (ref.binding_id == null or (local != null and local.?.binding_id != ref.binding_id)) {
        try addUserReportAtSpan(state, origin, ref.ident.name_span, "InvalidReferenceTarget", "'&{s}' must name a document or page placement binding", .{ref.ident.name});
        return error.InvalidType;
    }
    const target = owner.scheduled_bindings.items[ref.binding_id.?];
    const ty = if (options.binding_query) |q| try q.reference(ref.binding_id.?) else target.ty orelse return error.ForwardBindingDiagnostic;
    if (ty.kind != .placed) {
        try addUserReportAtSpan(state, origin, ref.ident.name_span, "InvalidReferenceTarget", "'{s}' is not bound to a placement", .{target.name});
        return error.InvalidType;
    }
    if (state) |mutable| if (ref.ident.reference().name_span) |span| {
        try mutable.source_map.placement_uses.put(mutable.allocator, .{ .module_id = sema.module_id, .offset = span.start }, ref.binding_id.?);
    };
    return infoFromType(try (Type{ .kind = .reference }).withArguments(allocator, &.{ty}));
}

fn inferRecordInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    record: ast.RecordExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const record_decl = sema.record(record.module_id, record.type_name) orelse {
        if (sema.resolveTypeNameInContext(record.module_id orelse sema.module_id, record.type_name)) |ty| {
            if (ty.kind == .placed) {
                try addUserReportAtSpan(state, origin, record.type_name_span, "InvalidTypeConstruction", "{s} is a placement reference; use place! to register an input value", .{record.type_name});
                return error.InvalidType;
            }
        }
        if (sema.enumExists(record.module_id, record.type_name)) {
            try addUserReportAtSpan(state, origin, record.type_name_span, "InvalidTypeConstruction", "{s} is an enum type; use {s}.<case>", .{ record.type_name, record.type_name });
            return error.InvalidType;
        }
        if (record.module_id == null and try reportAmbiguousName(state, sema, spanOrigin(origin, record.type_name_span), .type, record.type_name)) return error.InvalidType;
        try addUserReportAtSpan(state, origin, record.type_name_span, "UnknownType", "unknown type: {s}", .{record.type_name});
        return error.InvalidType;
    };
    const generic = record_decl.decl.type_params.items.len != 0;
    const projected = options.binding_query != null;
    var ty = Type.recordType(record_decl.name).inModule(record_decl.module_id);
    if (projected and (!generic or record.type_args.items.len != 0))
        return infoFromType(if (generic) try ty.withArguments(allocator, record.type_args.items) else ty);
    if (!generic or record.type_args.items.len != 0) {
        try semantic_types.ensureTypeArgumentCount(state, record_decl.decl.type_params.items.len, record.type_args.items.len, origin);
    }
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    const actuals = try allocator.alloc(TypeInfo, record.fields.items.len);
    defer allocator.free(actuals);
    for (record.fields.items, actuals) |field_expr, *actual| {
        if (seen.contains(field_expr.name)) {
            try addUserReportAtSpan(state, origin, field_expr.name_span, "DuplicateField", "field '{s}' is already set in {s}", .{ field_expr.name, record.type_name });
            return error.InvalidType;
        }
        try seen.put(field_expr.name, {});
        const field = sema.recordField(ty.nominalId().?, field_expr.name) orelse {
            try addUserReportAtSpan(state, origin, field_expr.name_span, "UnknownField", "type '{s}' has no field '{s}'", .{ record.type_name, field_expr.name });
            return error.InvalidType;
        };
        // A patch literal is checked against the field type once it is known.
        actual.* = if (field_expr.value == .patch or (projected and !@import("generic_arguments.zig").hasParameter(field.value_type)))
            infoFromType(Type.any)
        else
            exprInfoWithOptions(allocator, state, sema, env, field_expr.value, origin, options) catch |err| switch (err) {
                error.PendingBindingType => infoFromType(Type.any),
                else => return err,
            };
    }
    if (generic) {
        const args = try @import("generic_arguments.zig").Arguments.init(allocator, record_decl.module_id, record_decl.decl.span.start, record_decl.decl.type_params.items.len);
        defer args.deinit(allocator);
        if (record.type_args.items.len != 0) {
            try args.explicit(record.type_args.items);
        } else {
            for (record.fields.items, actuals) |field_expr, actual| {
                const field = sema.recordField(ty.nominalId().?, field_expr.name).?;
                args.match(field.value_type, actual.ty) catch {
                    try addUserReport(state, origin, "ConflictingTypeArguments", "fields infer different types for a parameter of '{s}'", .{record.type_name});
                    return error.InvalidType;
                };
            }
        }
        for (args.known, record_decl.decl.type_params.items) |is_known, parameter| if (!is_known) {
            if (projected) return error.PendingBindingType;
            try addUserReport(state, origin, "CannotInferTypeArgument", "cannot determine concrete type argument '{s}' for '{s}'", .{ parameter.name, record.type_name });
            return error.InvalidType;
        };
        const arguments = try allocator.alloc(Type, args.bindings.len);
        defer allocator.free(arguments);
        for (arguments, args.bindings) |*argument, binding| argument.* = binding.replacement;
        ty = try ty.withArguments(allocator, arguments);
    }
    if (projected) return infoFromType(ty);
    errdefer ty.deinit(allocator);
    for (record.fields.items, actuals) |field_expr, actual| {
        var expected = (try sema.recordFieldType(allocator, ty, field_expr.name)).?;
        defer expected.deinit(allocator);
        if (field_expr.value == .patch) {
            _ = try checkWithOptions(allocator, state, sema, env, field_expr.value, expected, origin, options);
        } else try ensureType(state, allocator, actual, expected, origin);
    }
    for (record_decl.decl.fields.items) |field| {
        if (!seen.contains(field.name) and field.default_value == null) {
            try addUserReportAtSpan(state, origin, record.type_name_span, "MissingField", "value of type '{s}' requires field '{s}'; provide a value or declare a default", .{ record.type_name, field.name });
            return error.InvalidType;
        }
    }
    if (generic) try instantiateRecord(allocator, state orelse return error.InvalidType, sema, ty, record, record_decl, origin, options);
    return infoFromType(ty);
}

fn instantiateRecord(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    ty: Type,
    expression: ast.RecordExpr,
    definition: declarations.RecordDescriptor,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) anyerror!void {
    try state.checkAnalysisCanceled();
    if (state.type_instances.isChecking(ty.nominalId().?)) {
        try addUserReport(state, origin, "RecursiveInstantiation", "cannot establish termination of defaults for type '{s}'", .{definition.name});
        return error.InvalidType;
    }
    const instance = state.type_instances.find(ty) orelse create: {
        const bindings = try core.type_instances.substitutions(allocator, ty, definition.decl.*);
        defer allocator.free(bindings);
        var declaration = try definition.decl.clone(state.allocator);
        var owned = true;
        errdefer if (owned) declaration.deinit(state.allocator);
        var transform = @import("instantiate.zig").Transform{
            .allocator = state.allocator,
            .next_expression_id = &state.next_expression_id,
            .substitutions = bindings,
        };
        try transform.record(&declaration);
        declaration.type_params.deinit(state.allocator);
        declaration.type_params = .empty;
        const entry = try state.type_instances.add(ty, declaration);
        owned = false;
        errdefer entry.status = .failed;
        var body_sema = sema.forModule(definition.module_id);
        body_sema.record_source_facts = false;
        checkRecordInstanceDefaults(allocator, state, &body_sema, entry.declaration, options) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            try addUserReport(state, origin, "InvalidInstantiation", "instantiation of '{s}' failed; see the field default diagnostic", .{definition.name});
            return err;
        };
        entry.status = .checked;
        break :create entry;
    };
    if (instance.status == .failed) return error.AlreadyDiagnosed;
    if (expression.analysis_id) |id| try state.type_instances.construction_targets.put(id, instance);
}

fn checkRecordInstanceDefaults(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    declaration: ast.TypeDecl,
    options: InferenceOptions,
) !void {
    var env = TypeEnv.init(allocator);
    defer env.deinit();
    for (declaration.fields.items) |field| {
        try @import("semantics.zig").checkFieldTypeAnnotation(allocator, state, sema, sema.module_id, sema.originPath(), field);
        const default = field.default_value orelse continue;
        const origin = core.SourceOrigin.at(sema.originPath(), field.span);
        _ = try checkWithOptions(allocator, state, sema, &env, default.*, field.value_type, origin, options);
    }
}

fn inferRecordUpdateInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    update: ast.RecordUpdateExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const target_info = try exprInfoWithOptions(allocator, state, sema, env, update.target.*, origin, options);
    if (target_info.hole != null or options.binding_query != null) return target_info;
    if (target_info.ty.kind == .group) {
        if (update.operand != null) {
            try addUserReport(state, origin, "InvalidValueUpdate", "a Group is updated with 'with {{ gap = … }}', not with a patch value", .{});
            return error.InvalidType;
        }
        try rejectOverlappingValueUpdateFields(allocator, state, update.fields.items, origin);
        for (update.fields.items) |field| try inferGroupUpdateField(allocator, state, sema, env, target_info.ty, field, origin, options);
        return infoFromType(target_info.ty);
    }
    // W-App updates a record and W-Comp composes after a patch.
    const patched = switch (target_info.ty.kind) {
        .record => target_info.ty,
        .patch => target_info.ty.patchTarget() orelse return error.InvalidType,
        .optional => {
            try addUserReport(state, origin, "InvalidValueUpdate", "with cannot update an optional value; supply a fallback first, as in '(value ?? T {{}}) with …'", .{});
            return error.InvalidType;
        },
        else => {
            const actual = try typeInfoLabelAlloc(allocator, target_info);
            defer allocator.free(actual);
            try addUserReport(state, origin, "InvalidValueUpdate", "with expects a value with fields or a Patch<T>, got {s}", .{actual});
            return error.InvalidType;
        },
    };
    _ = patched.nominalId() orelse {
        try addUserReport(state, origin, "InvalidValueUpdate", "the updated value has a record type without a resolved declaration", .{});
        return error.InvalidType;
    };
    if (update.operand) |operand| {
        var expected = try Type.patchOf(allocator, patched);
        defer expected.deinit(allocator);
        _ = try checkWithOptions(allocator, state, sema, env, operand.*, expected, origin, options);
    } else try checkPatchBody(allocator, state, sema, env, patched, update.fields.items, update.analysis_id, origin, options);
    return infoFromType(target_info.ty);
}

/// P-Lit: a base-less `with { entries }` is a patch of the record type its
/// expected type names.
fn checkPatchLiteral(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    literal: ast.PatchExpr,
    expected: Type,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const wanted = if (expected.kind == .optional) (expected.optional_child orelse return error.InvalidType).* else expected;
    if (wanted.kind == .hole) return infoFromType(wanted);
    const target = wanted.patchTarget() orelse {
        switch (wanted.kind) {
            .any, .unresolved, .parameter => try addUserReportAtSpan(state, origin, literal.keyword_span, "PatchTypeRequired", "cannot determine the type patched by 'with {{ … }}'; use it where a Patch<T> is expected or annotate the binding", .{}),
            else => {
                const label = try typeLabelAlloc(allocator, wanted);
                defer allocator.free(label);
                try addUserReportAtSpan(state, origin, literal.keyword_span, "TypeMismatch", "expected {s}, got a patch; a base-less 'with {{ … }}' is a Patch<T>, which only a Patch<T> parameter, field or binding accepts", .{label});
            },
        }
        return error.InvalidType;
    };
    try semantic_types.ensurePatchTarget(state, target, spanOrigin(origin, literal.keyword_span));
    if (target.kind != .record) {
        try addUserReportAtSpan(state, origin, literal.keyword_span, "InvalidPatchType", "Patch<T> requires a record type T", .{});
        return error.InvalidType;
    }
    const ty = try Type.patchOf(if (state) |owner| owner.inferenceAllocator() else allocator, target);
    if (options.binding_query != null) return infoFromType(ty);
    // Editor queries read the patched type at the keyword, even while an
    // entry being typed does not check yet.
    if (state) |owner| if (sema.record_source_facts) {
        try owner.source_map.expression_types.put(owner.allocator, .{ .module_id = sema.module_id, .start = literal.keyword_span.start, .end = literal.keyword_span.end }, ty);
    };
    try checkPatchBody(allocator, state, sema, env, target, literal.fields.items, literal.analysis_id, origin, options);
    return infoFromType(ty);
}

/// Checks the entries of a `with` body against the patched record type and
/// records their paths for evaluation and analysis.
fn checkPatchBody(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    target: Type,
    fields: []const ast.RecordUpdateFieldExpr,
    analysis_id: ?u64,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !void {
    try rejectOverlappingValueUpdateFields(allocator, state, fields, origin);
    const store = if (state) |owner| owner.inferenceAllocator() else allocator;
    const paths = try store.alloc([]const core.patch.Step, fields.len);
    var complete = true;
    for (fields, paths) |field, *path| {
        if (try checkPatchEntry(allocator, store, state, sema, env, target, field, origin, options)) |steps| {
            path.* = steps;
        } else complete = false;
    }
    if (!complete) return;
    const owner = state orelse return;
    const id = analysis_id orelse return;
    try owner.patch_layouts.put(owner.allocator, id, .{ .ty = try target.clone(store), .paths = paths });
}

/// The field a path segment names and its position in the declaration.
fn patchStep(sema: *const SemanticEnv, record_type: Type, name: []const u8) ?core.patch.Step {
    // A Group's one updatable member.
    if (record_type.kind == .group) return if (std.mem.eql(u8, name, "gap")) .{ .field = "gap", .index = 0 } else null;
    const id = record_type.nominalId() orelse return null;
    const record = sema.record(id.module_id, id.name) orelse return null;
    for (record.decl.fields.items, 0..) |field, index| {
        if (std.mem.eql(u8, field.name, name)) return .{ .field = field.name, .index = @intCast(index) };
    }
    return null;
}

/// The record type whose fields a path continues into: a record field, or
/// the target of a `Patch<V>` field.
fn patchableType(ty: Type) ?Type {
    return switch (ty.kind) {
        .record => ty,
        .patch => ty.patchTarget(),
        else => null,
    };
}

/// Checks one entry; null when a hole interrupts its path.
fn checkPatchEntry(
    allocator: std.mem.Allocator,
    store: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    base_type: Type,
    update_field: ast.RecordUpdateFieldExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !?[]const core.patch.Step {
    const steps = try store.alloc(core.patch.Step, update_field.path.items.len);
    var current_type = try base_type.clone(allocator);
    defer current_type.deinit(allocator);
    for (update_field.path.items, 0..) |segment, index| {
        if (segment.name_hole != null) return null;
        var field_type = (try sema.recordFieldType(allocator, current_type, segment.name)) orelse {
            try addUserReportAtSpan(state, origin, segment.span, "UnknownField", "type '{s}' has no field '{s}'", .{ current_type.type_name orelse current_type.label(), segment.name });
            return error.InvalidType;
        };
        defer field_type.deinit(allocator);
        steps[index] = patchStep(sema, current_type, segment.name) orelse return error.InvalidType;

        const last = index + 1 == update_field.path.items.len;
        if (last and update_field.op == .set) {
            _ = try checkWithOptions(allocator, state, sema, env, update_field.value, field_type, origin, options);
            return steps;
        }
        // P-Nest applies to a record field and composes after a patch field.
        // A path may also continue into a Group field to set its gap.
        const next_type = patchableType(field_type) orelse if (field_type.kind == .group and !last) field_type else {
            const path = try ast.formatRecordPath(allocator, update_field.path.items[0 .. index + 1]);
            defer allocator.free(path);
            const label = try typeLabelAlloc(allocator, field_type);
            defer allocator.free(label);
            const hint = switch (field_type.kind) {
                .optional => "; an optional field has no fields to update",
                .group => "; set a Group's gap with 'path.gap = …'",
                else => "",
            };
            try addUserReportAtSpan(state, origin, segment.span, "InvalidValueUpdatePath", "field '{s}' has type {s}, which has no fields{s}", .{ path, label, hint });
            return error.InvalidType;
        };
        if (last) {
            var expected = try Type.patchOf(allocator, next_type);
            defer expected.deinit(allocator);
            _ = try checkWithOptions(allocator, state, sema, env, update_field.value, expected, origin, options);
            return steps;
        }
        const next = try next_type.clone(allocator);
        current_type.deinit(allocator);
        current_type = next;
    }
    return steps;
}

fn rejectOverlappingValueUpdateFields(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    fields: []const ast.RecordUpdateFieldExpr,
    origin: core.SourceOrigin,
) !void {
    for (fields, 0..) |left, left_index| {
        for (fields[left_index + 1 ..]) |right| {
            if (!ast.recordPathsOverlap(left.path.items, right.path.items)) continue;
            const left_text = try ast.formatRecordPath(allocator, left.path.items);
            defer allocator.free(left_text);
            const right_text = try ast.formatRecordPath(allocator, right.path.items);
            defer allocator.free(right_text);
            try addUserReportAtSpan(state, origin, right.path_span, "OverlappingValueUpdate", "update path '{s}' overlaps '{s}'", .{ left_text, right_text });
            return error.InvalidType;
        }
    }
}

/// `g with { gap = … }` on a Group value.
fn inferGroupUpdateField(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    base_type: Type,
    update_field: ast.RecordUpdateFieldExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !void {
    const segment = update_field.path.items[0];
    if (segment.name_hole != null) return;
    var field_type = (try sema.recordFieldType(allocator, base_type, segment.name)) orelse {
        try addUserReportAtSpan(state, origin, segment.span, "UnknownField", "type '{s}' has no field '{s}'", .{ base_type.type_name orelse base_type.label(), segment.name });
        return error.InvalidType;
    };
    defer field_type.deinit(allocator);
    if (update_field.path.items.len != 1 or update_field.op != .set) {
        try addUserReportAtSpan(state, origin, segment.span, "InvalidValueUpdatePath", "field '{s}' of a Group has no fields", .{segment.name});
        return error.InvalidType;
    }
    _ = try checkWithOptions(allocator, state, sema, env, update_field.value, field_type, origin, options);
}

fn inferMemberInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    member: ast.MemberExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    if (member.name_hole) |hole_id| return infoFromHole(hole_id);
    if (member.target.* == .ident) {
        const enum_name = member.target.ident.name;
        if ((try options.context.name_resolution.resolveValue(sema, TypeInfo, member.target.ident.reference(), try lexicalValue(env, member.target.ident.reference(), options))) == .unknown) {
            if (sema.enumExists(null, enum_name)) {
                if (member.optional) {
                    try addUserReportAtSpan(state, origin, member.name_span, "InvalidOptionalMember", "enum cases use '.'; '?.' requires a value receiver", .{});
                    return error.InvalidType;
                }
                try addUserReportAtSpan(state, origin, member.name_span, "UnknownEnumCase", "enum '{s}' has no case '{s}'", .{ enum_name, member.name });
                return error.InvalidType;
            }
        }
    }

    const target_info = try exprInfoWithOptions(allocator, state, sema, env, member.target.*, origin, options);
    if (target_info.hole != null) return target_info;
    if (member.optional) {
        const receiver = if (target_info.ty.kind == .optional)
            infoFromType((target_info.ty.optional_child orelse return error.InvalidType).*)
        else
            target_info;
        const field = try inferMemberInfoFromTargetInfo(allocator, state, sema, receiver, member.name, member.name_span, origin);
        if (target_info.ty.kind != .optional or field.hole != null or field.ty.kind == .optional) return field;
        return infoFromType(try Type.optional(allocator, field.ty));
    }
    return inferMemberInfoFromTargetInfo(allocator, state, sema, target_info, member.name, member.name_span, origin);
}

fn inferMemberInfoFromTargetInfo(
    caller_allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    target_info: TypeInfo,
    member_name: []const u8,
    member_span: ?ast.Span,
    origin: core.SourceOrigin,
) !TypeInfo {
    const allocator = if (state) |owner| owner.inferenceAllocator() else caller_allocator;
    if (target_info.ty.kind == .optional) {
        try addUserReportAtSpan(state, origin, member_span, "InvalidOptionalMember", "optional receivers require ?. or an explicit fallback with ?? before member access", .{});
        return error.InvalidType;
    }
    if (target_info.ty.kind == .patch) {
        try addUserReportAtSpan(state, origin, member_span, "InvalidProperty", "a Patch<T> has no fields to read; apply it to a value with 'with'", .{});
        return error.InvalidType;
    }
    if (target_info.ty.kind == .placed) {
        const field_type = @import("../language/placement.zig").memberType(target_info.ty, member_name) orelse {
            const label = try typeLabelAlloc(allocator, target_info.ty);
            defer allocator.free(label);
            try addUserReportAtSpan(state, origin, member_span, "UnknownField", "type '{s}' has no field '{s}'", .{ label, member_name });
            return error.InvalidType;
        };
        return infoFromType(field_type);
    }
    if (target_info.ty.kind == .group) {
        const field_type = Type.groupMemberType(member_name) orelse {
            try addUserReportAtSpan(state, origin, member_span, "UnknownField", "type 'Group' has no field '{s}'", .{member_name});
            return error.InvalidType;
        };
        return infoFromType(field_type);
    }
    if (target_info.ty.kind == .record) {
        const record_id = target_info.ty.nominalId() orelse {
            try addUserReportAtSpan(state, origin, member_span, "InvalidType", "this value has a record type without a resolved declaration", .{});
            return error.InvalidType;
        };
        const field_type = (try sema.recordFieldType(allocator, target_info.ty, member_name)) orelse {
            try addUserReportAtSpan(state, origin, member_span, "UnknownField", "type '{s}' has no field '{s}'", .{ record_id.name, member_name });
            return error.InvalidType;
        };
        return infoFromType(field_type);
    }
    if (!isPropertyTarget(target_info)) {
        const message = if (target_info.ty.kind == .selection)
            "selection fields cannot be read directly; select an element with first(...) before reading its fields"
        else
            "member reads require a value with fields, Document, Page, or a placement reference";
        try addUserReportAtSpan(state, origin, member_span, "InvalidProperty", "{s}", .{message});
        return error.InvalidType;
    }
    if (target_info.ty.kind == .page and language_names.parseAnchorName(member_name) != null) {
        return infoFromType(Type.anchor);
    }
    if (target_info.ty.kind == .page and @import("../language/placement.zig").dimensionAxis(member_name) != null) {
        return infoFromType(Type.dimension);
    }
    const field_type = fieldTypeForTarget(sema, target_info, member_name) orelse {
        try addUserReportAtSpan(state, origin, member_span, "UnknownField", "unknown field: {s}", .{member_name});
        return error.InvalidType;
    };
    return infoFromType(field_type);
}

fn inferOptionalCheckInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    target: ast.Expr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const target_info = try exprInfoWithOptions(allocator, state, sema, env, target, origin, options);
    if (target_info.hole != null) return target_info;
    if (target_info.ty.kind != .optional) {
        try addUserReport(state, origin, "TypeMismatch", "'?' expects an optional value", .{});
        return error.InvalidType;
    }
    return infoFromType(Type.boolean);
}

fn inferCoalesceInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    coalesce: ast.CoalesceExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const target_info = try exprInfoWithOptions(allocator, state, sema, env, coalesce.target.*, origin, options);
    if (target_info.hole != null) return target_info;
    if (target_info.ty.kind != .optional) {
        try addUserReport(state, origin, "TypeMismatch", "'??' expects an optional value", .{});
        return error.InvalidType;
    }
    const child = target_info.ty.optional_child orelse {
        try addUserReport(state, origin, "TypeMismatch", "invalid optional type", .{});
        return error.InvalidType;
    };
    // The fallback is checked against the left side's child type.
    if (coalesce.fallback.* == .patch) {
        _ = try checkWithOptions(allocator, state, sema, env, coalesce.fallback.*, child.*, origin, options);
        return infoFromType(child.*);
    }
    const fallback_info = try exprInfoWithOptions(allocator, state, sema, env, coalesce.fallback.*, origin, options);
    if (fallback_info.hole != null) return fallback_info;
    const result_type = if (fallback_info.ty.kind == .optional or fallback_info.ty.kind == .none) target_info.ty else child.*;
    try ensureType(state, allocator, fallback_info, result_type, origin);
    return infoFromType(result_type);
}

fn functionTypeForDecl(allocator: std.mem.Allocator, func: ast.FunctionDecl) !Type {
    const params = try allocator.alloc(Type, func.params.items.len);
    defer allocator.free(params);
    for (func.params.items, 0..) |param, index| params[index] = param.ty;
    return try Type.functionType(allocator, params, func.result_type);
}

fn inferLambdaInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    lambda: ast.LambdaExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    var local_env = try env.clone();
    defer local_env.deinit();
    var parameter_names = @import("env.zig").NameEnv.init(allocator);
    defer parameter_names.deinit();
    const param_types = try allocator.alloc(Type, lambda.params.items.len);
    defer allocator.free(param_types);
    for (lambda.params.items, 0..) |param, index| {
        if (parameter_names.contains(param.name)) {
            try addUserReport(state, origin, "DuplicateBinding", "binding '{s}' is already defined in this scope", .{param.name});
            return error.DuplicateBinding;
        }
        try parameter_names.put(param.name);
        param_types[index] = param.ty;
        try local_env.put(param.name, infoFromType(param.ty));
    }
    const body_info = try exprInfoWithOptions(allocator, state, sema, &local_env, lambda.body.*, origin, options);
    if (body_info.hole != null) return body_info;
    return infoFromType(try Type.functionType(allocator, param_types, body_info.ty));
}

fn inferCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) anyerror!TypeInfo {
    if (call.callee.name_hole) |hole_id| return infoFromHole(hole_id);
    const binding = try options.context.name_resolution.resolveValue(sema, TypeInfo, call.callee, try lexicalValue(env, call.callee, options));
    if (call.type_args.items.len != 0) {
        const expected_count = switch (binding) {
            .function => |resolved| resolved.decl.type_params.items.len,
            .primitive => |primitive| primitive.type_parameter_count,
            .unknown => call.type_args.items.len,
            else => 0,
        };
        try semantic_types.ensureTypeArgumentCount(state, expected_count, call.type_args.items.len, origin);
    }
    switch (binding) {
        .local => try recordReference(state, options, call.callee.call_id, .local),
        .constant => |resolved| try recordReference(state, options, call.callee.call_id, .{ .constant = resolved.key }),
        .primitive => |primitive| try recordReference(state, options, call.callee.call_id, .{ .primitive = @intFromEnum(primitive.op) }),
        .operator => try recordReference(state, options, call.callee.call_id, .operator),
        // A generic call records the instance it selects.
        .function, .unknown => {},
    }
    return switch (binding) {
        .local => |callee_info| blk: {
            try callee_info.requireValid();
            if (callee_info.hole != null) break :blk callee_info;
            if (callee_info.ty.kind == .function and callee_info.ty.fn_result != null) {
                try rejectNamedArguments(state, origin, call.arg_names, call.arg_spans.items);
                break :blk try inferFunctionValueCallInfo(allocator, state, sema, env, callee_info, call.args.items, origin, options);
            }
            try addUserReportAtSpan(state, origin, preferredDiagnosticSpan(call.callee.name_span, call.callee.span), "UnknownFunction", "local binding '{s}' is not callable", .{call.callee.name});
            return error.UnknownFunction;
        },
        .constant => |resolved| blk: {
            const const_info = infoFromType(resolved.decl.value_type);
            if (const_info.ty.kind == .function and const_info.ty.fn_result != null) {
                try rejectNamedArguments(state, origin, call.arg_names, call.arg_spans.items);
                break :blk try inferFunctionValueCallInfo(allocator, state, sema, env, const_info, call.args.items, origin, options);
            }
            try addUserReportAtSpan(state, origin, preferredDiagnosticSpan(call.callee.name_span, call.callee.span), "UnknownFunction", "constants are values; use '{s}' without parentheses", .{call.callee.name});
            return error.UnknownFunction;
        },
        .function => |resolved| blk: {
            const parameters = try userParameters(allocator, resolved.decl);
            defer allocator.free(parameters);
            const sources = (try bindCall(allocator, state, options, origin, call, parameters, false)) orelse {
                if (firstHoleInArgs(call.args.items)) |id| break :blk infoFromHole(id);
                return error.InvalidArity;
            };
            defer allocator.free(sources);
            if (options.binding_query != null) break :blk try declaredCallResult(allocator, sema, env, call, origin, resolved, sources, options);
            if (resolved.decl.type_params.items.len != 0 and resolved.decl.instance_id == null) {
                if (firstHoleInArgs(call.args.items)) |id| break :blk infoFromHole(id);
            }
            const concrete = if (resolved.decl.type_params.items.len != 0 and resolved.decl.instance_id == null)
                try instantiateFunction(allocator, state, sema, env, call, origin, resolved, sources, options)
            else
                resolved;
            try recordReference(state, options, call.callee.call_id, .{ .function = concrete.key });
            const callee_sema = sema.forModule(concrete.module_id);
            break :blk try inferUserCallInfo(allocator, state, sema, &callee_sema, env, call, origin, concrete.decl, sources, options);
        },
        .primitive => |primitive| blk: {
            const variadic = primitive.max_arity == registry.variadic_arity;
            if (variadic and !call.arg_names.any()) break :blk try inferPrimitiveCallInfo(allocator, state, sema, env, call, origin, primitive, options);
            const parameters = try primitiveParameters(allocator, primitive);
            defer allocator.free(parameters);
            const sources = (try bindCall(allocator, state, options, origin, call, parameters, variadic)) orelse {
                if (firstHoleInArgs(call.args.items)) |id| break :blk infoFromHole(id);
                return error.InvalidArity;
            };
            defer allocator.free(sources);
            if (!call.arg_names.any()) break :blk try inferPrimitiveCallInfo(allocator, state, sema, env, call, origin, primitive, options);
            // Primitive rules address parameters by position. Check a view
            // of the call whose arguments are in parameter order; the
            // arguments themselves are still evaluated in source order.
            var ordered = try OrderedCall.init(allocator, call, sources);
            defer ordered.deinit(allocator);
            break :blk try inferPrimitiveCallInfo(allocator, state, sema, env, ordered.call, origin, primitive, options);
        },
        .operator => |operator| try inferOperatorCallInfo(allocator, state, sema, env, call, origin, operator, options),
        .unknown => {
            try reportCallResolutionFailure(allocator, state, sema, call.callee, origin);
            return error.UnknownFunction;
        },
    };
}

// Arguments that cannot constrain the result are left to normal checking.
// A missing argument type need not block other evidence for the same parameter.
fn declaredCallResult(allocator: std.mem.Allocator, sema: *const SemanticEnv, env: *const TypeEnv, call: ast.CallExpr, origin: core.SourceOrigin, definition: semantic_env.ResolvedFunction, sources: []const ast.ParamSource, options: InferenceOptions) !TypeInfo {
    const generic = @import("generic_arguments.zig");
    const func = definition.decl;
    if (!generic.hasParameter(func.result_type)) return infoFromType(func.result_type);
    const args = try generic.Arguments.init(allocator, definition.module_id, func.span.start, func.type_params.items.len);
    if (call.type_args.items.len != 0) {
        try args.explicit(call.type_args.items);
    } else {
        for (func.params.items, sources) |param, source| {
            const index = switch (source) {
                .argument => |position| position,
                .default => continue,
            };
            const pattern = param.ty;
            if (!args.constrains(pattern, func.result_type)) continue;
            // A patch literal takes its type from the parameter.
            if (call.args.items[index] == .patch) continue;
            const actual = exprInfoWithOptions(allocator, null, sema, env, call.args.items[index], origin, options) catch |err| switch (err) {
                error.PendingBindingType => continue,
                else => return err,
            };
            try args.match(pattern, actual.ty);
        }
    }
    if (!args.determines(func.result_type)) return error.PendingBindingType;
    const solver = options.binding_query.?;
    if (options.declaration_scope and call.type_args.items.len == 0) if (call.callee.call_id) |id| {
        if (!solver.context.binding_arguments.contains(id)) {
            const store = options.binding_query.?.state.inferenceAllocator();
            var evidence: std.ArrayList(Type.Substitution) = .empty;
            for (args.bindings, args.known) |b, known| {
                if (known and generic.mentions(func.result_type, b.parameter)) try evidence.append(store, .{ .parameter = b.parameter, .replacement = try b.replacement.clone(store) });
            }
            try solver.context.binding_arguments.put(id, evidence.items);
        }
    };
    return infoFromType(try func.result_type.substitute(allocator, args.bindings));
}

fn instantiateFunction(
    allocator: std.mem.Allocator,
    maybe_state: ?*core.DocumentState,
    caller_sema: *const SemanticEnv,
    env: *const TypeEnv,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    definition: semantic_env.ResolvedFunction,
    sources: []const ast.ParamSource,
    options: InferenceOptions,
) anyerror!semantic_env.ResolvedFunction {
    const state = maybe_state orelse return error.InvalidType;
    try state.checkAnalysisCanceled();
    const func = definition.decl;
    const generic_arguments = @import("generic_arguments.zig");
    const args = try generic_arguments.Arguments.init(allocator, definition.module_id, func.span.start, func.type_params.items.len);
    defer args.deinit(allocator);
    const bindings = args.bindings;
    const known = args.known;
    if (call.type_args.items.len != 0) {
        try args.explicit(call.type_args.items);
    } else {
        const fixed = if (call.callee.call_id) |id| options.context.binding_arguments.get(id) else null;
        for (fixed orelse &.{}) |b| {
            bindings[b.parameter.index] = b;
            known[b.parameter.index] = true;
        }
        // Type arguments are inferred in parameter order, whatever order
        // the arguments are written in. Defaults do not contribute.
        for (func.params.items, sources) |parameter, source| {
            const index = switch (source) {
                .argument => |position| position,
                .default => continue,
            };
            // A patch literal is checked against the instantiated parameter.
            if (call.args.items[index] == .patch) continue;
            const at = callArgumentOrigin(call, index, origin);
            const actual = try exprInfoWithOptions(allocator, state, caller_sema, env, call.args.items[index], at, options);
            if (fixed != null and args.determines(parameter.ty)) {
                var expected = try parameter.ty.substitute(allocator, bindings);
                defer expected.deinit(allocator);
                try ensureType(state, allocator, actual, expected, at);
            }
            args.match(parameter.ty, actual.ty) catch {
                try addUserReport(state, at, "ConflictingTypeArguments", "arguments infer different types for a parameter of '{s}'", .{func.name});
                return error.InvalidType;
            };
        }
    }
    for (known, func.type_params.items) |is_known, parameter| if (!is_known) {
        try addUserReport(state, origin, "CannotInferTypeArgument", "cannot determine concrete type argument '{s}' for '{s}'", .{ parameter.name, func.name });
        return error.InvalidType;
    };
    const concrete = try instantiateBoundFunction(allocator, state, caller_sema, definition, bindings, origin, options.context);
    if (call.callee.call_id) |id| try state.instantiations.call_targets.put(id, concrete.key);
    return concrete;
}

fn instantiateBoundFunction(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    caller_sema: *const SemanticEnv,
    definition: semantic_env.ResolvedFunction,
    bindings: []const Type.Substitution,
    origin: core.SourceOrigin,
    context: *Context,
) anyerror!semantic_env.ResolvedFunction {
    const func = definition.decl;
    const arguments = try allocator.alloc(Type, bindings.len);
    defer allocator.free(arguments);
    for (arguments, bindings) |*argument, binding| argument.* = binding.replacement;
    const instance_key = core.function_instances.Key{ .definition = definition.key, .arguments = arguments };
    if (state.instantiations.isChecking(definition.key)) {
        try addUserReport(state, origin, "RecursiveFunction", "recursive call to generic function '{s}'", .{func.name});
        return error.InvalidType;
    }
    const instance = state.instantiations.find(instance_key) orelse create: {
        var declaration = try func.clone(state.allocator);
        var owned = true;
        errdefer if (owned) declaration.deinit(state.allocator);
        var transform = @import("instantiate.zig").Transform{
            .allocator = state.allocator,
            .next_expression_id = &state.next_expression_id,
            .substitutions = bindings,
        };
        try transform.function(&declaration);
        const entry = try state.instantiations.add(instance_key, declaration);
        owned = false;
        errdefer entry.status = .failed;
        const key = core.functionDeclarationKey(definition.module_id, entry.declaration);
        try state.functions.put(key, entry.declaration);
        var body_sema = caller_sema.forModule(definition.module_id);
        body_sema.record_source_facts = false;
        const checker = @import("check.zig");
        const path = body_sema.originPath();
        try @import("semantics.zig").checkFunctionTypeAnnotations(allocator, state, &body_sema, definition.module_id, path, entry.declaration);
        const diagnostics_start = state.diagnostics.entries.items.len;
        checker.checkFunction(context, allocator, state, &body_sema, path, entry.declaration) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            if (isStandardModule(state, definition.module_id)) {
                // A standard-library body fails only for the type arguments
                // its caller chose, so its diagnostics belong to the call.
                try relocateDiagnostics(state, diagnostics_start, origin);
            } else {
                try addUserReport(state, origin, "InvalidInstantiation", "instantiation of '{s}' failed; see the function body diagnostic", .{func.name});
            }
            return err;
        };
        entry.status = .checked;
        break :create entry;
    };
    if (instance.status == .failed) return error.AlreadyDiagnosed;
    const key = core.functionDeclarationKey(definition.module_id, instance.declaration);
    return .{ .key = key, .module_id = definition.module_id, .decl = instance.declaration };
}

fn isStandardModule(state: *const core.DocumentState, module_id: core.SourceModuleId) bool {
    const module = state.moduleById(module_id) orelse return false;
    return module.kind == .library and std.mem.startsWith(u8, module.spec, "std:");
}

fn relocateDiagnostics(state: *core.DocumentState, start: usize, origin: core.SourceOrigin) !void {
    for (state.diagnostics.entries.items[start..]) |*diagnostic| {
        const previous = diagnostic.origin orelse continue;
        diagnostic.origin = try origin.clone(state.allocator);
        previous.deinit(state.allocator);
    }
}

/// Prepares a display call from a concrete placement input, without synthesizing
/// a source-level call or erasing the receiver's type arguments.
pub fn prepareDisplay(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    input: Type,
    origin: core.SourceOrigin,
    context: *Context,
) anyerror!core.native_display.Target {
    try state.checkAnalysisCanceled();
    if (input.kind == .group) return .group;
    if (core.native_display.kindForType(state, input)) |kind| {
        core.native_display.validateType(state, input, kind) catch |err| {
            const label = try typeLabelAlloc(allocator, input);
            defer allocator.free(label);
            try addUserReport(state, origin, "InvalidNativeDisplay", "native display type '{s}' does not satisfy its rendering contract", .{label});
            return err;
        };
        const resolve = if (sema.displayForType(input) != null) blk: {
            const function = try prepareDisplayFunction(allocator, state, sema, input, origin, context);
            if (!Type.eql(input, function.decl.result_type)) {
                try addUserReport(state, origin, "InvalidNativeDisplay", "a native display must return its own input type", .{});
                return error.InvalidNativeDisplay;
            }
            break :blk function.key;
        } else null;
        return .{ .native = .{ .kind = kind, .resolve = resolve } };
    }
    return .{ .function = (try prepareDisplayFunction(allocator, state, sema, input, origin, context)).key };
}

fn prepareDisplayFunction(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    input: Type,
    origin: core.SourceOrigin,
    context: *Context,
) anyerror!semantic_env.ResolvedFunction {
    try state.checkAnalysisCanceled();
    const generic_arguments = @import("generic_arguments.zig");
    if (!generic_arguments.isConcrete(input)) {
        try addUserReport(state, origin, "UnresolvedDisplayType", "display requires a fully concrete input type", .{});
        return error.InvalidType;
    }
    const definition = sema.displayForType(input) orelse {
        const label = try typeLabelAlloc(allocator, input);
        defer allocator.free(label);
        try addUserReport(state, origin, "MissingDisplay", "type '{s}' has no display declaration", .{label});
        return error.InvalidType;
    };
    var receiver = try Type.placedOf(allocator, input);
    defer receiver.deinit(allocator);
    const concrete = if (definition.decl.type_params.items.len == 0) definition else instantiate: {
        const parameters = definition.decl.type_params.items;
        const bindings = try allocator.alloc(Type.Substitution, parameters.len);
        defer allocator.free(bindings);
        const known = try allocator.alloc(bool, parameters.len);
        defer allocator.free(known);
        @memset(known, false);
        for (bindings, 0..) |*binding, index| binding.* = .{
            .parameter = .{ .module_id = definition.module_id, .declaration_start = definition.decl.span.start, .index = @intCast(index) },
            .replacement = Type.any,
        };
        try generic_arguments.infer(definition.decl.params.items[0].ty, receiver, bindings, known);
        for (known) |is_known| if (!is_known) {
            try addUserReport(state, origin, "UnresolvedDisplayType", "cannot infer every type argument of display", .{});
            return error.InvalidType;
        };
        break :instantiate try instantiateBoundFunction(allocator, state, sema, definition, bindings, origin, context);
    };
    try ensureType(state, allocator, infoFromType(receiver), concrete.decl.params.items[0].ty, origin);
    if (concrete.decl.result_type.kind != .record and concrete.decl.result_type.kind != .group) {
        try addUserReport(state, origin, "InvalidDisplayResult", "display must return an unplaced presentation value after instantiation", .{});
        return error.InvalidType;
    }
    return concrete;
}

fn reportCallResolutionFailure(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    callee: ast.CallableName,
    origin: core.SourceOrigin,
) !void {
    switch (sema.resolveFunction(callee)) {
        .unknown_alias => |alias| if (isPageQualifier(sema, alias))
            try addUserReportAtSpan(state, origin, preferredDiagnosticSpan(callee.qualifier_span, callee.span), "UnknownModuleAlias", "'{s}' names a page, not an import alias; a page qualifies only placement references such as '&{s}::name'", .{ alias, alias })
        else
            try addUserReportAtSpan(state, origin, preferredDiagnosticSpan(callee.qualifier_span, callee.span), "UnknownModuleAlias", "unknown import alias: {s}", .{alias}),
        .ambiguous => _ = try reportAmbiguousName(state, sema, spanOrigin(origin, preferredDiagnosticSpan(callee.name_span, callee.span)), .value, callee.name),
        else => {
            const name = try callee.displayAlloc(allocator);
            defer allocator.free(name);
            const span = preferredDiagnosticSpan(callee.name_span, callee.span);
            // A primitive outside the prelude needs an import of the module
            // that exports it.
            if (!callee.isQualified()) if (registry.lookupPrimitiveCall(callee.name)) |descriptor| {
                if (!kernel.isPublic(descriptor.op))
                    return addUserReportAtSpan(state, origin, span, "UnknownFunction", "unknown function: {s}; use place!(value, target = page) to place a value on a page", .{name});
                if (kernel.facade(descriptor.op)) |spec|
                    return addUserReportAtSpan(state, origin, span, "UnknownFunction", "unknown function: {s}; import it with 'import {s} as {{ {s} }}'", .{ name, spec, name });
            };
            try addUserReportAtSpan(state, origin, span, "UnknownFunction", "unknown function: {s}", .{name});
        },
    }
}

fn inferApplyInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    callee: ast.Expr,
    args: []const ast.Expr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    const callee_info = try exprInfoWithOptions(allocator, state, sema, env, callee, origin, options);
    return try inferFunctionValueCallInfo(allocator, state, sema, env, callee_info, args, origin, options);
}

fn inferFunctionValueCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    callee_info: TypeInfo,
    args: []const ast.Expr,
    origin: core.SourceOrigin,
    options: InferenceOptions,
) !TypeInfo {
    if (callee_info.hole != null) return callee_info;
    if (callee_info.ty.kind != .function or callee_info.ty.fn_result == null) {
        const actual_label = try typeInfoLabelAlloc(allocator, callee_info);
        defer allocator.free(actual_label);
        try addUserReport(state, origin, "TypeMismatch", "expected Function, got {s}", .{actual_label});
        return error.InvalidType;
    }
    if (options.binding_query != null) return infoFromType(callee_info.ty.fn_result.?.*);
    if (args.len != callee_info.ty.fn_params.len) {
        if (firstHoleInArgs(args)) |hole_id| return infoFromHole(hole_id);
        try addUserReport(state, origin, "InvalidArity", "expected {d}, got {d}", .{ callee_info.ty.fn_params.len, args.len });
        return error.InvalidArity;
    }
    for (args, 0..) |arg, index| {
        _ = try checkWithOptions(allocator, state, sema, env, arg, callee_info.ty.fn_params[index], origin, options);
    }
    return infoFromType(callee_info.ty.fn_result.?.*);
}

fn inferUserCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    caller_sema: *const SemanticEnv,
    callee_sema: *const SemanticEnv,
    env: *const TypeEnv,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    func: ast.FunctionDecl,
    sources: []const ast.ParamSource,
    options: InferenceOptions,
) !TypeInfo {
    for (call.args.items, 0..) |arg, index| {
        const param = func.params.items[arguments_api.parameterOf(sources, index) orelse continue];
        const at = callArgumentOrigin(call, index, origin);
        _ = try checkWithOptions(allocator, state, caller_sema, env, arg, param.ty, at, options);
    }
    if (options.context.invalid_declarations.contains(core.functionDeclarationKey(callee_sema.module_id, func))) return error.AlreadyDiagnosed;
    return infoFromType(func.result_type);
}

fn userParameters(allocator: std.mem.Allocator, func: ast.FunctionDecl) ![]arguments_api.Parameter {
    const parameters = try allocator.alloc(arguments_api.Parameter, func.params.items.len);
    for (func.params.items, parameters) |param, *parameter| parameter.* = .{ .name = param.name, .has_default = param.default_value != null };
    return parameters;
}

/// Kernel primitives have no defaults; their descriptor names the parameters.
fn primitiveParameters(allocator: std.mem.Allocator, descriptor: registry.PrimitiveDescriptor) ![]arguments_api.Parameter {
    const parameters = try allocator.alloc(arguments_api.Parameter, descriptor.arg_names.len);
    for (descriptor.arg_names, parameters) |name, *parameter| parameter.* = .{ .name = name };
    return parameters;
}

/// The span of argument `index`, including its name when it is named.
fn argumentSpan(names: ast.ArgumentNames, spans: []const ast.Span, index: usize) ?ast.Span {
    const name = names.get(index);
    const value = if (index < spans.len) spans[index] else return if (name) |known| known.span else null;
    return .{ .start = if (name) |known| known.span.start else value.start, .end = value.end };
}

/// Function values have parameter types but no parameter names.
fn rejectNamedArguments(state: ?*core.DocumentState, origin: core.SourceOrigin, names: ast.ArgumentNames, spans: []const ast.Span) !void {
    const index = names.first() orelse return;
    try addUserReportAtSpan(state, origin, argumentSpan(names, spans, index), "NamedArgumentRequiresDeclaration", "a function value has no parameter names; pass '{s}' by position", .{names.get(index).?.name});
    return error.InvalidArity;
}

/// Binds the arguments of a call to the parameters of the declaration it
/// resolved to, once. A call with named arguments records the binding for
/// evaluation and editor queries. Returns null after reporting a failure,
/// or silently when an unfinished argument explains it.
fn bindCall(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    options: InferenceOptions,
    origin: core.SourceOrigin,
    call: ast.CallExpr,
    parameters: []const arguments_api.Parameter,
    variadic: bool,
) !?[]ast.ParamSource {
    switch (try arguments_api.bind(allocator, parameters, variadic, call.arg_names, call.args.items.len)) {
        .sources => |sources| {
            errdefer allocator.free(sources);
            if (call.arg_names.any() and !variadic and options.binding_query == null) if (state) |owner| if (call.callee.call_id) |id| {
                if (!owner.argument_maps.contains(id)) {
                    const owned = try owner.allocator.dupe(ast.ParamSource, sources);
                    errdefer owner.allocator.free(owned);
                    try owner.argument_maps.put(owner.allocator, id, owned);
                }
            };
            return sources;
        },
        .failure => |failure| {
            if (firstHoleInArgs(call.args.items) == null) try reportBindingFailure(state, origin, call, parameters, failure);
            return null;
        },
    }
}

fn reportBindingFailure(state: ?*core.DocumentState, origin: core.SourceOrigin, call: ast.CallExpr, parameters: []const arguments_api.Parameter, failure: arguments_api.Failure) !void {
    const callee = call.callee.name;
    const names = call.arg_names;
    const spans = call.arg_spans.items;
    switch (failure) {
        .too_many => |too_many| {
            var required: usize = 0;
            for (parameters) |parameter| required += @intFromBool(!parameter.has_default);
            const bound = if (required == too_many.limit) "" else "at most ";
            try addUserReportAtSpan(state, origin, argumentSpan(names, spans, too_many.argument), "TooManyArguments", "'{s}' takes {s}{d} argument{s}, got {d}", .{ callee, bound, too_many.limit, if (too_many.limit == 1) "" else "s", call.args.items.len });
        },
        .unknown => |unknown| {
            const name = names.get(unknown.argument).?.name;
            if (unknown.suggestion) |suggestion| {
                try addUserReportAtSpan(state, origin, argumentSpan(names, spans, unknown.argument), "UnknownArgument", "'{s}' has no parameter named '{s}'; did you mean '{s}'?", .{ callee, name, suggestion });
            } else {
                try addUserReportAtSpan(state, origin, argumentSpan(names, spans, unknown.argument), "UnknownArgument", "'{s}' has no parameter named '{s}'", .{ callee, name });
            }
        },
        .duplicate => |duplicate| try addUserReportAtSpan(state, origin, argumentSpan(names, spans, duplicate.argument), "DuplicateArgument", "parameter '{s}' of '{s}' is already given by argument {d}", .{ parameters[duplicate.parameter].name, callee, duplicate.previous + 1 }),
        .missing => |missing| try addUserReportAtSpan(state, origin, preferredDiagnosticSpan(call.callee.name_span, call.callee.span), "MissingArgument", "missing argument for parameter '{s}' of '{s}'", .{ parameters[missing.parameter].name, callee }),
        .variadic_by_name => |variadic| try addUserReportAtSpan(state, origin, argumentSpan(names, spans, variadic.argument), "VariadicArgumentByName", "'{s}' takes its '{s}' arguments by position only", .{ callee, names.get(variadic.argument).?.name }),
    }
}

/// A borrowed view of a call whose arguments are in parameter order.
const OrderedCall = struct {
    call: ast.CallExpr,
    exprs: []ast.Expr,
    spans: []ast.Span,

    fn init(allocator: std.mem.Allocator, call: ast.CallExpr, sources: []const ast.ParamSource) !OrderedCall {
        const exprs = try allocator.alloc(ast.Expr, sources.len);
        errdefer allocator.free(exprs);
        const with_spans = call.arg_spans.items.len == call.args.items.len;
        const spans = try allocator.alloc(ast.Span, if (with_spans) sources.len else 0);
        for (sources, 0..) |source, index| {
            const position = source.argument;
            exprs[index] = call.args.items[position];
            if (with_spans) spans[index] = call.arg_spans.items[position];
        }
        var view = call;
        view.args = .fromOwnedSlice(exprs);
        view.arg_spans = .fromOwnedSlice(spans);
        view.arg_names = .{};
        return .{ .call = view, .exprs = exprs, .spans = spans };
    }

    fn deinit(self: *OrderedCall, allocator: std.mem.Allocator) void {
        allocator.free(self.exprs);
        allocator.free(self.spans);
    }
};

fn callArgumentOrigin(call: ast.CallExpr, index: usize, origin: core.SourceOrigin) core.SourceOrigin {
    return if (origin.span != null and index < call.arg_spans.items.len) origin.withSpan(call.arg_spans.items[index]) else origin;
}

fn inferPrimitiveCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    descriptor: registry.PrimitiveDescriptor,
    options: InferenceOptions,
) !TypeInfo {
    const argument_count = call.args.items.len - @intFromBool(call.callee.composition != null);
    if (argument_count < descriptor.min_arity or argument_count > descriptor.max_arity) {
        if (firstHoleInArgs(call.args.items)) |hole_id| return infoFromHole(hole_id);
        if (descriptor.min_arity == descriptor.max_arity) {
            try addUserReport(state, origin, "InvalidArity", "expected {d}, got {d}", .{ descriptor.min_arity, argument_count });
        } else {
            try addUserReport(state, origin, "InvalidArity", "expected {d}..{d}, got {d}", .{ descriptor.min_arity, descriptor.max_arity, argument_count });
        }
        return error.InvalidArity;
    }
    if (options.binding_query != null) {
        // Value dependencies (including callbacks and placement scopes) are
        // checked later. Only operands selecting the result type are demanded.
        switch (descriptor.result_policy) {
            .first_arg, .argument_type, .placement, .first_selection_item => {
                const index: usize = if (descriptor.result_policy == .first_selection_item) 0 else descriptor.result_arg_index;
                if (index >= call.args.items.len) return error.InvalidArity;
                const input = try exprInfoWithOptions(allocator, null, sema, env, call.args.items[index], origin, options);
                if (input.hole != null) return input;
                return switch (descriptor.result_policy) {
                    .placement => infoFromType(try Type.placedOf(allocator, input.ty)),
                    .first_selection_item => infoFromType(try selectionItemType(null, input, origin)),
                    else => input,
                };
            },
            .typed_search => if (call.type_args.items.len == 1) {
                return infoFromType(try Type.selectionOf(allocator, try Type.placedOf(allocator, call.type_args.items[0])));
            },
            .singleton_selection => {
                const input = try exprInfoWithOptions(allocator, null, sema, env, call.args.items[0], origin, options);
                if (input.hole != null) return input;
                return infoFromType(try Type.selectionOf(allocator, input.ty));
            },
            .declared => switch (descriptor.op) {
                // Groups inspect their arguments.
                .group, .enclose => {},
                else => return infoFromType(registry.primitiveResultType(descriptor) orelse return error.InvalidType),
            },
        }
    }
    const argument_infos = try allocator.alloc(TypeInfo, call.args.items.len);
    defer allocator.free(argument_infos);
    for (call.args.items, 0..) |arg, index| {
        const arg_origin = if (call.callee.composition != null) callArgumentOrigin(call, index, origin) else origin;
        const actual = try exprInfoWithOptions(allocator, state, sema, env, arg, arg_origin, options);
        argument_infos[index] = actual;
        if (isPrimitiveFunctionArgument(descriptor, index)) continue;
        if (actual.hole == null and actual.ty.kind == .void and descriptor.op != .draw_when) {
            try addUserReport(state, origin, "VoidValue", "Void calls do not produce argument values", .{});
            return error.InvalidType;
        }
    }
    if (descriptor.op == .group or descriptor.op == .enclose) {
        if (call.callee.composition != null) {
            try ensureType(state, allocator, argument_infos[argument_count], Type.number, callArgumentOrigin(call, argument_count, origin));
        }
        const child_infos = argument_infos[0..argument_count];
        const selection = child_infos.len == 1 and child_infos[0].ty.kind == .selection;
        const placed = descriptor.op == .enclose or (call.callee.composition != null and child_infos.len > 0 and
            argument_infos[0].ty.kind == .placed);
        const children = try allocator.alloc(Type, if (selection) 0 else child_infos.len);
        defer allocator.free(children);
        for (child_infos, 0..) |info, index| {
            if (info.hole != null) return info;
            const ty = if (selection) info.ty.selectionItem() else info.ty;
            if (placed) {
                if (ty.kind != .placed) {
                    if (call.callee.composition) |composition| {
                        try addUserReport(state, callArgumentOrigin(call, index, origin), "InvalidGroupInput", "the operands of '{s}' must all be placements or all be unplaced presentation values", .{compositionSymbol(composition)});
                    } else {
                        try addUserReport(state, callArgumentOrigin(call, index, origin), "InvalidGroupInput", "{s} requires placement references; place each input first", .{call.callee.name});
                    }
                    return error.InvalidType;
                }
                if (!selection) children[index] = ty.placedInput() orelse Type.any;
            } else {
                if (selection or (ty.kind != .record and ty.kind != .group)) {
                    if (call.callee.composition) |composition| {
                        try addUserReport(state, callArgumentOrigin(call, index, origin), "InvalidGroupInput", "the operands of '{s}' must all be placements or all be unplaced presentation values", .{compositionSymbol(composition)});
                    } else {
                        try addUserReport(state, callArgumentOrigin(call, index, origin), "InvalidGroupInput", "{s} requires unplaced presentation values; use enclose! for existing placements", .{call.callee.name});
                    }
                    return error.InvalidType;
                }
                children[index] = ty;
            }
        }
        const group_type = try (Type{ .kind = .group }).withArguments(allocator, if (selection) &.{} else children);
        if (!placed) return infoFromType(group_type);
        if (state) |owner| if (options.validate_contracts) if (call.callee.call_id) |id| {
            if (!owner.displays.adoptions.contains(id)) {
                var owned = try group_type.clone(owner.allocator);
                errdefer owned.deinit(owner.allocator);
                try owner.displays.adoptions.put(id, owned);
            }
        };
        return infoFromType(try Type.placedOf(allocator, group_type));
    }
    for (argument_infos, 0..) |actual, index| {
        if (isPrimitiveFunctionArgument(descriptor, index)) continue;
        if (descriptor.op == .draw_when and index == 0) continue;
        if (sema.primitiveArgType(descriptor, index)) |expected| {
            try ensureType(state, allocator, actual, expected, origin);
        }
    }
    if (descriptor.result_policy == .placement) {
        const input = argument_infos[descriptor.result_arg_index];
        if (input.hole != null) return input;
        if (input.ty.kind != .record and input.ty.kind != .group) {
            try addUserReport(state, origin, "InvalidPlacementInput", "placement requires an unplaced presentation value", .{});
            return error.InvalidType;
        }
        if (input.ty.kind == .group and input.ty.arguments.len == 0) {
            try addUserReport(state, origin, "UnknownGroupShape", "placing a Group value requires its child types; retain a concrete Group<A, B, ...> input type", .{});
            return error.InvalidType;
        }
        if (state != null and options.validate_contracts) {
            try options.context.recordPlacementInput(call.callee.call_id, sema.module_id, input.ty, origin);
        }
        return infoFromType(try Type.placedOf(allocator, input.ty));
    }
    return primitiveResultTypeInfo(allocator, state, call, descriptor, origin, argument_infos);
}

const operators = ast.types.operators;

/// Resolves an operator use against the overload table and records the
/// selected implementation for evaluation and the abstract interpreters.
fn inferOperatorCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    operator: operators.Operator,
    options: InferenceOptions,
) !TypeInfo {
    const count = operators.arity(operator);
    if (call.args.items.len != count) return error.InvalidArity;
    if (options.binding_query != null) if (operators.uniformResult(operator)) |ty| return infoFromType(ty);
    var infos: [2]TypeInfo = undefined;
    var types: [2]Type = undefined;
    for (call.args.items, infos[0..count]) |arg, *info| {
        info.* = try exprInfoWithOptions(allocator, state, sema, env, arg, origin, options);
    }
    for (infos[0..count], types[0..count]) |info, *ty| {
        if (info.hole != null) return info;
        try info.requireValid();
        if (info.ty.kind == .void) {
            try addUserReport(state, origin, "VoidValue", "Void calls do not produce argument values", .{});
            return error.InvalidType;
        }
        ty.* = info.ty;
    }
    switch (operators.resolve(operator, types[0..count])) {
        .overload => |overload| {
            if (state) |owner| if (call.callee.call_id) |id| {
                try owner.operator_overloads.put(owner.allocator, id, overload.implementation);
            };
            return infoFromType(try operators.resultType(overload, types[0..count]).clone(allocator));
        },
        .rejected => |message| {
            const at = if (call.callee.span) |span| origin.withSpan(span) else origin;
            try addUserReport(state, at, "InvalidConstraint", "{s}", .{message});
            return error.InvalidType;
        },
        .mismatched_elements => {
            for (types[0..2]) |ty| _ = try selectionItemType(state, infoFromType(ty), origin);
            const left_label = try typeLabelAlloc(allocator, types[0]);
            defer allocator.free(left_label);
            const right_label = try typeLabelAlloc(allocator, types[1]);
            defer allocator.free(right_label);
            try addUserReport(state, origin, "InvalidSelectionAlgebra", "cannot combine {s} and {s}; selection element types must match", .{ left_label, right_label });
            return error.InvalidType;
        },
        .none => {
            if (operator == .eq or operator == .ne) {
                const left_label = try typeLabelAlloc(allocator, types[0]);
                defer allocator.free(left_label);
                const right_label = try typeLabelAlloc(allocator, types[1]);
                defer allocator.free(right_label);
                const at = if (call.callee.span) |span| origin.withSpan(span) else origin;
                try addUserReport(state, at, "TypeMismatch", "'{s}' cannot compare {s} and {s}: {s}", .{ operator.symbol(), left_label, right_label, operators.incomparableReason(types[0], types[1]) });
                return error.InvalidType;
            }
            // Explain the operands against the operator's primary overload.
            const primary = operators.primary(operator);
            for (infos[0..count], primary.operands) |info, operand| try ensureType(state, allocator, info, operand.expected(), origin);
            const left_label = try typeLabelAlloc(allocator, types[0]);
            defer allocator.free(left_label);
            const right_label = try typeLabelAlloc(allocator, types[count - 1]);
            defer allocator.free(right_label);
            try addUserReport(state, origin, "TypeMismatch", "operator '{s}' does not accept {s} and {s}", .{ operator.symbol(), left_label, right_label });
            return error.InvalidType;
        },
    }
}

/// The composition operator a group construction was written with.
fn compositionSymbol(composition: ast.GroupComposition) []const u8 {
    return switch (composition) {
        .horizontal => "||",
        .vertical => "//",
        .equal_horizontal => "|=|",
        .equal_vertical => "/=/",
        .overlay => "group",
    };
}

fn isPrimitiveFunctionArgument(descriptor: registry.PrimitiveDescriptor, index: usize) bool {
    const callback = descriptor.callback orelse return false;
    return index == callback.function_arg_index;
}

fn primitiveResultTypeInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    call: ast.CallExpr,
    descriptor: registry.PrimitiveDescriptor,
    origin: core.SourceOrigin,
    argument_infos: []const TypeInfo,
) !TypeInfo {
    if (descriptor.callback) |callback| {
        const selection_info = if (call.args.items.len > 0)
            argument_infos[0]
        else
            infoFromType(Type.selection(.any));
        if (call.args.items.len > callback.function_arg_index) {
            try validateCallbackShape(
                allocator,
                state,
                call,
                origin,
                descriptor,
                callback.function_arg_index,
                selection_info,
                callback.supplied_arg_count,
                callback.expected_result_type,
                argument_infos,
            );
        }
    }

    switch (descriptor.result_policy) {
        .first_selection_item => {
            if (call.args.items.len == 0) return error.InvalidArity;
            const selection_info = argument_infos[0];
            if (selection_info.hole != null) return selection_info;
            return infoFromType(try selectionItemType(state, selection_info, origin));
        },
        .first_arg, .argument_type => {
            if (call.args.items.len <= descriptor.result_arg_index) return error.InvalidArity;
            const result = argument_infos[descriptor.result_arg_index];
            if (descriptor.result_policy == .argument_type and result.hole == null) return infoFromType(result.ty);
            return result;
        },
        .typed_search => return try inferSelectCallInfo(allocator, state, call, origin, argument_infos),
        .singleton_selection => {
            const input = argument_infos[0];
            if (input.hole != null) return input;
            try semantic_types.ensurePlaced(state, allocator, input, callArgumentOrigin(call, 0, origin));
            return infoFromType(try Type.selectionOf(allocator, input.ty));
        },
        .declared => {},
        .placement => unreachable,
    }

    return infoFromType(registry.primitiveResultType(descriptor) orelse return error.InvalidType);
}

fn selectionItemType(state: ?*core.DocumentState, info: TypeInfo, origin: core.SourceOrigin) !Type {
    return switch (info.ty.selectionItem().kind) {
        .page => Type.page,
        .placed => info.ty.selectionItem(),
        else => {
            try addUserReport(state, origin, "UnknownSelectionItemType", "this operation requires a Selection of pages or placements; specify the element type in the Selection annotation", .{});
            return error.InvalidType;
        },
    };
}

fn validateCallbackShape(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    descriptor: registry.PrimitiveDescriptor,
    function_arg_index: usize,
    selection_info: TypeInfo,
    supplied_arg_count: usize,
    expected_result_type: ?Type,
    argument_infos: []const TypeInfo,
) !void {
    if (call.args.items.len <= function_arg_index) return;
    const callback_info = argument_infos[function_arg_index];
    if (callback_info.hole != null) return;
    if (selection_info.hole != null) return;
    if (callback_info.ty.kind != .function or callback_info.ty.fn_result == null) {
        try addUserReport(state, origin, "InvalidCallback", "callback must have a function type", .{});
        return error.InvalidType;
    }
    // Callbacks receive only what the primitive supplies; other values
    // reach them through the closure.
    if (supplied_arg_count != callback_info.ty.fn_params.len) {
        try addUserReport(state, origin, "InvalidCallback", "callback receives {d} arguments here, but its function type has {d}; capture other values in a lambda", .{
            supplied_arg_count,
            callback_info.ty.fn_params.len,
        });
        return error.InvalidArity;
    }
    if (supplied_arg_count == 1) {
        const item_type = try selectionItemType(state, selection_info, origin);
        try ensureType(state, allocator, infoFromType(item_type), callback_info.ty.fn_params[0], origin);
    } else if (supplied_arg_count == 2) {
        const item_type = try selectionItemType(state, selection_info, origin);
        switch (descriptor.op) {
            .fold => {
                try ensureType(state, allocator, argument_infos[1], callback_info.ty.fn_params[0], origin);
                try ensureType(state, allocator, infoFromType(callback_info.ty.fn_result.?.*), argument_infos[1].ty, origin);
                try ensureType(state, allocator, infoFromType(item_type), callback_info.ty.fn_params[1], origin);
            },
            .foreach_indexed => {
                try ensureType(state, allocator, infoFromType(item_type), callback_info.ty.fn_params[0], origin);
                try ensureType(state, allocator, infoFromType(Type.number), callback_info.ty.fn_params[1], origin);
            },
            else => {},
        }
    }
    // These primitives discard callback results; only `~` registers a
    // `Constraints` value, so a callback that builds one has no effect.
    switch (descriptor.op) {
        .foreach, .foreach_indexed => if (callback_info.ty.fn_result.?.kind == .constraints) {
            try addUserReport(state, origin, "UnregisteredConstraint", "'{s}' discards its callback results, so these relations are never registered; register them with '~' in a Void callback", .{descriptor.name});
            return error.InvalidType;
        },
        else => {},
    }
    if (expected_result_type) |result_type| {
        if (descriptor.op == .draw_when and callback_info.ty.fn_result.?.kind != .boolean) {
            const actual = try typeLabelAlloc(allocator, callback_info.ty.fn_result.?.*);
            defer allocator.free(actual);
            try addUserReport(state, if (call.callee.span) |span| origin.withSpan(span) else origin, "DrawingConditionTypeMismatch", "show requires a Bool condition, but this expression has type '{s}'", .{actual});
            return error.DrawingConditionTypeMismatch;
        }
        try ensureType(state, allocator, infoFromType(callback_info.ty.fn_result.?.*), result_type, origin);
    }
}

fn inferSelectCallInfo(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    call: ast.CallExpr,
    origin: core.SourceOrigin,
    argument_infos: []const TypeInfo,
) !TypeInfo {
    if (call.type_args.items.len == 0) {
        try addUserReport(state, origin, "MissingTypeArguments", "select<T>(scope) requires an explicit input type", .{});
        return error.InvalidType;
    }
    const input = call.type_args.items[0];
    if (input.kind != .record and input.kind != .group) {
        try addUserReport(state, origin, "InvalidSelectionType", "select<T> requires an ordinary input type", .{});
        return error.InvalidType;
    }
    const scope = argument_infos[0];
    if (scope.hole != null) return scope;
    switch (scope.ty.kind) {
        .document, .page, .placed => {},
        else => {
            try addUserReport(state, origin, "InvalidSelectionScope", "select<T> requires a Document, Page, or placement scope", .{});
            return error.InvalidType;
        },
    }
    var item = try Type.placedOf(allocator, input);
    defer item.deinit(allocator);
    return infoFromType(try Type.selectionOf(allocator, item));
}

fn fieldTypeForTarget(sema: *const SemanticEnv, target_info: TypeInfo, key: []const u8) ?Type {
    if (target_info.ty.kind == .document or target_info.ty.kind == .page or target_info.ty.kind == .scope) {
        const field = sema.settingsField(key) orelse return null;
        return field.value_type;
    }
    return null;
}

fn validateExpectedFieldValueAtSpan(
    state: *core.DocumentState,
    expected: Type,
    key: []const u8,
    value_info: TypeInfo,
    origin: core.SourceOrigin,
    span: ?ast.Span,
) !void {
    switch (semantic_types.assignability(value_info, expected)) {
        .assignable => return,
        .blocked_by_hole => return,
        .mismatch => {},
    }
    {
        const expected_label = try expected.formatAlloc(state.allocator);
        defer state.allocator.free(expected_label);
        const actual_label = try typeInfoLabelAlloc(state.allocator, value_info);
        defer state.allocator.free(actual_label);
        try addUserReportAtSpan(
            state,
            origin,
            span,
            "InvalidFieldValue",
            "field '{s}' expects {s}, got {s}",
            .{ key, expected_label, actual_label },
        );
        return error.InvalidType;
    }
}

pub fn validatePropertySetStatement(
    context: *Context,
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    target: ast.Expr,
    path: []const ast.RecordPathSegment,
    value: ast.Expr,
    origin: core.SourceOrigin,
) !void {
    const options = InferenceOptions{ .context = context };
    if (path.len == 0) return;
    var receiver = target;
    while (receiver == .member) {
        if (receiver.member.optional) {
            try addUserReport(state, origin, "InvalidProperty", "optional member access cannot be an assignment target", .{});
            return error.InvalidType;
        }
        receiver = receiver.member.target.*;
    }
    const object_info = try exprInfoWithOptions(allocator, state, sema, env, target, origin, options);
    if (object_info.hole != null) return;
    const value_info = try exprInfoWithOptions(allocator, state, sema, env, value, origin, options);
    if (!isPropertyTarget(object_info)) {
        try validateMemberTargetPropertySetPath(allocator, state, sema, object_info, path, value_info, origin);
        return;
    }
    try validatePropertySetPath(allocator, state, sema, object_info, path, value_info, origin);
}

fn validatePropertySetPath(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    target_info: TypeInfo,
    path: []const ast.RecordPathSegment,
    value_info: TypeInfo,
    origin: core.SourceOrigin,
) !void {
    if (path.len == 0) return;
    if (value_info.hole == null and !try semantic_types.isPropertyStorable(allocator, sema, value_info.ty)) {
        try addUserReport(state, origin, "InvalidProperty", "properties cannot contain functions or unconstrained Any values", .{});
        return error.InvalidType;
    }
    if (state) |sink| {
        const first = path[0];
        if (fieldTypeForTarget(sema, target_info, first.name)) |field| {
            if (path.len == 1) {
                try validateExpectedFieldValueAtSpan(sink, field, first.name, value_info, origin, first.span);
                return;
            }
            try validateNestedPropertySetPath(allocator, sink, sema, path, field, value_info, origin);
            return;
        }
        try addUserReportAtSpan(state, origin, first.span, "UnknownField", "unknown field: {s}", .{first.name});
        return error.InvalidType;
    }
}

fn validateMemberTargetPropertySetPath(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    sema: *const SemanticEnv,
    object_info: TypeInfo,
    path: []const ast.RecordPathSegment,
    value_info: TypeInfo,
    origin: core.SourceOrigin,
) !void {
    var current_info = object_info;
    for (path, 0..) |segment, index| {
        if (current_info.hole != null) return;
        if (isPropertyTarget(current_info)) {
            try validatePropertySetPath(allocator, state, sema, current_info, path[index..], value_info, origin);
            return;
        }
        if (segment.name_hole != null) return;
        const owner_type = current_info.ty;
        current_info = try inferMemberInfoFromTargetInfo(allocator, state, sema, current_info, segment.name, segment.span, origin);
        if (index == path.len - 1 and owner_type.kind == .placed and current_info.hole == null) {
            try addUserReportAtSpan(state, origin, segment.span, "ImmutablePlacement", "placement member '{s}' is read-only", .{segment.name});
            return error.InvalidType;
        }
        if (index == path.len - 1 and (owner_type.kind == .record or owner_type.kind == .group) and current_info.hole == null) {
            try addUserReportAtSpan(state, origin, segment.span, "ImmutableValue", "field '{s}' belongs to an immutable value; use with to construct an updated value", .{segment.name});
            return error.InvalidType;
        }
    }
    if (current_info.hole != null) return;
    const actual_label = try typeInfoLabelAlloc(allocator, current_info);
    defer allocator.free(actual_label);
    try addUserReportAtSpan(state, origin, path[path.len - 1].span, "InvalidProperty", "assignment target must be a writable Document or Page property; got {s}", .{actual_label});
    return error.InvalidType;
}

fn validateNestedPropertySetPath(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    path: []const ast.RecordPathSegment,
    root_type: Type,
    value_info: TypeInfo,
    origin: core.SourceOrigin,
) !void {
    if (root_type.kind != .record) {
        const path_text = try ast.formatRecordPath(allocator, path[0..1]);
        defer allocator.free(path_text);
        const label = try typeLabelAlloc(allocator, root_type);
        defer allocator.free(label);
        try addUserReportAtSpan(state, origin, path[0].span, "InvalidValueUpdatePath", "field '{s}' has type {s}, which has no fields", .{ path_text, label });
        return error.InvalidType;
    }
    _ = root_type.nominalId() orelse {
        try addUserReportAtSpan(state, origin, path[0].span, "InvalidValueUpdatePath", "the updated value has a record type without a resolved declaration", .{});
        return error.InvalidType;
    };
    var current_type = try root_type.clone(allocator);
    defer current_type.deinit(allocator);
    for (path[1..], 1..) |segment, index| {
        if (segment.name_hole != null) return;
        var field_type = (try sema.recordFieldType(allocator, current_type, segment.name)) orelse {
            try addUserReportAtSpan(state, origin, segment.span, "UnknownField", "type '{s}' has no field '{s}'", .{ current_type.type_name.?, segment.name });
            return error.InvalidType;
        };
        defer field_type.deinit(allocator);
        if (index + 1 == path.len) {
            const path_text = try ast.formatRecordPath(allocator, path[0 .. index + 1]);
            defer allocator.free(path_text);
            try validateExpectedFieldValueAtSpan(state, field_type, path_text, value_info, origin, segment.span);
            return;
        }
        if (field_type.kind != .record) {
            const path_text = try ast.formatRecordPath(allocator, path[0 .. index + 1]);
            defer allocator.free(path_text);
            const label = try typeLabelAlloc(allocator, field_type);
            defer allocator.free(label);
            try addUserReportAtSpan(state, origin, segment.span, "InvalidValueUpdatePath", "field '{s}' has type {s}, which has no fields", .{ path_text, label });
            return error.InvalidType;
        }
        const next_type = try field_type.clone(allocator);
        current_type.deinit(allocator);
        current_type = next_type;
    }
}
