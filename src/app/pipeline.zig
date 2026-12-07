const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const lowering = @import("../lowering.zig");
const app_layout = @import("layout.zig");
const analysis = @import("../analysis.zig");
const module_loader = @import("../modules/loader.zig");
const utils = @import("utils");

const app_diagnostics = @import("diagnostics.zig");
const app_output = @import("output.zig");
const app_progress = @import("progress.zig");
const types = @import("types.zig");

const error_report = utils.err;
const diagnostic_report = @import("diagnostic").report;
const Progress = utils.progress.Progress;

pub const AnalyzedProject = struct {
    state: core.DocumentState,
    execution_graph: ?analysis.execution.ExecutionGraph = null,

    pub fn deinit(self: *AnalyzedProject) void {
        if (self.execution_graph) |*graph| graph.deinit();
        self.state.deinit();
    }

    pub fn takeState(self: *AnalyzedProject) core.DocumentState {
        if (self.execution_graph) |*graph| graph.deinit();
        const state = self.state;
        self.* = undefined;
        return state;
    }

    pub fn executionGraph(self: *const AnalyzedProject) *const analysis.execution.ExecutionGraph {
        return &self.execution_graph.?;
    }
};

pub const BuiltDocument = struct {
    state: core.DocumentState,
    layouts: core.layout.Document,

    pub fn deinit(self: *BuiltDocument) void {
        self.layouts.deinit(self.state.allocator);
        self.state.deinit();
    }
};

pub fn buildFile(io: std.Io, allocator: std.mem.Allocator, request: types.SourceRequest, progress: ?*Progress) !BuiltDocument {
    var render_cache_lease = try app_output.acquireRenderCacheLeaseOrPrintDiagnostic(io, request.render_cache_dir);
    defer render_cache_lease.deinit();
    var analyzed = try analyzeFile(io, allocator, request, progress, .evaluation);
    errdefer analyzed.deinit();
    try evaluateDocument(io, &analyzed.state, analyzed.executionGraph(), progress);
    var pages = try preparePages(&analyzed.state, progress);
    const state_allocator = analyzed.state.allocator;
    defer pages.deinit(state_allocator);
    var layouts = try solveLayouts(io, &analyzed.state, &pages, progress, .{
        .cache_dir = request.render_cache_dir,
        .jobs = request.layout_jobs,
        .highlight_languages = request.highlight_languages,
    });
    errdefer layouts.deinit(state_allocator);
    try validateLayouts(&analyzed.state, &layouts);
    return .{ .state = analyzed.takeState(), .layouts = layouts };
}

pub fn analyzeFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: types.SourceRequest,
    progress: ?*Progress,
    mode: analysis.AnalysisMode,
) !AnalyzedProject {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    if (progress) |p| p.begin("Read inputs");
    errdefer if (progress) |p| p.abort();
    var source = readSource(io, allocator, request) catch |err| {
        if (!error_report.isFileSystemError(err)) return err;
        var reason_buf: [256]u8 = undefined;
        diagnostic_report.printFileFormat(request.input_path, .InputReadFailed, .{ request.input_path, error_report.formatErrorReason(&reason_buf, err) });
        return error.DiagnosticsFailed;
    };
    errdefer allocator.free(source);
    if (progress) |p| p.complete();

    if (progress) |p| p.begin("Parse source");
    var parsed = try app_diagnostics.parseSource(io, allocator, source, request.input_path, request.overlay, request.file_inputs, progress);
    errdefer parsed.deinit(allocator);
    if (progress) |p| p.complete();

    if (progress) |p| p.begin("Analyze");
    const import_base_dir = std.fs.path.dirname(request.input_path) orelse ".";
    var load_diagnostics = module_loader.LoadDiagnostics.init(allocator);
    defer load_diagnostics.deinit();
    var index = analysis.loadModuleIndex(allocator, io, import_base_dir, parsed.module, .{
        .overlay = request.overlay,
        .file_inputs = request.file_inputs,
        .project_file = request.project_file,
        .project_path = request.input_path,
        .diagnostics = &load_diagnostics,
        .print_diagnostics = false,
        .embedded_cache = request.embedded_cache,
    }) catch |err| {
        if (progress) |p| p.abort();
        if (err != error.DiagnosticsFailed and err != error.UnknownImport and !module_loader.isImportReadFailure(err)) return err;
        app_diagnostics.printLoadDiagnostics(&load_diagnostics);
        if (err == error.DiagnosticsFailed) {
            if (load_diagnostics.items.items.len != 0) {
                try app_diagnostics.printImportFailureDiagnostic(allocator, io, request.input_path, source, import_base_dir, &parsed.module, request.overlay, &load_diagnostics, request.project_file);
            }
            return error.DiagnosticsFailed;
        } else if (err == error.UnknownImport) {
            try printUnknownImportDiagnostic(allocator, io, request, source, parsed.module);
            return error.DiagnosticsFailed;
        } else {
            try printImportReadFailureDiagnostic(allocator, io, request, source, parsed.module, err);
            return error.DiagnosticsFailed;
        }
    };
    defer index.deinit();
    var state = analysis.buildDocumentStateWithOptions(allocator, request.input_path, request.asset_base_dir, &source, &parsed.module, &index, .{
        .parse_holes = parsed.holes,
    }) catch |err| {
        if (progress) |p| p.abort();
        if (err == error.UnknownImport) {
            try printUnknownImportDiagnostic(allocator, io, request, source, parsed.module);
            return error.DiagnosticsFailed;
        }
        if (err == error.DiagnosticsFailed or err == error.Canceled) return err;
        var message_buf: [320]u8 = undefined;
        diagnostic_report.print(.{
            .path = request.input_path,
            .source = source,
            .severity = .@"error",
            .code = core.catalog.name(.BuildFailed),
            .message = error_report.formatBuildFailure(&message_buf, err),
            .span = null,
        });
        return error.DiagnosticsFailed;
    };
    app_diagnostics.clearParseHoles(&parsed, allocator);
    errdefer state.deinit();
    state.file_inputs = request.file_inputs;

    var execution_graph = analysis.analyzeDocumentStateWithMode(allocator, &state, mode) catch |err| {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), &state);
        if (diagnostic_report.hasDocumentStateErrors(&state)) return error.DiagnosticsFailed;
        if (err == error.Canceled) return err;
        var message_buf: [320]u8 = undefined;
        diagnostic_report.print(.{
            .path = state.projectPath(),
            .source = state.projectSource(),
            .severity = .@"error",
            .code = core.catalog.name(.BuildFailed),
            .message = error_report.formatBuildFailure(&message_buf, err),
            .span = null,
        });
        return error.DiagnosticsFailed;
    };
    errdefer if (execution_graph) |*graph| graph.deinit();
    if (progress) |p| p.complete();

    if (diagnostic_report.hasDocumentStateErrors(&state)) {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), &state);
        return error.DiagnosticsFailed;
    }
    return .{ .state = state, .execution_graph = execution_graph };
}

pub fn evaluateDocument(io: std.Io, state: *core.DocumentState, graph: *const analysis.execution.ExecutionGraph, progress: ?*Progress) !void {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    if (progress) |p| p.begin("Evaluate document");
    errdefer if (progress) |p| p.abort();
    lowering.evaluateDocument(state, graph, .{ .io = io }) catch |err| {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
        if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
        if (err == error.Canceled) return err;
        var message_buf: [320]u8 = undefined;
        diagnostic_report.print(.{
            .path = state.projectPath(),
            .source = state.projectSource(),
            .severity = .@"error",
            .code = core.catalog.name(.BuildFailed),
            .message = error_report.formatBuildFailure(&message_buf, err),
            .span = null,
        });
        return error.DiagnosticsFailed;
    };
    if (progress) |p| p.complete();
    if (diagnostic_report.hasDocumentStateErrors(state)) {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
        return error.DiagnosticsFailed;
    }
}

pub fn preparePages(state: *core.DocumentState, progress: ?*Progress) !core.prepared.PreparedPages {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    if (progress) |p| p.begin("Prepare pages");
    errdefer if (progress) |p| p.abort();
    var pages = core.prepared.prepare(state.allocator, state) catch |err| {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
        if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
        if (err == error.Canceled) return err;
        var message_buf: [320]u8 = undefined;
        diagnostic_report.print(.{
            .path = state.projectPath(),
            .source = state.projectSource(),
            .severity = .@"error",
            .code = core.catalog.name(.BuildFailed),
            .message = error_report.formatBuildFailure(&message_buf, err),
            .span = null,
        });
        return error.DiagnosticsFailed;
    };
    errdefer pages.deinit(state.allocator);
    if (progress) |p| {
        p.detail("pages", pages.pages.len, pages.pages.len);
        p.complete();
    }
    return pages;
}

/// Returns owned results, including diagnosed failures. Validate after writing any requested diagnostics.
pub fn solveLayouts(
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    progress: ?*Progress,
    options: app_layout.Options,
) !core.layout.Document {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    const layout_progress = if (progress) |p| app_progress.layout(p) else null;
    if (progress) |p| p.begin("Solve layouts");
    errdefer if (progress) |p| p.abort();
    try preloadLayoutArtifacts(io, state, pages, progress, options.cache_dir, options.jobs, options.highlight_languages);
    var solve_options = options;
    solve_options.progress = layout_progress;
    var layouts = app_layout.solvePreparedPages(io, state, pages, solve_options) catch |err| {
        if (progress) |p| p.abort();
        try reportLayoutFailure(state);
        return err;
    };
    errdefer layouts.deinit(state.allocator);
    diagnostic_report.printLayoutDiagnostics(state.projectPath(), state.projectSource(), state, &layouts);
    if (progress) |p| p.complete();
    diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
    return layouts;
}

pub fn solveLayoutsWithTrace(
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    trace: core.layout.solver.TraceOutput,
    trace_failure: *core.layout.graph.TraceFailure,
    progress: ?*Progress,
    cache_dir: []const u8,
    jobs: ?usize,
    highlight_languages: []const utils.highlight.Language,
) !core.layout.Document {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    const layout_progress = if (progress) |p| app_progress.layout(p) else null;
    if (progress) |p| p.begin("Solve layouts");
    errdefer if (progress) |p| p.abort();
    try preloadLayoutArtifacts(io, state, pages, progress, cache_dir, jobs, highlight_languages);
    var layouts = app_layout.solvePreparedPages(io, state, pages, .{
        .cache_dir = cache_dir,
        .trace = trace,
        .trace_failure = trace_failure,
        .progress = layout_progress,
        .jobs = jobs,
        .highlight_languages = highlight_languages,
    }) catch |err| {
        if (progress) |p| p.abort();
        try reportLayoutFailure(state);
        return err;
    };
    errdefer layouts.deinit(state.allocator);
    diagnostic_report.printLayoutDiagnostics(state.projectPath(), state.projectSource(), state, &layouts);
    try validateLayouts(state, &layouts);
    if (progress) |p| p.complete();
    diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
    return layouts;
}

/// Layout diagnostics, constraint failures among them, are printed before
/// validation; a failure without an error diagnostic is reported here.
pub fn validateLayouts(state: *core.DocumentState, layouts: *const core.layout.Document) !void {
    layouts.validate() catch |err| {
        if (!layoutHasErrorDiagnostics(layouts)) diagnostic_report.printLayoutFailure(state.projectPath(), state.projectSource(), err);
        return error.DiagnosticsFailed;
    };
}

fn layoutHasErrorDiagnostics(layouts: *const core.layout.Document) bool {
    for (layouts.pages) |page| for (page.diagnostics) |diagnostic| if (diagnostic.severity == .@"error") return true;
    return false;
}

fn preloadLayoutArtifacts(
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    progress: ?*Progress,
    cache_dir: []const u8,
    jobs: ?usize,
    highlight_languages: []const utils.highlight.Language,
) !void {
    const artifact_progress = if (progress) |p| app_progress.render(p) else null;
    app_layout.preloadPreparedPageArtifacts(io, state, pages, artifact_progress, cache_dir, jobs, highlight_languages) catch |err| {
        if (progress) |p| p.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
        if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
        return err;
    };
}

fn readSource(io: std.Io, allocator: std.mem.Allocator, request: types.SourceRequest) ![]u8 {
    const profile_zone = utils.profile.zone(@src());
    defer profile_zone.end();
    if (request.overlay) |source_overlay| {
        if (try source_overlay.get(request.input_path)) |text| return try allocator.dupe(u8, text);
    }
    return try utils.fs.readFileAlloc(io, allocator, request.input_path);
}

fn printUnknownImportDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: types.SourceRequest,
    source: []const u8,
    program: ast.Module,
) !void {
    const import_base_dir = std.fs.path.dirname(request.input_path) orelse ".";
    var report = try module_loader.findUnknownImportReport(allocator, io, import_base_dir, program, request.overlay, request.project_file) orelse return error.UnknownImport;
    defer report.deinit(allocator);
    const location = ast.SourceFile.locate(program.source_files.items, request.input_path, source, report.span);
    diagnostic_report.print(.{
        .path = location.path,
        .source = location.source,
        .severity = .@"error",
        .code = core.catalog.name(.UnknownImport),
        .message = report.message,
        .span = location.span,
    });
}

fn printImportReadFailureDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: types.SourceRequest,
    source: []const u8,
    program: ast.Module,
    err: anyerror,
) !void {
    const import_base_dir = std.fs.path.dirname(request.input_path) orelse ".";
    var report = try module_loader.findImportReadFailureReport(allocator, io, import_base_dir, program, request.overlay, err, request.project_file) orelse return err;
    defer report.deinit(allocator);
    const location = ast.SourceFile.locate(program.source_files.items, request.input_path, source, report.span);
    diagnostic_report.print(.{
        .path = location.path,
        .source = location.source,
        .severity = .@"error",
        .code = report.code,
        .message = report.message,
        .span = location.span,
    });
}

fn reportLayoutFailure(state: *core.DocumentState) !void {
    diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
}
