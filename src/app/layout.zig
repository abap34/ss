//! The layout stage of the pipeline: evaluate the execution graph, prepare
//! pages and solve their layouts with the renderer's measurements. The
//! renderer only measures and compiles; it never drives evaluation.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const lowering = @import("../lowering.zig");
const compiler = @import("../render/compile.zig");
const render_resources = @import("render_resources");
const execution = @import("../analysis/execution.zig");
const measurements = @import("render_measurements");

pub const FontEnvironmentToken = compiler.FontEnvironmentToken;
pub const HighlightCache = compiler.HighlightCache;
pub const TextCache = @import("render_text").Cache;

pub const Options = struct {
    /// The project's render cache, which holds measurement artifacts.
    cache_dir: []const u8,
    page_id: ?core.NodeId = null,
    trace: ?core.layout.solver.TraceOutput = null,
    progress: ?core.layout.graph.LayoutProgress = null,
    jobs: ?usize = null,
    highlight_languages: []const utils.highlight.Language = &.{},
    highlight_cache: ?*compiler.HighlightCache = null,
    text_cache: ?*TextCache = null,
    cancellation: ?utils.Cancellation = null,
    resource_cache: ?*render_resources.SourceCache = null,
    font_environment: ?compiler.FontEnvironmentToken = null,
    trace_failure: ?*core.layout.graph.TraceFailure = null,
    retained_measurements: ?*?measurements.Store = null,

    fn checkCanceled(self: Options) !void {
        if (self.cancellation) |cancellation| try cancellation.check();
    }
};

pub const EvaluatedPreparedPages = @import("layout/inputs.zig").Inputs;

pub fn evaluateAndSolvePreparedPages(
    io: std.Io,
    state: *core.DocumentState,
    graph: *const execution.ExecutionGraph,
    options: Options,
) !EvaluatedPreparedPages {
    try options.checkCanceled();
    const evaluate_start = utils.profile.start();
    try lowering.evaluateDocument(state, graph, .{ .io = io, .cancellation = options.cancellation });
    utils.profile.recordWysiwyg(.evaluate, evaluate_start);
    try options.checkCanceled();
    const prepare_start = utils.profile.start();
    var pages = try core.prepared.prepare(state.allocator, state);
    utils.profile.recordWysiwyg(.prepare, prepare_start);
    errdefer pages.deinit(state.allocator);
    try options.checkCanceled();
    const font_environment = options.font_environment orelse
        compiler.acquireFontEnvironment() catch |err| {
        _ = try compiler.addFontEnvironmentDiagnostic(state, err);
        return err;
    };
    var solve_options = options;
    solve_options.font_environment = font_environment;
    var retained_measurements: ?measurements.Store = null;
    errdefer if (retained_measurements) |*store| store.deinit();
    solve_options.retained_measurements = &retained_measurements;
    const solve_start = utils.profile.start();
    var results = try solvePreparedPages(io, state, &pages, solve_options);
    utils.profile.recordWysiwyg(.solve, solve_start);
    errdefer results.deinit(state.allocator);
    try options.checkCanceled();
    return .{
        .pages = pages,
        .layouts = results,
        .font_environment = font_environment,
        .measurements = retained_measurements,
    };
}

pub fn preloadPreparedPageArtifacts(
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    progress: ?compiler.Progress,
    cache_dir: []const u8,
    jobs: ?usize,
    highlight_languages: []const utils.highlight.Language,
) !void {
    try compiler.preload(state.allocator, io, state, pages, .{
        .jobs = jobs,
        .cache_dir = cache_dir,
        .highlight_languages = highlight_languages,
    }, progress);
}

pub fn solvePreparedPages(
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    options: Options,
) !core.layout.Document {
    try options.checkCanceled();
    const font_environment = options.font_environment orelse
        compiler.acquireFontEnvironment() catch |err| {
        _ = try compiler.addFontEnvironmentDiagnostic(state, err);
        return err;
    };
    var measurement_scope = compiler.LayoutMeasurementScope.init(
        state.allocator,
        io,
        state,
        pages,
        .{
            .cache_dir = options.cache_dir,
            .resource_cache = options.resource_cache,
            .highlight_languages = options.highlight_languages,
            .highlight_cache = options.highlight_cache,
            .text_cache = options.text_cache,
            .font_environment = font_environment,
            .retained_measurements = options.retained_measurements,
        },
    ) catch |err| {
        _ = try compiler.addFontEnvironmentDiagnostic(state, err);
        return err;
    };
    defer measurement_scope.deinit();
    const solve_options = core.layout.graph.SolveOptions{
        .measurement_provider = measurement_scope.provider(),
        .page_inputs = pages.layout.pages,
        .progress = options.progress,
        .jobs = options.jobs,
        .io = io,
        .cancellation = options.cancellation,
        .trace_failure = options.trace_failure,
    };
    var results = (if (options.page_id) |page_id|
        solveSelectedPage(state, pages, page_id, options.trace, solve_options)
    else
        lowering.solveDocument(state, options.trace, solve_options)) catch |err| {
        _ = try compiler.addFontEnvironmentDiagnostic(state, err);
        return err;
    };
    errdefer results.deinit(state.allocator);
    try options.checkCanceled();
    compiler.refreshAndValidateFontEnvironment(font_environment) catch |err| {
        _ = try compiler.addFontEnvironmentDiagnostic(state, err);
        return err;
    };
    try options.checkCanceled();
    return results;
}

fn solveSelectedPage(
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    page_id: core.NodeId,
    trace: ?core.layout.solver.TraceOutput,
    options: core.layout.graph.SolveOptions,
) !core.layout.Document {
    for (pages.layout.pages) |inputs| {
        if (inputs.page_id != page_id) continue;
        const output = try state.allocator.alloc(core.layout.Page, 1);
        errdefer state.allocator.free(output);
        output[0] = try core.layout.solver.solvePage(state, inputs, state.pageIndexOf(page_id) - 1, trace, options);
        errdefer output[0].deinit(state.allocator);
        return .{ .pages = output };
    }
    return error.InvalidPageLayoutInputs;
}
