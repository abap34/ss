const std = @import("std");
const core = @import("core");
const ast = @import("ast");

const checker = @import("check.zig");
const semantic_env = @import("../language/env.zig");
const semantic_types = @import("types.zig");
const type_defs = @import("../language/type_defs.zig");
const language_names = @import("../language/names.zig");
const kernel = @import("../language/kernel.zig");
const registry = @import("../language/registry.zig");
const visibility = @import("../modules/visibility.zig");

const SemanticEnv = semantic_env.SemanticEnv;
const TypeEnv = semantic_types.TypeEnv;
const continueAfterDiagnostic = checker.continueAfterDiagnostic;

fn appendFunctionDeclarations(
    functions: *core.FunctionMap,
    program: ast.Module,
    module_id: core.SourceModuleId,
) !void {
    for (program.functions.items) |func| {
        try functions.put(core.functionDeclarationKey(module_id, func), func);
    }
}

fn appendConstDeclarations(
    constants: *core.ConstMap,
    program: ast.Module,
    module_id: core.SourceModuleId,
) !void {
    for (program.constants.items) |constant_decl| {
        try constants.put(core.constKey(module_id, constant_decl.name), constant_decl);
    }
}

/// Static rules of imports in each module:
///
/// - a module whose specification has an `internal` segment is imported
///   only from its own package;
/// - a selected name must be exported by the imported module;
/// - aliases are distinct, and they share the qualifier namespace `q::x`
///   with the module's page names (`&page::binding`);
/// - an imported module binds names only: it may not contain page or
///   document blocks, which compose the document through `include`.
pub fn checkImports(state: *core.DocumentState, sema: *const SemanticEnv) !void {
    var invalid = false;
    const packages = try modulePackages(state);
    defer state.allocator.free(packages);
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        for (module.syntax.imports.items, 0..) |import_decl, index| {
            if (try checkInternalImport(state, module, packages[@intCast(module_id)] orelse .project, import_decl)) {
                invalid = true;
                continue;
            }
            const imported_id = if (index < module.resolved_import_ids.items.len) module.resolved_import_ids.items[index] else null;
            for (import_decl.mode.selected) |item| {
                if (imported_id) |id| if (sema.hasModuleExport(id, item.name)) continue;
                const origin = core.SourceOrigin.at(module.originPath(), item.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "UnknownImportedName", .message = try std.fmt.allocPrint(state.allocator, "module '{s}' does not export '{s}'", .{ import_decl.spec, item.name }) },
                });
                invalid = true;
            }
            if (try checkImportAlias(state, module, index)) invalid = true;
            if (imported_id) |id| if (state.moduleById(id)) |imported| {
                if (try checkImportedBlocks(state, module, import_decl, imported)) invalid = true;
            };
        }
    }
    if (invalid) return error.DiagnosticsFailed;
}

/// The package of each module, indexed by module id. A `std:` or `pkg:`
/// specification names its package, and a standard-library source file opened
/// directly belongs to the standard library; a module imported by a relative
/// path belongs to the package of its importer; the rest belong to the project.
fn modulePackages(state: *const core.DocumentState) ![]?visibility.Package {
    const packages = try state.allocator.alloc(?visibility.Package, state.modules.entries.items.len);
    @memset(packages, null);
    // The load order lists imports before their importers.
    var position = state.modules.order.items.len;
    while (position > 0) {
        position -= 1;
        const module_id = state.modules.order.items[position];
        const module = state.moduleById(module_id) orelse continue;
        const index: usize = @intCast(module_id);
        if (index >= packages.len) continue;
        const standard_source = if (module.path) |path| visibility.isStandardSource(path) else false;
        const package: visibility.Package = visibility.specPackage(module.spec) orelse
            if (standard_source) .standard else packages[index] orelse .project;
        packages[index] = package;
        for (module.syntax.imports.items, 0..) |import_decl, import_index| {
            if (visibility.specPackage(import_decl.spec) != null) continue;
            if (import_index >= module.resolved_import_ids.items.len) continue;
            const imported: usize = @intCast(module.resolved_import_ids.items[import_index]);
            if (imported < packages.len and packages[imported] == null) packages[imported] = package;
        }
    }
    return packages;
}

/// A module with an `internal` path segment is importable only from its own
/// package; others import the public modules that re-export it.
fn checkInternalImport(state: *core.DocumentState, module: *const core.SourceModule, importer: visibility.Package, import_decl: ast.ImportDecl) !bool {
    if (!visibility.isInternal(import_decl.spec)) return false;
    const owner = visibility.specPackage(import_decl.spec).?;
    if (owner.eql(importer)) return false;
    try state.addValidationDiagnostic(.@"error", null, null, core.SourceOrigin.at(module.originPath(), import_decl.spec_span), .{
        .user_report = .{ .code = "InternalModuleImport", .message = try internalImportMessage(state.allocator, import_decl, owner) },
    });
    return true;
}

fn internalImportMessage(allocator: std.mem.Allocator, import_decl: ast.ImportDecl, owner: visibility.Package) ![]u8 {
    const spec = import_decl.spec;
    switch (owner) {
        .package => |name| return std.fmt.allocPrint(allocator, "module '{s}' is internal to package '{s}'; import a public module of the package instead", .{ spec, name }),
        .project => unreachable,
        .standard => {},
    }
    if (std.mem.eql(u8, spec, kernel.module_spec)) if (import_decl.mode.selected.len != 0) {
        const name = import_decl.mode.selected[0].name;
        if (registry.lookupPrimitiveCall(name)) |descriptor| {
            if (!kernel.isPublic(descriptor.op))
                return std.fmt.allocPrint(allocator, "module '{s}' is internal to the standard library; place values with place!(value, target = page) from std:layout instead", .{spec});
            if (kernel.facade(descriptor.op)) |facade|
                return std.fmt.allocPrint(allocator, "module '{s}' is internal to the standard library; import {s} as {{ {s} }} instead", .{ spec, facade, name });
            return std.fmt.allocPrint(allocator, "module '{s}' is internal to the standard library; '{s}' is available without an import", .{ spec, name });
        }
    };
    return std.fmt.allocPrint(allocator, "module '{s}' is internal to the standard library; import a public std: module instead", .{spec});
}

fn checkImportAlias(state: *core.DocumentState, module: *const core.SourceModule, index: usize) !bool {
    const import_decl = module.syntax.imports.items[index];
    const alias = import_decl.mode.alias orelse return false;
    const origin = core.SourceOrigin.at(module.originPath(), import_decl.alias_span orelse import_decl.span);
    for (module.syntax.imports.items[0..index]) |previous| {
        const other = previous.mode.alias orelse continue;
        if (!std.mem.eql(u8, alias, other)) continue;
        try state.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{ .code = "DuplicateImportAlias", .message = try std.fmt.allocPrint(state.allocator, "import alias '{s}' is already used by 'import {s}'; choose another alias", .{ alias, previous.spec }) },
        });
        return true;
    }
    for (module.syntax.pages.items) |page| {
        const name = page.source_name orelse page.name;
        if (language_names.isAnonymousPageName(name) or !std.mem.eql(u8, alias, name)) continue;
        try state.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{ .code = "QualifierConflict", .message = try std.fmt.allocPrint(state.allocator, "import alias '{s}' conflicts with page '{s}'; aliases and page names share the qualifier namespace of '::'", .{ alias, name }) },
        });
        return true;
    }
    return false;
}

fn checkImportedBlocks(state: *core.DocumentState, module: *const core.SourceModule, import_decl: ast.ImportDecl, imported: *const core.SourceModule) !bool {
    if (imported.syntax.pages.items.len == 0 and imported.syntax.document_blocks.items.len == 0 and imported.syntax.document_statements.items.len == 0) return false;
    const origin = core.SourceOrigin.at(module.originPath(), import_decl.spec_span);
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{ .code = "PageBlockInImportedModule", .message = try std.fmt.allocPrint(state.allocator, "module '{s}' contains page or document blocks; an import binds names only, so use 'include \"{s}\"' to compose its pages", .{ import_decl.spec, import_decl.spec }) },
    });
    return true;
}

pub fn checkTypeDeclarations(allocator: std.mem.Allocator, state: *core.DocumentState) !void {
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        const origin_path = module.originPath();
        var names = std.StringHashMap([]const u8).init(allocator);
        defer names.deinit();

        for (module.syntax.functions.items) |func| {
            try checkTypeParameterNames(state, origin_path, func.type_params.items);
        }

        for (module.syntax.types.items) |type_decl| {
            try checkTypeParameterNames(state, origin_path, type_decl.type_params.items);
            if (isBuiltinTypeName(type_decl.name)) {
                const origin = core.SourceOrigin.at(origin_path, type_decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateType", .message = try std.fmt.allocPrint(state.allocator, "type '{s}' conflicts with a built-in type", .{type_decl.name}) },
                });
                return error.UnknownType;
            }
            if (names.get(type_decl.name)) |existing_kind| {
                const origin = core.SourceOrigin.at(origin_path, type_decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateType", .message = try std.fmt.allocPrint(state.allocator, "{s} type '{s}' is already defined in this module", .{ existing_kind, type_decl.name }) },
                });
                return error.UnknownType;
            }
            try names.put(type_decl.name, "record");
        }

        for (module.syntax.enums.items) |decl| {
            if (isBuiltinTypeName(decl.name)) {
                const origin = core.SourceOrigin.at(origin_path, decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateType", .message = try std.fmt.allocPrint(state.allocator, "type '{s}' conflicts with a built-in type", .{decl.name}) },
                });
                return error.UnknownType;
            }
            if (names.get(decl.name)) |existing_kind| {
                const origin = core.SourceOrigin.at(origin_path, decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateType", .message = try std.fmt.allocPrint(state.allocator, "{s} type '{s}' is already defined in this module", .{ existing_kind, decl.name }) },
                });
                return error.UnknownType;
            }
            try names.put(decl.name, "enum");
            if (try type_defs.duplicateEnumCase(allocator, decl.cases.items)) |case_name| {
                const origin = core.SourceOrigin.at(origin_path, decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateEnumCase", .message = try std.fmt.allocPrint(state.allocator, "enum '{s}' already has case '{s}'", .{ decl.name, case_name }) },
                });
                return error.UnknownType;
            }
        }
    }
}

const isBuiltinTypeName = semantic_env.isBuiltinTypeName;

fn checkTypeParameterNames(state: *core.DocumentState, origin_path: []const u8, parameters: []const ast.TypeParameter) !void {
    for (parameters) |parameter| {
        if (!isBuiltinTypeName(parameter.name)) continue;
        try state.addValidationDiagnostic(.@"error", null, null, core.SourceOrigin.at(origin_path, parameter.span), .{
            .user_report = .{
                .code = "InvalidTypeParameter",
                .message = try std.fmt.allocPrint(state.allocator, "type parameter '{s}' conflicts with a built-in type", .{parameter.name}),
            },
        });
        return error.InvalidTypeParameter;
    }
}

pub fn checkTypeAnnotations(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
) !void {
    var had_diagnostics = false;
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        const origin_path = module.originPath();

        for (module.syntax.types.items) |type_decl| {
            for (type_decl.fields.items) |field| {
                const diagnostic_count = state.diagnostics.entries.items.len;
                checkFieldTypeAnnotation(allocator, state, sema, module_id, origin_path, field) catch |err| {
                    try checker.continueAfterDiagnostic(state, diagnostic_count, err);
                    had_diagnostics = true;
                };
            }
        }

        for (module.syntax.functions.items) |func| {
            const diagnostic_count = state.diagnostics.entries.items.len;
            checkFunctionTypeAnnotations(allocator, state, sema, module_id, origin_path, func) catch |err| {
                try continueAfterDiagnostic(state, diagnostic_count, err);
                had_diagnostics = true;
            };
        }

        for (module.syntax.constants.items) |constant_decl| {
            const origin = core.SourceOrigin.at(origin_path, constant_decl.span);

            const type_diagnostic_count = state.diagnostics.entries.items.len;
            checkTypeAnnotation(state, sema, module_id, constant_decl.value_type, origin) catch |err| {
                try continueAfterDiagnostic(state, type_diagnostic_count, err);
                had_diagnostics = true;
            };
            const expr_diagnostic_count = state.diagnostics.entries.items.len;
            checkExprTypeAnnotations(allocator, state, sema, module_id, origin_path, constant_decl.value) catch |err| {
                try continueAfterDiagnostic(state, expr_diagnostic_count, err);
                had_diagnostics = true;
            };
        }

        for (module.syntax.document_statements.items) |stmt| {
            const diagnostic_count = state.diagnostics.entries.items.len;
            checkStatementTypeAnnotations(allocator, state, sema, module_id, origin_path, stmt) catch |err| {
                try continueAfterDiagnostic(state, diagnostic_count, err);
                had_diagnostics = true;
            };
        }
        for (module.syntax.pages.items) |page| {
            for (page.statements.items) |stmt| {
                const diagnostic_count = state.diagnostics.entries.items.len;
                checkStatementTypeAnnotations(allocator, state, sema, module_id, origin_path, stmt) catch |err| {
                    try continueAfterDiagnostic(state, diagnostic_count, err);
                    had_diagnostics = true;
                };
            }
        }
    }
    if (had_diagnostics) return error.DiagnosticsFailed;
}

pub fn checkFunctionTypeAnnotations(allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv, module_id: core.SourceModuleId, origin_path: []const u8, func: ast.FunctionDecl) !void {
    var had_diagnostics = false;
    const origin = core.SourceOrigin.at(origin_path, func.span);

    for (func.params.items) |param| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkTypeAnnotation(state, sema, module_id, param.ty, origin) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
        if (param.default_value) |default_value| {
            const expr_diagnostic_count = state.diagnostics.entries.items.len;
            checkExprTypeAnnotations(allocator, state, sema, module_id, origin_path, default_value.*) catch |err| {
                try continueAfterDiagnostic(state, expr_diagnostic_count, err);
                had_diagnostics = true;
            };
        }
    }
    const result_diagnostic_count = state.diagnostics.entries.items.len;
    checkResultTypeAnnotation(state, sema, module_id, func.result_type, origin) catch |err| {
        try continueAfterDiagnostic(state, result_diagnostic_count, err);
        had_diagnostics = true;
    };
    for (func.statements.items) |stmt| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkStatementTypeAnnotations(allocator, state, sema, module_id, origin_path, stmt) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
    }
    if (had_diagnostics) return error.DiagnosticsFailed;
}

pub fn checkFieldTypeAnnotation(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    module_id: core.SourceModuleId,
    origin_path: []const u8,
    field: ast.FieldDecl,
) !void {
    const origin = core.SourceOrigin.at(origin_path, field.span);

    var had_diagnostics = false;
    const type_diagnostic_count = state.diagnostics.entries.items.len;
    checkTypeAnnotation(state, sema, module_id, field.value_type, origin) catch |err| {
        try continueAfterDiagnostic(state, type_diagnostic_count, err);
        had_diagnostics = true;
    };
    if (field.default_value) |default_value| {
        const expr_diagnostic_count = state.diagnostics.entries.items.len;
        checkExprTypeAnnotations(allocator, state, sema, module_id, origin_path, default_value.*) catch |err| {
            try continueAfterDiagnostic(state, expr_diagnostic_count, err);
            had_diagnostics = true;
        };
    }
    if (had_diagnostics) return error.DiagnosticsFailed;
}

pub fn resolveTypeReferences(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
) !void {
    for (state.modules.entries.items) |*module| {
        try resolveModuleTypeReferences(allocator, &module.syntax, module.id, sema);
    }
}

fn resolveModuleTypeReferences(
    allocator: std.mem.Allocator,
    program: *ast.Module,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    for (program.types.items) |*type_decl| {
        const scoped_sema = sema.forTypeParameters(module_id, type_decl.type_params.items, type_decl.span.start);
        for (type_decl.fields.items) |*field| {
            try resolveTypeReference(&field.value_type, module_id, &scoped_sema);
            if (field.default_value) |default_value| try resolveExprTypeReferences(allocator, default_value, module_id, &scoped_sema);
        }
    }
    for (program.functions.items) |*func| {
        try resolveFunctionTypeReferences(allocator, func, module_id, sema);
    }
    for (program.constants.items) |*constant_decl| {
        try resolveTypeReference(&constant_decl.value_type, module_id, sema);
        try resolveExprTypeReferences(allocator, &constant_decl.value, module_id, sema);
    }
    for (program.document_statements.items) |*stmt| {
        try resolveStatementTypeReferences(allocator, stmt, module_id, sema);
    }
    for (program.pages.items) |*page| {
        for (page.statements.items) |*stmt| {
            try resolveStatementTypeReferences(allocator, stmt, module_id, sema);
        }
    }
}

fn resolveFunctionTypeReferences(
    allocator: std.mem.Allocator,
    func: *ast.FunctionDecl,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    const scoped_sema = sema.forTypeParameters(module_id, func.type_params.items, func.span.start);
    for (func.params.items) |*param| {
        try resolveParamTypeReference(param, module_id, &scoped_sema);
        if (param.default_value) |default_value| try resolveExprTypeReferences(allocator, default_value, module_id, &scoped_sema);
    }
    try resolveTypeReference(&func.result_type, module_id, &scoped_sema);
    for (func.statements.items) |*stmt| {
        try resolveStatementTypeReferences(allocator, stmt, module_id, &scoped_sema);
    }
}

fn resolveStatementTypeReferences(
    allocator: std.mem.Allocator,
    stmt: *ast.Statement,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    if (stmt.kind == .let_binding) {
        if (stmt.kind.let_binding.type_annotation) |*annotation| try resolveTypeReference(annotation, module_id, sema);
    }
    var exprs = stmt.exprsMut();
    while (exprs.next()) |expr| try resolveExprTypeReferences(allocator, expr, module_id, sema);
    var blocks = stmt.blocksMut();
    while (blocks.next()) |block| for (block) |*nested| try resolveStatementTypeReferences(allocator, nested, module_id, sema);
}

fn resolveExprTypeReferences(
    allocator: std.mem.Allocator,
    expr: *ast.Expr,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    try expr.walkMut(&TypeReferences{ .allocator = allocator, .module_id = module_id, .sema = sema });
}

const TypeReferences = struct {
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,

    pub fn enter(self: *const TypeReferences, expr: *ast.Expr) !bool {
        switch (expr.*) {
            .call => |*call| for (call.type_args.items) |*argument| try resolveTypeReference(argument, self.module_id, self.sema),
            .lambda => |*lambda| for (lambda.params.items) |*param| try resolveParamTypeReference(param, self.module_id, self.sema),
            .record => |*record| {
                for (record.type_args.items) |*argument| try resolveTypeReference(argument, self.module_id, self.sema);
                try resolveRecordTypeName(self.allocator, self.module_id, self.sema, record);
            },
            else => {},
        }
        return true;
    }
};

pub fn resolveEnumCaseExpressions(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
) !void {
    for (state.modules.entries.items) |*module| {
        try resolveModuleEnumCaseExpressions(allocator, module.id, sema, &module.syntax);
    }
}

fn resolveModuleEnumCaseExpressions(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    program: *ast.Module,
) !void {
    for (program.types.items) |*type_decl| {
        try resolveFieldEnumCaseExpressions(allocator, module_id, sema, type_decl.fields.items);
    }
    for (program.functions.items) |*func| {
        try resolveFunctionEnumCases(allocator, module_id, sema, func);
    }
    for (program.constants.items) |*constant_decl| {
        var env = TypeEnv.init(allocator);
        defer env.deinit();
        try resolveExprEnumCases(allocator, module_id, sema, &env, &constant_decl.value);
    }
    {
        var env = TypeEnv.init(allocator);
        defer env.deinit();
        for (program.document_statements.items) |*stmt| {
            try resolveStatementEnumCases(allocator, module_id, sema, &env, stmt);
        }
    }
    for (program.pages.items) |*page| {
        var env = TypeEnv.init(allocator);
        defer env.deinit();
        for (page.statements.items) |*stmt| {
            try resolveStatementEnumCases(allocator, module_id, sema, &env, stmt);
        }
    }
}

fn resolveFieldEnumCaseExpressions(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    fields_list: []ast.FieldDecl,
) !void {
    for (fields_list) |*field| {
        const default_value = field.default_value orelse continue;
        var env = TypeEnv.init(allocator);
        defer env.deinit();
        try resolveExprEnumCases(allocator, module_id, sema, &env, default_value);
    }
}

fn resolveRecordTypeName(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    record: *ast.RecordExpr,
) !void {
    if (record.module_id != null) return;
    const resolved = sema.resolveTypeNameInContext(module_id, record.type_name) orelse return;
    record.module_id = resolved.nominal_module_id;
    const resolved_name = switch (resolved.kind) {
        .record => resolved.type_name orelse return,
        .enum_type => resolved.enum_name orelse return,
        else => return,
    };
    if (std.mem.eql(u8, record.type_name, resolved_name)) return;
    const owned_name = try allocator.dupe(u8, resolved_name);
    allocator.free(record.type_name);
    record.type_name = owned_name;
}

fn resolveFunctionEnumCases(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    func: *ast.FunctionDecl,
) !void {
    var env = TypeEnv.init(allocator);
    defer env.deinit();
    for (func.params.items) |*param| {
        if (param.default_value) |default_value| {
            try resolveExprEnumCases(allocator, module_id, sema, &env, default_value);
        }
        try env.put(param.name, semantic_types.infoFromType(param.ty));
    }
    for (func.statements.items) |*stmt| {
        try resolveStatementEnumCases(allocator, module_id, sema, &env, stmt);
    }
}

fn resolveStatementEnumCases(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    env: *TypeEnv,
    stmt: *ast.Statement,
) !void {
    var exprs = stmt.exprsMut();
    while (exprs.next()) |expr| try resolveExprEnumCases(allocator, module_id, sema, env, expr);
    if (stmt.kind == .let_binding) {
        const binding = stmt.kind.let_binding;
        try env.put(binding.name, semantic_types.infoFromType(binding.type_annotation orelse ast.Type.any));
    }
    // A nested block sees enclosing bindings but not those of its siblings.
    var blocks = stmt.blocksMut();
    while (blocks.next()) |block| {
        var block_env = try env.clone();
        defer block_env.deinit();
        for (block) |*nested| try resolveStatementEnumCases(allocator, module_id, sema, &block_env, nested);
    }
}

fn resolveExprEnumCases(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    env: *TypeEnv,
    expr: *ast.Expr,
) !void {
    switch (expr.*) {
        .lambda => |*lambda| {
            var local_env = try env.clone();
            defer local_env.deinit();
            for (lambda.params.items) |*param| {
                if (param.default_value) |default_value| try resolveExprEnumCases(allocator, module_id, sema, &local_env, default_value);
                try local_env.put(param.name, semantic_types.infoFromType(param.ty));
            }
            return resolveExprEnumCases(allocator, module_id, sema, &local_env, lambda.body);
        },
        .member => |*member| if (try resolveMemberAsEnumCase(allocator, module_id, sema, env, expr, member)) return,
        else => {},
    }
    var children = expr.childrenMut();
    while (children.next()) |child| try resolveExprEnumCases(allocator, module_id, sema, env, child);
}

fn resolveMemberAsEnumCase(
    allocator: std.mem.Allocator,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
    env: *const TypeEnv,
    expr: *ast.Expr,
    member: *ast.MemberExpr,
) !bool {
    if (member.optional) return false;
    switch (member.target.*) {
        .ident => |enum_ident| {
            const enum_name = enum_ident.name;
            if ((try sema.resolveValue(semantic_types.TypeInfo, enum_ident.reference(), env.get(enum_name))) != .unknown) return false;
            const resolved = sema.resolveTypeNameInContext(module_id, enum_name) orelse return false;
            if (resolved.kind != .enum_type) return false;
            const resolved_enum_name = resolved.enum_name orelse return false;
            if (!sema.enumHasCase(resolved.nominalId() orelse return false, member.name)) return false;
            const target = member.target;
            const case_name = member.name;
            const owned_enum_name = try allocator.dupe(u8, resolved_enum_name);
            allocator.destroy(target);
            expr.* = .{ .enum_case = .{
                .enum_name = owned_enum_name,
                .enum_name_span = enum_ident.name_span,
                .module_id = resolved.nominal_module_id,
                .case_name = case_name,
                .case_name_span = member.name_span,
            } };
            allocator.free(enum_name);
            return true;
        },
        else => return false,
    }
}

fn resolveParamTypeReference(
    param: *ast.ParamDecl,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    try resolveTypeReference(&param.ty, module_id, sema);
}

fn resolveTypeReference(
    ty: *ast.Type,
    module_id: core.SourceModuleId,
    sema: *const SemanticEnv,
) !void {
    for (ty.mutableArguments()) |*argument| try resolveTypeReference(argument, module_id, sema);
    switch (ty.kind) {
        .unresolved => if (ty.type_name) |name| {
            if (sema.resolveTypeNameInContext(module_id, name)) |resolved| {
                const type_name_span = ty.type_name_span;
                const arguments = ty.arguments;
                const owns_arguments = ty.owns_arguments;
                ty.* = resolved;
                ty.arguments = arguments;
                ty.owns_arguments = owns_arguments;
                switch (ty.kind) {
                    .record, .parameter => ty.type_name_span = type_name_span,
                    .enum_type => ty.enum_name_span = type_name_span,
                    else => {},
                }
            }
        },
        .function => {
            for (ty.fn_params) |*param| try resolveTypeReference(param, module_id, sema);
            if (ty.fn_result) |result| try resolveTypeReference(result, module_id, sema);
        },
        .optional => if (ty.optional_child) |child| try resolveTypeReference(child, module_id, sema),
        else => {},
    }
}

pub fn rebuildConstDeclarations(state: *core.DocumentState) !void {
    state.constants.declarations.clearRetainingCapacity();
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        try appendConstDeclarations(&state.constants.declarations, module.syntax, module.id);
    }
}

pub fn rebuildFunctionDeclarations(state: *core.DocumentState) !void {
    state.functions.clearRetainingCapacity();
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        try appendFunctionDeclarations(&state.functions, module.syntax, module.id);
    }
}

// Children are checked independently so that one invalid annotation does not
// hide diagnostics in sibling expressions or statements.
fn checkStatementTypeAnnotations(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    module_id: core.SourceModuleId,
    origin_path: []const u8,
    stmt: ast.Statement,
) !void {
    var had_diagnostics = false;
    if (stmt.kind == .let_binding) if (stmt.kind.let_binding.type_annotation) |annotation| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkTypeAnnotation(state, sema, module_id, annotation, core.SourceOrigin.at(origin_path, stmt.span)) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
    };
    var exprs = stmt.exprs();
    while (exprs.next()) |expr| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkExprTypeAnnotations(allocator, state, sema, module_id, origin_path, expr.*) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
    }
    var blocks = stmt.blocks();
    while (blocks.next()) |block| for (block) |nested| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkStatementTypeAnnotations(allocator, state, sema, module_id, origin_path, nested) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
    };
    if (had_diagnostics) return error.DiagnosticsFailed;
}

fn checkExprTypeAnnotations(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    module_id: core.SourceModuleId,
    origin_path: []const u8,
    expr: ast.Expr,
) !void {
    var had_diagnostics = false;
    switch (expr) {
        .call => |call| {
            const origin = core.SourceOrigin{ .path = origin_path, .span = call.callee.span };
            for (call.type_args.items) |argument| try checkTypeAnnotation(state, sema, module_id, argument, origin);
        },
        .lambda => |lambda| {
            const origin = core.SourceOrigin.at(origin_path, lambda.span);
            for (lambda.params.items) |param| {
                const diagnostic_count = state.diagnostics.entries.items.len;
                checkTypeAnnotation(state, sema, module_id, param.ty, origin) catch |err| {
                    try continueAfterDiagnostic(state, diagnostic_count, err);
                    had_diagnostics = true;
                };
            }
        },
        .record => |record| {
            const origin = core.SourceOrigin{ .path = origin_path, .span = record.type_name_span };
            for (record.type_args.items) |argument| try checkTypeAnnotation(state, sema, module_id, argument, origin);
        },
        else => {},
    }
    var children = expr.children();
    while (children.next()) |child| {
        const diagnostic_count = state.diagnostics.entries.items.len;
        checkExprTypeAnnotations(allocator, state, sema, module_id, origin_path, child.*) catch |err| {
            try continueAfterDiagnostic(state, diagnostic_count, err);
            had_diagnostics = true;
        };
    }
    if (had_diagnostics) return error.DiagnosticsFailed;
}

fn checkResultTypeAnnotation(state: *core.DocumentState, sema: *const SemanticEnv, module_id: core.SourceModuleId, ty: ast.Type, origin: core.SourceOrigin) anyerror!void {
    if (ty.kind == .void) return semantic_types.ensureTypeArgumentCount(state, 0, ty.arguments.len, origin);
    try checkTypeAnnotation(state, sema, module_id, ty, origin);
}

fn checkTypeAnnotation(
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    module_id: core.SourceModuleId,
    ty: ast.Type,
    origin: core.SourceOrigin,
) !void {
    if (ty.kind == .void) {
        try state.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{ .code = "InvalidVoidType", .message = try state.allocator.dupe(u8, "Void is only valid as a function result type") },
        });
        return error.InvalidType;
    }
    if (ty.kind == .unresolved) {
        const name = ty.type_name orelse "";
        if (std.mem.indexOf(u8, name, "::") == null and try @import("diagnostics.zig").reportAmbiguousName(state, &sema.forModule(module_id), origin, .type, name)) return error.UnknownType;
        return reportUnknownType(state, origin, name);
    }
    for (ty.arguments) |argument| try checkTypeAnnotation(state, sema, module_id, argument, origin);
    if (ty.kind == .selection or ty.kind == .reference or ty.kind == .placed or ty.kind == .patch) try semantic_types.ensureTypeArgumentCount(state, 1, ty.arguments.len, origin);
    if (ty.kind != .selection and ty.kind != .reference and ty.kind != .placed and ty.kind != .patch and ty.kind != .group and ty.kind != .record) try semantic_types.ensureTypeArgumentCount(state, 0, ty.arguments.len, origin);
    if (ty.kind == .patch and ty.arguments.len == 1) try semantic_types.ensurePatchTarget(state, ty.arguments[0], origin);
    if (ty.kind == .reference and ty.arguments.len == 1) {
        switch (ty.arguments[0].kind) {
            .placed, .parameter, .hole => {},
            else => {
                try state.addValidationDiagnostic(.@"error", null, null, origin, .{ .user_report = .{ .code = "InvalidReferenceType", .message = try state.allocator.dupe(u8, "Ref requires a placement type such as Placed<Text>") } });
                return error.InvalidType;
            },
        }
    }
    if (ty.kind == .enum_type or ty.kind == .color or ty.kind == .none or ty.kind == .hole or ty.kind == .parameter) return;
    if (ty.kind == .optional) {
        if (ty.optional_child) |child| try checkTypeAnnotation(state, sema, module_id, child.*, origin);
        return;
    }
    if (ty.kind == .record) {
        const record_name = ty.type_name orelse return;
        const declaration = sema.record(ty.nominal_module_id, record_name) orelse return reportUnknownType(state, origin, record_name);
        try semantic_types.ensureTypeArgumentCount(state, declaration.decl.type_params.items.len, ty.arguments.len, origin);
    }
    if (ty.kind == .function) {
        var had_diagnostics = false;
        for (ty.fn_params) |param| {
            const diagnostic_count = state.diagnostics.entries.items.len;
            checkTypeAnnotation(state, sema, module_id, param, origin) catch |err| {
                try continueAfterDiagnostic(state, diagnostic_count, err);
                had_diagnostics = true;
            };
        }
        if (ty.fn_result) |result| {
            const diagnostic_count = state.diagnostics.entries.items.len;
            checkResultTypeAnnotation(state, sema, module_id, result.*, origin) catch |err| {
                try continueAfterDiagnostic(state, diagnostic_count, err);
                had_diagnostics = true;
            };
        }
        if (had_diagnostics) return error.DiagnosticsFailed;
    }
}

fn reportUnknownType(state: *core.DocumentState, origin: core.SourceOrigin, type_name: []const u8) !void {
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{ .code = "UnknownType", .message = try std.fmt.allocPrint(state.allocator, "unknown type: {s}", .{type_name}) },
    });
    return error.UnknownType;
}

pub fn checkDuplicateValueDeclarations(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
) !void {
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        var names = std.StringHashMap(void).init(allocator);
        defer names.deinit();
        const origin_path = module.originPath();
        for (module.syntax.functions.items) |func| {
            if (func.isDisplay()) continue;
            if (names.contains(func.name)) {
                const origin = core.SourceOrigin.at(origin_path, func.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateFunction", .message = try std.fmt.allocPrint(state.allocator, "function '{s}' is already defined in this module", .{func.name}) },
                });
                return error.DiagnosticsFailed;
            }
            try names.put(func.name, {});
        }
        for (module.syntax.constants.items) |constant_decl| {
            if (names.contains(constant_decl.name)) {
                const origin = core.SourceOrigin.at(origin_path, constant_decl.span);

                try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                    .user_report = .{ .code = "DuplicateValue", .message = try std.fmt.allocPrint(state.allocator, "value '{s}' is already defined in this module", .{constant_decl.name}) },
                });
                return error.DiagnosticsFailed;
            }
            try names.put(constant_decl.name, {});
        }
    }
}

/// A display belongs to one nominal type and covers its complete type family.
/// Ordinary function lookup never chooses between these declarations by name.
pub fn checkDisplayDeclarations(allocator: std.mem.Allocator, state: *core.DocumentState) !void {
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        var seen = std.StringHashMap(void).init(allocator);
        defer seen.deinit();
        for (module.syntax.functions.items) |function| {
            if (std.mem.eql(u8, function.name, "display!")) {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display defines a type's presentation and cannot have a placing variant");
            }
            if (!function.isDisplay()) continue;
            if (function.params.items.len != 1) {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display requires exactly one Placed<T> parameter");
                continue;
            }
            const parameter = function.params.items[0];
            const input = parameter.ty.placedInput() orelse {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display requires a Placed<T> receiver");
                continue;
            };
            if (parameter.default_value != null or input.kind != .record) {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display requires a user-defined type receiver without a default argument");
                continue;
            }
            const id = input.nominalId() orelse return error.InvalidType;
            if (id.module_id != module_id) {
                try displayError(state, module_id, function, "ForeignDisplayDeclaration", "define display in the module that declares its input type");
            }
            if (input.arguments.len != function.type_params.items.len) {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display must cover all type arguments of its input type without specialization");
            }
            for (input.arguments, 0..) |argument, i| {
                const parameter_id = argument.parameter_id orelse {
                    try displayError(state, module_id, function, "InvalidDisplaySignature", "display type arguments must be distinct type parameters");
                    continue;
                };
                if (argument.kind != .parameter or parameter_id.module_id != module_id or parameter_id.declaration_start != function.span.start) {
                    try displayError(state, module_id, function, "InvalidDisplaySignature", "display type arguments must belong to its own declaration");
                }
                for (input.arguments[0..i]) |previous| {
                    if (ast.Type.eql(previous, argument)) try displayError(state, module_id, function, "InvalidDisplaySignature", "display must cover every input type argument independently");
                }
            }
            if (function.result_type.kind != .record and function.result_type.kind != .group and function.result_type.kind != .parameter) {
                try displayError(state, module_id, function, "InvalidDisplaySignature", "display must return an unplaced presentation value");
            }
            const entry = try seen.getOrPut(id.name);
            if (entry.found_existing) {
                try displayError(state, module_id, function, "DuplicateDisplay", "the input type already has a display declaration in this module");
            }
        }
    }
}

fn displayError(state: *core.DocumentState, module_id: core.SourceModuleId, function: ast.FunctionDecl, code: []const u8, message: []const u8) !void {
    try state.addValidationDiagnostic(.@"error", null, null, state.sourceOrigin(module_id, function.span), .{
        .user_report = .{ .code = code, .message = try state.allocator.dupe(u8, message) },
    });
    return error.DiagnosticsFailed;
}
