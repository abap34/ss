const std = @import("std");
const core = @import("core");
const ast = @import("ast");
const declarations = @import("core").declarations;
const semantic_env = @import("../language/env.zig");
const module_index = @import("module_index.zig");
const interp = @import("interp.zig");
const checker = @import("check.zig");
const display = @import("display.zig");
const fields = @import("fields.zig");
const infer = @import("infer.zig");
const execution = @import("execution.zig");
const semantics = @import("semantics.zig");
const syntax_hole = @import("../syntax/hole.zig");
const utils = @import("utils");
const diagnostic_report = @import("diagnostic").report;
const SemanticEnv = semantic_env.SemanticEnv;

pub const BuildDocumentStateOptions = struct {
    parse_holes: ?syntax_hole.Result = null,
};

pub const AnalysisMode = enum {
    diagnostics_only,
    evaluation,
};

pub fn checkFunctionDefinitions(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    functions: *const core.FunctionMap,
) !void {
    const sema = SemanticEnv.init(state, state.declaration_index, functions);
    var facts = infer.Context.init(allocator);
    defer facts.deinit();
    var outcome = StepOutcome{};
    try outcome.record(checkFunctionDefinitionsWithEnv(&facts, allocator, state, &sema));
    try outcome.record(display.preparePlans(state, &sema, &facts));
    try outcome.finish();
    try interp.checkDeclarations(allocator, state, &sema);
}

/// The outcome of pipeline steps that all run even when an earlier one
/// reported diagnostics, so their diagnostics are reported together: display
/// plans are prepared from the facts of the bodies that checked even when
/// others failed. Any error other than `DiagnosticsFailed` stops at once.
const StepOutcome = struct {
    failed: bool = false,

    fn record(self: *StepOutcome, result: anyerror!void) !void {
        result catch |err| {
            if (err != error.DiagnosticsFailed) return err;
            self.failed = true;
        };
    }

    fn finish(self: StepOutcome) !void {
        if (self.failed) return error.DiagnosticsFailed;
    }
};

fn checkFunctionDefinitionsWithEnv(
    inference_context: *infer.Context,
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
) !void {
    const bodies_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.semantics_function_bodies, bodies_start);
    var had_diagnostics = false;
    var const_it = state.constants.declarations.iterator();
    while (const_it.next()) |entry| {
        try state.checkAnalysisCanceled();
        const module_id = entry.key_ptr.module_id;
        const origin_path = blk: {
            if (state.moduleById(module_id)) |module| break :blk module.originPath();
            break :blk "";
        };
        const module_sema = sema.forModule(module_id);
        const diagnostic_count = state.diagnostics.entries.items.len;
        checker.checkConst(inference_context, allocator, state, &module_sema, origin_path, entry.value_ptr.*) catch |err| {
            try checker.continueAfterDiagnostic(state, diagnostic_count, err);
            try inference_context.invalid_declarations.put(entry.key_ptr.*, {});
            had_diagnostics = true;
        };
    }

    var keys: std.ArrayList(core.FunctionKey) = .empty;
    defer keys.deinit(allocator);
    var it = sema.functions.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.type_params.items.len != 0 or entry.value_ptr.instance_id != null) continue;
        try keys.append(allocator, entry.key_ptr.*);
    }
    for (keys.items) |key| {
        try state.checkAnalysisCanceled();
        const func = sema.functions.get(key).?;
        const module_id = key.module_id;
        const origin_path = blk: {
            if (state.moduleById(module_id)) |module| break :blk module.originPath();
            break :blk "";
        };
        const module_sema = sema.forModule(module_id);
        const diagnostic_count = state.diagnostics.entries.items.len;
        checker.checkFunction(inference_context, allocator, state, &module_sema, origin_path, func) catch |err| {
            try checker.continueAfterDiagnostic(state, diagnostic_count, err);
            try inference_context.invalid_declarations.put(key, {});
            had_diagnostics = true;
        };
    }
    if (had_diagnostics) return error.DiagnosticsFailed;
}

pub fn analyzeDocumentState(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
) !void {
    _ = try analyzeDocumentStateWithMode(allocator, state, .diagnostics_only);
}

pub fn analyzeDocumentStateWithMode(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    mode: AnalysisMode,
) !?execution.ExecutionGraph {
    defer state.diagnostics.deduplicateValidationUserReports(state.allocator);
    var declaration_index: *const declarations.DeclarationIndex = undefined;
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.static_semantics, measure_start);
        declaration_index = try analyzeDocumentStateSemantics(allocator, state);
    }
    const measure_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.execution_graph, measure_start);
    var graph = try execution.ExecutionGraph.build(allocator, state, declaration_index);
    errdefer graph.deinit();
    if (mode == .diagnostics_only) {
        graph.deinit();
        return null;
    }
    try graph.registerPages(state);
    return graph;
}

fn analyzeDocumentStateSemantics(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
) !*const declarations.DeclarationIndex {
    const declaration_index = state.declaration_index;
    const sema = SemanticEnv.init(state, declaration_index, &state.functions);
    // Checking records placement inputs and adoptions in `facts`; display
    // preparation, a separate step, turns them into `state.displays`.
    var facts = infer.Context.init(allocator);
    defer facts.deinit();

    try checkDocumentDeclarations(&facts, allocator, state, &sema);
    var outcome = StepOutcome{};
    try outcome.record(checkDocumentBodies(&facts, allocator, state, &sema));
    try outcome.record(display.preparePlans(state, &sema, &facts));
    try outcome.finish();
    // Effects of overloaded constructors require the checked argument types.
    const call_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.semantics_call_graph, call_start);
    try interp.checkDeclarations(allocator, state, &sema);
    return declaration_index;
}

fn checkDocumentDeclarations(context: *infer.Context, allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv) !void {
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.semantics_types, measure_start);
        try semantics.checkImports(state, sema);
        try semantics.checkTypeDeclarations(allocator, state);
    }
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.semantics_fields, measure_start);
        try semantics.checkDuplicateValueDeclarations(allocator, state);
        try semantics.checkTypeAnnotations(allocator, state, sema);
        try semantics.checkDisplayDeclarations(allocator, state);
        try @import("binding_types.zig").resolve(context, state, sema);
        {
            const type_fields_start = utils.profile.start();
            defer utils.profile.recordAnalysis(.semantics_type_fields, type_fields_start);
            try fields.checkTypeFields(context, allocator, state, sema);
        }
        try checker.checkPageNamesUnique(allocator, state);
    }
}

fn checkDocumentBodies(inference_context: *infer.Context, allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv) !void {
    var had_body_diagnostics = false;
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.semantics_functions, measure_start);
        checkFunctionDefinitionsWithEnv(inference_context, allocator, state, sema) catch |err| {
            if (err != error.DiagnosticsFailed) return err;
            had_body_diagnostics = true;
        };
    }
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.semantics_pages, measure_start);
        for (state.modules.order.items) |module_id| {
            try state.checkAnalysisCanceled();
            const module = state.moduleById(module_id) orelse continue;
            const module_sema = sema.forModule(module_id);
            checker.checkPageStatements(inference_context, allocator, state, &module_sema, module.originPath(), module.syntax) catch |err| {
                if (err != error.DiagnosticsFailed) return err;
                had_body_diagnostics = true;
            };
        }
    }
    if (had_body_diagnostics) return error.DiagnosticsFailed;
}

pub fn buildDocumentState(
    allocator: std.mem.Allocator,
    input_path: []const u8,
    asset_base_path: []const u8,
    project_source: *[]u8,
    project_syntax: *ast.Module,
    index: *module_index.Index,
) !core.DocumentState {
    return buildDocumentStateWithOptions(allocator, input_path, asset_base_path, project_source, project_syntax, index, .{});
}

pub fn buildDocumentStateWithOptions(
    allocator: std.mem.Allocator,
    input_path: []const u8,
    asset_base_path: []const u8,
    project_source: *[]u8,
    project_syntax: *ast.Module,
    index: *module_index.Index,
    options: BuildDocumentStateOptions,
) !core.DocumentState {
    const measure_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.document_state, measure_start);
    const asset_base_dir = try allocator.dupe(u8, asset_base_path);
    var owns_asset_base_dir = true;
    errdefer if (owns_asset_base_dir) allocator.free(asset_base_dir);
    const project_path = try allocator.dupe(u8, input_path);
    var owns_project_path = true;
    errdefer if (owns_project_path) allocator.free(project_path);
    var state = try core.DocumentState.init(allocator, asset_base_dir, project_path, project_source.*, project_syntax.*);
    owns_asset_base_dir = false;
    owns_project_path = false;
    project_source.* = &.{};
    project_syntax.* = ast.Module.init();
    errdefer state.deinit();
    if (index.module_graph.project_spec) |spec| try state.setProjectSpec(spec);
    if (options.parse_holes) |holes| {
        try addParseHoleDiagnostics(&state, holes);
    }

    state.constants.declarations = index.constants;
    index.constants = core.ConstMap.init(allocator);
    state.functions = index.functions;
    index.functions = core.FunctionMap.init(allocator);
    state.modules.order = index.module_graph.module_order;
    index.module_graph.module_order = .empty;
    state.projectModuleMutable().implicit_import_ids = index.module_graph.project_implicit_import_ids;
    index.module_graph.project_implicit_import_ids = .empty;
    state.projectModuleMutable().resolved_import_ids = index.module_graph.project_import_ids;
    index.module_graph.project_import_ids = .empty;
    try index.module_graph.moveModulesTo(&state.modules.entries);
    if (state.modules.order.items.len == 0 or state.modules.order.items[state.modules.order.items.len - 1] != state.modules.project_id) {
        try state.modules.order.append(allocator, state.modules.project_id);
    }
    try state.rebuildDeclarationIndex();
    {
        const sema = SemanticEnv.init(&state, state.declaration_index, &state.functions);
        try semantics.resolveTypeReferences(allocator, &state, &sema);
        try state.rebuildDeclarationIndex();
        try semantics.resolveEnumCaseExpressions(allocator, &state, &sema);
        var transform = @import("instantiate.zig").Transform{ .allocator = allocator, .next_expression_id = &state.next_expression_id };
        for (state.modules.entries.items) |*module| {
            try @import("scheduled_bindings.zig").collect(&state, module);
            var refs = try @import("scheduled_bindings.zig").Resolver.init(&state, module);
            defer refs.deinit();
            transform.references = &refs;
            try transform.module(&module.syntax);
        }
        try semantics.rebuildConstDeclarations(&state);
        try semantics.rebuildFunctionDeclarations(&state);
    }
    try state.rebuildDeclarationIndex();
    return state;
}

fn addParseHoleDiagnostics(state: *core.DocumentState, holes: syntax_hole.Result) !void {
    const origin_path = state.projectPath();
    for (holes.diagnostics) |diagnostic| {
        const origin = core.SourceOrigin.at(origin_path, diagnostic.span);

        var message_buf: [256]u8 = undefined;
        const message_text = diagnostic_report.parseDiagnosticMessage(&message_buf, diagnostic);
        try state.addValidationDiagnostic(.@"error", null, null, origin, .{
            .syntax_error = .{ .code = @errorName(diagnostic.err), .message = try state.allocator.dupe(u8, message_text) },
        });
    }
}
