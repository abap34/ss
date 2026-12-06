const std = @import("std");
const core = @import("core");
const utils = @import("utils");

const render_emitter = @import("render_emitter");
const c = @import("pdf_ffi").c;
const render_ir = @import("render");
const render_resources = @import("render_resources");
const render_text = @import("render_text");
const render_compile = @import("../compile.zig");
const fingerprint = @import("fingerprint.zig");
const latex_document = @import("latex.zig");
const latex_references = @import("latex_references.zig");
const artifacts = @import("artifacts.zig");
const inline_layout = @import("inline.zig");
const table_layout = @import("table.zig");
const InlineSpan = inline_layout.InlineSpan;
const ParagraphPaint = inline_layout.ParagraphPaint;
const PreparedParagraph = inline_layout.PreparedParagraph;
const paragraphPaint = inline_layout.paragraphPaint;
const deinitInlineSpans = inline_layout.deinitInlineSpans;
const displayMathSource = inline_layout.displayMathSource;
const displayMathBlockSize = inline_layout.displayMathBlockSize;
const spanDecoration = inline_layout.spanDecoration;
const lineContainsDisplayMath = inline_layout.lineContainsDisplayMath;
const hashString = fingerprint.hashString;
const cache_versions = @import("cache_versions.zig");
const measurement_store = @import("render_measurements");
const page_cache = @import("page_cache.zig");
const syntax_highlight = @import("syntax_highlight.zig");
const highlight_spans = @import("highlight_spans.zig");
const text_measure = core.render_text_measure;

const Allocator = std.mem.Allocator;
const Color = core.render_paint.Color;
const Frame = core.Frame;
const Defaults = core.layout.Defaults;
const RenderKind = core.render_paint.RenderKind;
const HorizontalAlign = core.render_paint.HorizontalAlign;
const FontFace = core.font.Face;
const ResolvedRender = core.render_paint.ResolvedRender;
const TextPaint = core.render_paint.TextPaint;
const CodeBlockPaint = core.render_paint.CodeBlockPaint;
const CodePaint = struct {
    language: ?[]const u8,
    colors: core.render_paint.CodeColors,
    backgrounds: core.render_paint.CodeBackgrounds = .initFill(null),
};
const LatexPaint = core.render_paint.LatexPaint;
const VectorPathPaint = core.render_paint.VectorPathPaint;
const MarkerPaint = core.render_paint.MarkerPaint;
const MarkdownDocument = core.markdown.MarkdownDocument;
const Line = core.markdown.Line;
const Block = core.markdown.Block;
const Run = core.markdown.Run;
const LatexEngine = core.latex_config.LatexEngine;

const NativePdfError = error{
    ImageDecodeFailed,
    AssetConversionFailed,
    InvalidPdfCache,
    InvalidFontAwesomeIcon,
    UnsupportedAssetType,
    InvalidRenderPolicy,
};

pub const native_artifact_cache_version = cache_versions.native_artifacts;
const render_page_cache_version = cache_versions.render_page;
const layout_measurement_cache_version = measurement_store.version ++ ":table-v1:width-allocation-v1";
const warm_render_job_cap: usize = 4;
const cold_render_job_cap: usize = 16;
const artifact_job_slack: usize = 2;

pub const NativeRuntimeVersions = struct {
    cairo: []const u8,
    pango: []const u8,
    librsvg: []const u8,
    gdk_pixbuf: []const u8,
    fontconfig: u32,
    harfbuzz: []const u8,
    qpdf: []const u8,
};

pub fn nativeRuntimeVersions() NativeRuntimeVersions {
    return .{
        .cairo = spanCString(c.ss_pdf_cairo_version_string()),
        .pango = spanCString(c.ss_pdf_pango_version_string()),
        .librsvg = spanCString(c.ss_pdf_librsvg_version_string()),
        .gdk_pixbuf = spanCString(c.ss_pdf_gdk_pixbuf_version_string()),
        .fontconfig = @intCast(c.ss_pdf_fontconfig_version()),
        .harfbuzz = spanCString(c.ss_pdf_harfbuzz_version_string()),
        .qpdf = spanCString(c.ss_qpdf_version_string()),
    };
}

const DrawContext = struct {
    allocator: Allocator,
    io: std.Io,
    asset_base_dir: []const u8,
    cache_dir: []const u8,
    highlight_languages: []const utils.highlight.Language,
    text_cache: ?*render_text.Cache = null,
    highlight_cache: ?*syntax_highlight.Cache = null,
    resource_cache: ?*render_resources.SourceCache = null,
    latex_references: ?*latex_references.Cache = null,
    file_inputs: ?*utils.FileInputs = null,
    command_failure: ?*CommandFailure = null,
    synthetic_font_detected: ?*bool = null,
    link_annotations: ?*std.ArrayList(LinkAnnotation) = null,
    destinations: ?*std.ArrayList(DestinationAnnotation) = null,
    emitter: ?render_emitter.Emitter = null,
    measurement_bounds: ?*MeasurementBounds = null,
    capture_measurement_content: bool = false,
    latex_preamble: []const u8 = &.{},
    latex_engine: LatexEngine = .pdflatex,
};

fn inlineContext(ctx: *const DrawContext) inline_layout.Context {
    return .{ .assets = artifactContext(ctx), .text_cache = ctx.text_cache, .latex_preamble = ctx.latex_preamble, .latex_engine = ctx.latex_engine };
}

fn artifactContext(ctx: *const DrawContext) artifacts.Context {
    return .{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .asset_base_dir = ctx.asset_base_dir,
        .cache_dir = ctx.cache_dir,
        .resource_cache = ctx.resource_cache,
        .latex_references = ctx.latex_references,
        .file_inputs = ctx.file_inputs,
        .failure = if (ctx.command_failure) |failure| .{ .context = failure, .write = CommandFailure.recordArtifactFailure } else null,
    };
}

const MeasurementBounds = struct {
    ink: ?render_ir.Rect = null,
    first_baseline: ?f32 = null,

    fn include(self: *MeasurementBounds, rect: render_ir.Rect) void {
        if (rect.width <= 0 or rect.height <= 0) return;
        self.ink = if (self.ink) |current| current.unioned(rect) else rect;
    }
};

fn activeEmitter(ctx: *DrawContext) *render_emitter.Emitter {
    const emitter = if (ctx.emitter) |*value| value else unreachable;
    emitter.text_failure = if (ctx.command_failure) |failure| &failure.text_failure else null;
    return emitter;
}

const LinkAnnotation = struct {
    kind: Kind,
    target: []const u8,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    text_item: ?render_ir.ItemId = null,

    const Kind = enum { uri, dest };

    fn deinit(self: LinkAnnotation, allocator: Allocator) void {
        allocator.free(self.target);
    }
};

const DestinationAnnotation = struct {
    name: []const u8,
    x: f32,
    y: f32,

    fn deinit(self: DestinationAnnotation, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

const LatexFragmentKind = latex_document.FragmentKind;

const PreloadTask = union(enum) {
    latex: LatexPreload,
    icon: IconPreload,
    vector_pdf: VectorPdfPreload,
    raster: RasterPreload,
};

const LatexPreload = struct {
    source: []const u8,
    preamble: []const u8,
    engine: LatexEngine,
    kind: LatexFragmentKind,
    target: RenderDiagnosticTarget = .{},

    fn clone(self: LatexPreload, allocator: Allocator) !LatexPreload {
        var result = self;
        result.source = try allocator.dupe(u8, self.source);
        errdefer allocator.free(result.source);
        result.preamble = try allocator.dupe(u8, self.preamble);
        return result;
    }
};

const RasterPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

const IconPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

const VectorPdfPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

const RenderDiagnosticTarget = struct {
    page_id: ?core.NodeId = null,
    node_id: ?core.NodeId = null,
    origin: ?core.SourceOrigin = null,
    payload_kind: ?core.PayloadKind = null,
    content_provenance: []const core.ContentProvenance = &.{},
    content_start: ?usize = null,
    content_end: ?usize = null,
};

const CommandFailure = struct {
    allocator: Allocator,
    message: ?[]u8 = null,
    text_failure: render_text.ShapeFailure = .{},
    content_start: ?usize = null,
    content_end: ?usize = null,

    fn deinit(self: *CommandFailure) void {
        if (self.message) |message| self.allocator.free(message);
        self.text_failure.deinit(self.allocator);
    }

    fn record(self: *CommandFailure, message: []const u8) !void {
        if (self.message != null) return;
        self.message = try self.allocator.dupe(u8, message);
    }

    fn recordArtifactFailure(context: *anyopaque, message: []const u8) anyerror!void {
        const self: *CommandFailure = @ptrCast(@alignCast(context));
        try self.record(message);
    }

    fn recordContentRange(self: *CommandFailure, start: usize, end: usize) void {
        if (self.content_start != null or self.content_end != null) return;
        self.content_start = start;
        self.content_end = @max(start, end);
    }
};

pub const Options = struct {
    jobs: ?usize = null,
    cache_dir: []const u8 = utils.render_cache.path,
    highlight_languages: []const utils.highlight.Language = &.{},
};

const ObjectCommand = struct {
    page_id: core.NodeId,
    node_id: core.NodeId,
    frame: Frame,
    content: []const u8,
    content_provenance: []const core.ContentProvenance = &.{},
    link_id: ?[]const u8 = null,
    render: ResolvedRender,
    parse_mode: core.markdown.ParseMode,
    markdown_doc: ?*const MarkdownDocument = null,
    text_layout: ?*const core.markdown.TextLayout = null,
    asset_deps: []const core.prepared.AssetDependency = &.{},
    latex_preamble: []const u8,
    latex_engine: LatexEngine,
    latex_kind: LatexFragmentKind = .body,
    origin: ?core.SourceOrigin = null,
    payload_kind: ?core.PayloadKind = null,
};

fn commandUsesLatex(command: ObjectCommand) bool {
    if (command.render.kind() == .latex) return true;
    for (command.asset_deps) |dependency| switch (dependency.kind) {
        .inline_math, .display_math, .latex_body => return true,
        else => {},
    };
    return false;
}

const PreloadWork = struct {
    plan: []const PreloadTask,
    cached: []const bool,
    next: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(usize),
    failed: std.atomic.Value(bool) = .init(false),
    io: std.Io,
    asset_base_dir: []const u8,
    cache_dir: []const u8,
    highlight_languages: []const utils.highlight.Language,
};

const LatexBatchEntry = struct {
    task_index: usize,
    source: []const u8,
    preamble: []const u8,
    engine: LatexEngine,
    kind: LatexFragmentKind,
    out: []u8,
};

const LatexBatchGroup = struct {
    key: []u8,
    entries: std.ArrayList(LatexBatchEntry) = .empty,

    fn deinit(self: *LatexBatchGroup, allocator: Allocator) void {
        allocator.free(self.key);
        for (self.entries.items) |entry| allocator.free(entry.out);
        self.entries.deinit(allocator);
    }
};

pub const Progress = struct {
    context: *anyopaque,
    artifactCompleted: *const fn (context: *anyopaque, completed: usize, total: usize) void,
};

pub const LayoutMeasurementScope = struct {
    allocator: Allocator,
    io: std.Io,
    asset_cache_dir: []const u8,
    measurements: *measurement_store.Store,
    owns_measurements: bool,
    ctx: DrawContext,
    local_text_cache: render_text.Cache,
    local_highlight_cache: syntax_highlight.Cache,
    local_resource_cache: render_resources.SourceCache,
    latex_references: latex_references.Cache,
    prepared_objects: std.AutoHashMap(core.NodeId, *const core.prepared.PreparedObject),
    font_environment: render_text.FontEnvironment,

    pub const InitOptions = struct {
        cache_dir: []const u8 = utils.render_cache.path,
        text_cache: ?*render_text.Cache = null,
        resource_cache: ?*render_resources.SourceCache = null,
        highlight_languages: []const utils.highlight.Language = &.{},
        highlight_cache: ?*syntax_highlight.Cache = null,
        font_environment: render_text.FontEnvironment,
        retained_measurements: ?*?measurement_store.Store = null,
    };

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        state: *core.DocumentState,
        pages: *const core.prepared.PreparedPages,
        options: InitOptions,
    ) !LayoutMeasurementScope {
        const cache_dir = options.cache_dir;
        try render_text.validateFontEnvironment(options.font_environment);
        try createRenderCacheDirectory(io, state, cache_dir);
        const asset_cache_dir = try utils.render_cache.nativePath(allocator, cache_dir);
        errdefer allocator.free(asset_cache_dir);
        try createRenderCacheDirectory(io, state, asset_cache_dir);
        const measurement_cache_dir = try std.fs.path.join(allocator, &.{ asset_cache_dir, "measurements" });
        defer allocator.free(measurement_cache_dir);
        try createRenderCacheDirectory(io, state, measurement_cache_dir);
        var prepared_objects = try buildPreparedObjectLookup(allocator, pages);
        errdefer prepared_objects.deinit();
        const measurements = if (options.retained_measurements) |retained| blk: {
            if (retained.* == null) retained.* = try measurement_store.Store.init(allocator, io, measurement_cache_dir);
            break :blk &retained.*.?;
        } else blk: {
            const owned = try allocator.create(measurement_store.Store);
            errdefer allocator.destroy(owned);
            owned.* = try measurement_store.Store.init(allocator, io, measurement_cache_dir);
            break :blk owned;
        };

        return .{
            .allocator = allocator,
            .io = io,
            .asset_cache_dir = asset_cache_dir,
            .measurements = measurements,
            .owns_measurements = options.retained_measurements == null,
            .ctx = .{
                .allocator = allocator,
                .io = io,
                .asset_base_dir = if (state.asset_base_dir.len == 0) "." else state.asset_base_dir,
                .cache_dir = asset_cache_dir,
                .highlight_languages = options.highlight_languages,
                .text_cache = options.text_cache,
                .highlight_cache = options.highlight_cache,
                .resource_cache = options.resource_cache,
            },
            .local_text_cache = render_text.Cache.init(std.heap.smp_allocator, io),
            .local_highlight_cache = syntax_highlight.Cache.init(std.heap.smp_allocator, io),
            .local_resource_cache = render_resources.SourceCache.init(std.heap.smp_allocator, io),
            .latex_references = latex_references.Cache.init(std.heap.smp_allocator),
            .prepared_objects = prepared_objects,
            .font_environment = options.font_environment,
        };
    }

    pub fn deinit(self: *LayoutMeasurementScope) void {
        self.measurements.flush() catch {};
        self.local_text_cache.deinit();
        self.local_highlight_cache.deinit();
        self.local_resource_cache.deinit();
        self.latex_references.deinit();
        self.prepared_objects.deinit();
        if (self.owns_measurements) {
            self.measurements.deinit();
            self.allocator.destroy(self.measurements);
        }
        self.allocator.free(self.asset_cache_dir);
    }

    pub fn provider(self: *LayoutMeasurementScope) core.LayoutMeasurementProvider {
        return .{
            .context = self,
            .measure = measureLayoutNode,
        };
    }

    fn measureLayoutNode(
        context: *anyopaque,
        state: *core.layout.Workspace,
        node: *const core.Node,
        width: f32,
        mode: core.LayoutMeasurementMode,
    ) anyerror!?core.LayoutMeasurement {
        const scope: *LayoutMeasurementScope = @ptrCast(@alignCast(context));
        return try scope.measureNode(state, node, width, mode);
    }

    fn measureNode(self: *LayoutMeasurementScope, state: *core.layout.Workspace, node: *const core.Node, width: f32, mode: core.LayoutMeasurementMode) !?core.LayoutMeasurement {
        try std.Io.checkCancel(self.io);
        const profile_total = utils.profile.start();
        defer utils.profile.recordLayoutMeasurementTotal(profile_total);

        if (node.kind != .object) return null;

        const profile_object_command = utils.profile.start();
        var command = try self.objectCommandForNode(node, state.frame(node.id).*, width, mode);
        command.page_id = state.source.layoutPageOf(node.id) orelse return error.UnknownNode;
        utils.profile.recordLayoutMeasurementObjectCommand(profile_object_command);

        const profile_cache_key = utils.profile.start();
        var target = CommandFailure{ .allocator = state.allocator };
        defer target.deinit();
        var measurement_ctx = self.ctx;
        measurement_ctx.allocator = state.allocator;
        measurement_ctx.resource_cache = self.ctx.resource_cache orelse &self.local_resource_cache;
        measurement_ctx.highlight_cache = self.ctx.highlight_cache orelse &self.local_highlight_cache;
        measurement_ctx.text_cache = self.ctx.text_cache orelse &self.local_text_cache;
        measurement_ctx.command_failure = &target;
        measurement_ctx.latex_references = &self.latex_references;
        var cache_key = self.measurementKey(state.allocator, command, width, mode) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            try addMeasurementRenderDiagnostic(&measurement_ctx, state, &command, err, &target);
            return err;
        };
        utils.profile.recordLayoutMeasurementCacheKey(profile_cache_key);

        if (try self.measurements.get(cache_key)) |cached| return cached;

        try render_text.validateFontEnvironment(self.font_environment);
        const profile_intrinsic = utils.profile.start();
        defer utils.profile.recordRenderIntrinsic(profileRenderMeasureKind(command.render.kind()), profile_intrinsic);
        var measured = measureObjectCommandIntrinsic(&measurement_ctx, &command, width, mode) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            try addMeasurementRenderDiagnostic(&measurement_ctx, state, &command, err, &target);
            return err;
        };
        if (measured) |*value| {
            try render_text.validateFontEnvironment(self.font_environment);
            // A direct measurement can create the first dependency manifest.
            // Persist the result only under its completed dependency key.
            if (commandUsesLatex(command)) cache_key = try self.measurementKey(state.allocator, command, width, mode);
            value.cache_key = cache_key;
            value.measured_width = width;
            try self.measurements.put(cache_key, value.*);
        }
        return measured;
    }

    fn measurementKey(self: *LayoutMeasurementScope, allocator: Allocator, command: ObjectCommand, width: f32, mode: core.LayoutMeasurementMode) !u64 {
        return fingerprint.layoutMeasurementKey(
            .{
                .allocator = allocator,
                .io = self.ctx.io,
                .asset_base_dir = self.ctx.asset_base_dir,
                .cache_dir = self.ctx.cache_dir,
                .resource_cache = self.ctx.resource_cache orelse &self.local_resource_cache,
                .latex_references = &self.latex_references,
                .font_environment = self.font_environment.id,
            },
            layout_measurement_cache_version,
            native_artifact_cache_version,
            Defaults.width,
            Defaults.height,
            self.ctx.highlight_languages,
            mode,
            width,
            .{
                .frame = command.frame,
                .content = command.content,
                .link_id = command.link_id,
                .parse_mode = @tagName(command.parse_mode),
                .render = command.render,
                .latex_preamble = command.latex_preamble,
                .latex_engine = command.latex_engine,
                .latex_kind = @tagName(command.latex_kind),
                .asset_deps = command.asset_deps,
            },
        );
    }

    fn objectCommandForNode(self: *LayoutMeasurementScope, node: *const core.Node, frame: Frame, width: f32, mode: core.LayoutMeasurementMode) !ObjectCommand {
        const object = self.preparedObject(node.id) orelse return error.MissingPreparedObject;
        return objectCommandForObject(node, object, frame, width, mode);
    }

    fn objectCommandForObject(
        node: *const core.Node,
        object: *const core.prepared.PreparedObject,
        frame: Frame,
        width: f32,
        mode: core.LayoutMeasurementMode,
    ) ObjectCommand {
        var render = object.render;
        if (mode == .natural) {
            render.content.setWrap(false);
        }
        return .{
            .page_id = 0,
            .node_id = node.id,
            .frame = .{
                .x = 0,
                .y = 0,
                .width = if (width > 0) width else 1,
                .height = if (core.render_policy.naturalPathSize(node)) |size|
                    (if (mode == .width_constrained and frame.height > 0) frame.height else size.height)
                else
                    measurementFrameHeight(frame, mode, object),
            },
            .content = object.content,
            .content_provenance = object.content_provenance,
            .link_id = object.link_id,
            .render = render,
            .parse_mode = object.parse_mode,
            .markdown_doc = object.markdownDocument(),
            .text_layout = object.textLayout(),
            .asset_deps = object.asset_deps,
            .latex_preamble = object.latex_preamble,
            .latex_engine = object.latex_engine,
            .latex_kind = .body,
            .origin = object.origin,
            .payload_kind = object.payload_kind,
        };
    }

    fn preparedObject(self: *const LayoutMeasurementScope, node_id: core.NodeId) ?*const core.prepared.PreparedObject {
        return self.prepared_objects.get(node_id);
    }
};

const default_icon_size: f32 = 72;

fn measurementFrameHeight(frame: Frame, mode: core.LayoutMeasurementMode, object: *const core.prepared.PreparedObject) f32 {
    if (mode == .width_constrained and frame.height > 0) {
        return frame.height;
    }
    if (mode == .width_constrained) switch (object.render.kind()) {
        .raster_asset, .vector_asset, .latex => return 0,
        else => {},
    };
    for (object.asset_deps) |dep| {
        if (dep.kind == .icon and object.render.kind() == .vector_asset) {
            const size = scaledAssetSize(.{ .width = default_icon_size, .height = default_icon_size }, object.render.content.asset());
            return size.height + 2 * object.render.chrome.pad_y;
        }
    }
    return Defaults.height;
}

fn buildPreparedObjectLookup(
    allocator: Allocator,
    pages: *const core.prepared.PreparedPages,
) !std.AutoHashMap(core.NodeId, *const core.prepared.PreparedObject) {
    var lookup = std.AutoHashMap(core.NodeId, *const core.prepared.PreparedObject).init(allocator);
    errdefer lookup.deinit();

    for (pages.pages) |*page| {
        for (page.objects) |*object| {
            try lookup.put(object.node_id, object);
        }
    }
    return lookup;
}

pub fn preloadPreparedPageArtifacts(
    allocator: Allocator,
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    options: Options,
    progress: ?Progress,
) !void {
    try createRenderCacheDirectory(io, state, options.cache_dir);
    const asset_cache_dir = try utils.render_cache.nativePath(allocator, options.cache_dir);
    defer allocator.free(asset_cache_dir);
    try createRenderCacheDirectory(io, state, asset_cache_dir);

    var resource_cache = render_resources.SourceCache.init(allocator, io);
    defer resource_cache.deinit();
    var references = latex_references.Cache.init(allocator);
    defer references.deinit();
    var ctx = DrawContext{
        .allocator = allocator,
        .io = io,
        .asset_base_dir = if (state.asset_base_dir.len == 0) "." else state.asset_base_dir,
        .cache_dir = asset_cache_dir,
        .highlight_languages = options.highlight_languages,
        .resource_cache = &resource_cache,
        .latex_references = &references,
        .file_inputs = state.file_inputs,
    };

    const tasks = try collectPreparedPagePreloadTasks(&ctx, pages);
    defer {
        freePreloadTasks(allocator, tasks);
        allocator.free(tasks);
    }
    const cached = try allocator.alloc(bool, tasks.len);
    defer allocator.free(cached);

    var miss_count: usize = 0;
    for (tasks, 0..) |task, index| {
        const profile_scan = utils.profile.start();
        var failure = CommandFailure{ .allocator = state.allocator };
        defer failure.deinit();
        var diagnostic_ctx = ctx;
        diagnostic_ctx.command_failure = &failure;
        cached[index] = preloadTaskPresent(&diagnostic_ctx, task) catch |err| {
            utils.profile.recordArtifactScan(profilePreloadKind(task), false, profile_scan);
            if (err != error.Canceled) try addPreloadRenderDiagnostic(state, task, err, &failure);
            return err;
        };
        utils.profile.recordArtifactScan(profilePreloadKind(task), cached[index], profile_scan);
        if (!cached[index]) miss_count += 1;
    }

    const initial_done = tasks.len - miss_count;
    if (progress) |p| p.artifactCompleted(p.context, initial_done, tasks.len);
    if (miss_count == 0) return;

    const profile_build_wall = utils.profile.start();
    defer utils.profile.recordArtifactBuildWall(miss_count, profile_build_wall);
    executePreloadTaskList(&ctx, tasks, cached, miss_count, options, progress) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        try collectPreloadTaskDiagnostics(&ctx, state, tasks, cached);
        return err;
    };
}

fn createRenderCacheDirectory(io: std.Io, state: *core.DocumentState, path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| {
        var reason_buf: [256]u8 = undefined;
        const message = try std.fmt.allocPrint(
            state.allocator,
            "could not create render cache directory '{s}': {s}; remove a conflicting file or fix its permissions",
            .{ path, utils.err.formatErrorReason(&reason_buf, err) },
        );
        try state.addRenderDiagnostic(.@"error", null, null, null, .{
            .user_report = .{ .code = "RenderCacheAccessFailed", .message = message },
        });
        return err;
    };
}

pub const Compiler = struct {
    io: std.Io,
    options: render_compile.Options,
    font_environment: ?render_text.FontEnvironment = null,
    diagnostic_mutex: std.Io.Mutex = .init,
    latex_references: ?*latex_references.Cache = null,

    pub fn prepare(
        self: *Compiler,
        allocator: Allocator,
        state: *core.DocumentState,
        pages: *const core.prepared.PreparedPages,
    ) !void {
        const expected_environment = self.options.font_environment;
        if (expected_environment) |expected| {
            try render_text.refreshAndValidateFontEnvironment(expected);
        } else {
            _ = try render_text.fontEnvironmentRefresh();
        }
        try preloadPreparedPageArtifacts(allocator, self.io, state, pages, .{
            .jobs = self.options.jobs,
            .cache_dir = self.options.cache_dir,
            .highlight_languages = self.options.highlight_languages,
        }, null);
        if (expected_environment) |expected| {
            try render_text.validateFontEnvironment(expected);
            self.font_environment = expected;
        } else {
            self.font_environment = try render_text.fontEnvironmentSnapshot();
        }
        try std.Io.checkCancel(self.io);
    }

    pub fn compilePage(
        self: *Compiler,
        allocator: Allocator,
        state: *core.DocumentState,
        prepared_page: *const core.prepared.PreparedPage,
        layout: *const core.layout.Page,
        resources: *render_resources.Builder,
        fonts: *render_ir.FontBuilder,
    ) !render_ir.Page {
        try layout.validate();
        if (layout.page_id != prepared_page.page_id or layout.index != prepared_page.index) return error.InvalidPageLayoutInputs;
        try std.Io.checkCancel(self.io);
        const font_environment = self.font_environment orelse
            try render_text.fontEnvironmentSnapshot();
        try render_text.validateFontEnvironment(font_environment);
        const asset_cache_dir = try utils.render_cache.nativePath(allocator, self.options.cache_dir);
        defer allocator.free(asset_cache_dir);
        var synthetic_font_detected = false;
        var draw_context = DrawContext{
            .allocator = allocator,
            .io = self.io,
            .asset_base_dir = if (state.asset_base_dir.len == 0) "." else state.asset_base_dir,
            .cache_dir = asset_cache_dir,
            .highlight_languages = self.options.highlight_languages,
            .text_cache = self.options.text_cache,
            .highlight_cache = self.options.highlight_cache,
            .resource_cache = self.options.resource_cache,
            .latex_references = self.latex_references,
            .synthetic_font_detected = &synthetic_font_detected,
        };

        const commands = try buildObjectCommands(allocator, state, prepared_page, layout);
        defer allocator.free(commands);
        const compilation = PageCompilation{
            .compiler = self,
            .draw_context = &draw_context,
            .state = state,
            .prepared_page = prepared_page,
            .commands = commands,
            .font_environment = font_environment,
        };
        return compilation.compile(resources, fonts);
    }
};

// Borrows the page inputs and drawing environment for this compilation.
const PageCompilation = struct {
    compiler: *Compiler,
    draw_context: *DrawContext,
    state: *core.DocumentState,
    prepared_page: *const core.prepared.PreparedPage,
    commands: []ObjectCommand,
    font_environment: render_text.FontEnvironment,

    fn compile(self: *const PageCompilation, resources: *render_resources.Builder, fonts: *render_ir.FontBuilder) !render_ir.Page {
        const cache = self.compiler.options.page_cache orelse return self.build(resources, fonts);
        const started = utils.profile.start();
        const key = try self.cacheKey();
        if (try cache.materialize(key, self.draw_context.allocator, self.compiler.io, resources, fonts)) |page| {
            utils.profile.recordRenderPage(true, started);
            return page;
        }
        const page = try self.buildCached(cache, key, resources, fonts);
        utils.profile.recordRenderPage(false, started);
        return page;
    }

    fn build(self: *const PageCompilation, resources: *render_resources.Builder, fonts: *render_ir.FontBuilder) !render_ir.Page {
        return buildRenderPage(self.compiler, self.draw_context, self.state, self.prepared_page.page_id, self.prepared_page.index, self.prepared_page.background, self.commands, resources, fonts);
    }

    fn cacheKey(self: *const PageCompilation) !u64 {
        const allocator = self.draw_context.allocator;
        return fingerprint.renderPageKey(
            .{
                .allocator = allocator,
                .io = self.compiler.io,
                .asset_base_dir = self.draw_context.asset_base_dir,
                .cache_dir = self.draw_context.cache_dir,
                .resource_cache = self.compiler.options.resource_cache,
                .latex_references = self.compiler.latex_references,
                .font_environment = self.font_environment.id,
            },
            render_page_cache_version,
            self.prepared_page.page_id,
            self.prepared_page.index,
            self.prepared_page.background,
            self.compiler.options.highlight_languages,
            self.commands,
        );
    }

    fn buildCached(self: *const PageCompilation, cache: *PageCache, key: u64, resources: *render_resources.Builder, fonts: *render_ir.FontBuilder) !render_ir.Page {
        const allocator = self.draw_context.allocator;
        var local_resources = render_resources.Builder{ .cache = self.compiler.options.resource_cache };
        defer local_resources.deinit(allocator);
        var local_fonts = render_ir.FontBuilder{};
        defer local_fonts.deinit(allocator);
        var page = try self.build(&local_resources, &local_fonts);
        var page_live = true;
        errdefer if (page_live) page.deinit(allocator);
        const source_dependencies = try local_resources.sourceDependencies(allocator, self.compiler.io);
        defer render_resources.deinitSourceDependencies(allocator, source_dependencies);
        var resource_graph = try local_resources.take(allocator);
        defer resource_graph.deinit(allocator);
        var font_catalog = try local_fonts.take(allocator);
        defer font_catalog.deinit(allocator);
        try render_text.validateFontEnvironment(self.font_environment);
        const cached = if (self.draw_context.synthetic_font_detected.?.*)
            false
        else
            try cache.put(
                key,
                allocator,
                &page,
                &resource_graph,
                source_dependencies,
                &font_catalog,
            );
        if (!cached) {
            try mergeUncachedPage(
                allocator,
                self.compiler.io,
                &resource_graph,
                &font_catalog,
                resources,
                fonts,
            );
            return page;
        }
        page.deinit(allocator);
        page_live = false;
        const materialized = (try cache.materialize(key, allocator, self.compiler.io, resources, fonts)) orelse return error.InvalidRenderPageCache;
        return materialized;
    }
};

pub const PageCache = page_cache.Cache;

fn mergeUncachedPage(
    allocator: Allocator,
    io: std.Io,
    resource_graph: *const render_ir.ResourceGraph,
    font_catalog: *const render_ir.FontCatalog,
    resources: *render_resources.Builder,
    fonts: *render_ir.FontBuilder,
) !void {
    for (resource_graph.entries) |*resource| {
        const added = try resources.addResource(allocator, io, resource);
        if (!std.mem.eql(u8, &added, &resource.id)) return error.InvalidRenderPageCache;
    }
    for (font_catalog.instances) |*font| {
        const added = try fonts.add(allocator, io, font.spec());
        if (!std.mem.eql(u8, &added, &font.id)) return error.InvalidRenderPageCache;
    }
}

fn buildObjectCommands(
    allocator: Allocator,
    state: *core.DocumentState,
    page_unit: *const core.prepared.PreparedPage,
    layout: *const core.layout.Page,
) ![]ObjectCommand {
    var commands = std.ArrayList(ObjectCommand).empty;
    errdefer commands.deinit(allocator);
    try commands.ensureTotalCapacity(allocator, page_unit.objects.len);
    for (page_unit.objects) |*object| {
        const node = state.getNode(object.node_id) orelse continue;
        if (node.kind != .object or !object.attached or !state.isDrawn(node.id)) continue;
        if ((state.parentPageOf(node.id) orelse continue) != page_unit.page_id) continue;
        commands.appendAssumeCapacity(initObjectCommand(page_unit.page_id, node, object, layout.frameOf(node.id) orelse return error.MissingObjectLayout));
    }
    return try commands.toOwnedSlice(allocator);
}

fn initObjectCommand(
    page_id: core.NodeId,
    node: *const core.Node,
    object: *const core.prepared.PreparedObject,
    frame: Frame,
) ObjectCommand {
    return .{
        .page_id = page_id,
        .node_id = node.id,
        .frame = frame,
        .content = object.content,
        .content_provenance = object.content_provenance,
        .link_id = object.link_id,
        .render = object.render,
        .parse_mode = object.parse_mode,
        .markdown_doc = object.markdownDocument(),
        .text_layout = object.textLayout(),
        .asset_deps = object.asset_deps,
        .latex_preamble = object.latex_preamble,
        .latex_engine = object.latex_engine,
        .latex_kind = .body,
        .origin = object.origin,
        .payload_kind = object.payload_kind,
    };
}

fn spanCString(ptr: [*c]const u8) []const u8 {
    if (ptr == null) return "unknown";
    const sentinel: [*:0]const u8 = @ptrCast(ptr);
    return std.mem.span(sentinel);
}

fn collectPreparedPagePreloadTasks(ctx: *DrawContext, pages: *const core.prepared.PreparedPages) ![]PreloadTask {
    var tasks = std.ArrayList(PreloadTask).empty;
    errdefer {
        freePreloadTasks(ctx.allocator, tasks.items);
        tasks.deinit(ctx.allocator);
    }

    var seen = std.StringHashMap(usize).init(ctx.allocator);
    defer {
        var key_it = seen.keyIterator();
        while (key_it.next()) |key| ctx.allocator.free(key.*);
        seen.deinit();
    }

    var deps = std.ArrayList(usize).empty;
    defer deps.deinit(ctx.allocator);

    for (pages.pages) |*page| {
        for (page.objects) |*object| {
            if (!object.attached or object.asset_deps.len == 0) continue;
            deps.clearRetainingCapacity();
            const target = preparedObjectDiagnosticTarget(page.page_id, object);
            try collectPreparedObjectPreloads(ctx, object, target, &tasks, &seen, &deps);
        }
    }

    return try tasks.toOwnedSlice(ctx.allocator);
}

fn collectPreparedObjectPreloads(
    ctx: *DrawContext,
    object: *const core.prepared.PreparedObject,
    target: RenderDiagnosticTarget,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    deps: *std.ArrayList(usize),
) !void {
    for (object.asset_deps) |dep| {
        const dep_target = targetWithContentSpan(target, dep.content_start, dep.content_end);
        switch (dep.kind) {
            .inline_math, .display_math => {
                const kind: LatexFragmentKind = if (dep.kind == .display_math) .display_math else .inline_math;
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = object.latex_preamble,
                    .engine = object.latex_engine,
                    .kind = kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .latex_body => {
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = object.latex_preamble,
                    .engine = object.latex_engine,
                    .kind = .body,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .icon => try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .icon = .{
                .source = try ctx.allocator.dupe(u8, dep.source),
                .target = dep_target,
            } }),
            .vector_pdf => {
                const source = try artifacts.resolveAssetPath(artifactContext(ctx), dep.source);
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = dep_target,
                } });
            },
            .raster_asset => {},
        }
    }
}

fn preparedObjectDiagnosticTarget(page_id: core.NodeId, object: *const core.prepared.PreparedObject) RenderDiagnosticTarget {
    return .{
        .page_id = page_id,
        .node_id = object.node_id,
        .origin = object.origin,
        .payload_kind = object.payload_kind,
        .content_provenance = object.content_provenance,
    };
}

fn collectObjectPreloads(
    ctx: *DrawContext,
    command: *const ObjectCommand,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
) !void {
    const target = objectDiagnosticTarget(command);
    if (command.asset_deps.len != 0) {
        try collectAssetDepsForPlan(ctx, command, target, tasks, seen, page_deps);
        if (command.render.kind() == .text or command.render.kind() == .latex or command.render.kind() == .vector_asset) return;
    } else if (command.render.kind() == .text) {
        return;
    }
    switch (command.render.kind()) {
        .text => {},
        .latex => {
            if (command.latex_kind == .body) try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                .source = command.content,
                .preamble = command.latex_preamble,
                .engine = command.latex_engine,
                .kind = command.latex_kind,
                .target = targetWithContentSpan(target, 0, command.content.len),
            }).clone(ctx.allocator) });
        },
        .vector_asset => {
            const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
            if (isPdfAssetOp(command)) {
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = targetWithContentSpan(target, 0, command.content.len),
                } });
            } else {
                ctx.allocator.free(source);
            }
        },
        .raster_asset => {
            const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
            if (std.ascii.eqlIgnoreCase(std.fs.path.extension(source), ".svg")) {
                ctx.allocator.free(source);
            } else {
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .raster = .{
                    .source = source,
                    .target = targetWithContentSpan(target, 0, command.content.len),
                } });
            }
        },
        .code, .vector_path, .chrome_only => {},
    }
}

fn collectAssetDepsForPlan(
    ctx: *DrawContext,
    command: *const ObjectCommand,
    target: RenderDiagnosticTarget,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
) !void {
    for (command.asset_deps) |dep| {
        const dep_target = targetWithContentSpan(target, dep.content_start, dep.content_end);
        switch (dep.kind) {
            .inline_math, .display_math => {
                const kind: LatexFragmentKind = if (dep.kind == .display_math) .display_math else .inline_math;
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = command.latex_preamble,
                    .engine = command.latex_engine,
                    .kind = kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .latex_body => {
                if (command.latex_kind == .body) try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = command.latex_preamble,
                    .engine = command.latex_engine,
                    .kind = command.latex_kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .icon => try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .icon = .{
                .source = try ctx.allocator.dupe(u8, dep.source),
                .target = dep_target,
            } }),
            .vector_pdf => {
                const source = try artifacts.resolveAssetPath(artifactContext(ctx), dep.source);
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = dep_target,
                } });
            },
            .raster_asset => {},
        }
    }
}

fn objectDiagnosticTarget(command: *const ObjectCommand) RenderDiagnosticTarget {
    return .{
        .page_id = command.page_id,
        .node_id = command.node_id,
        .origin = command.origin,
        .payload_kind = command.payload_kind,
        .content_provenance = command.content_provenance,
    };
}

fn targetWithContentSpan(target: RenderDiagnosticTarget, start: usize, end: usize) RenderDiagnosticTarget {
    var refined = target;
    refined.content_start = start;
    refined.content_end = end;
    return refined;
}

// Consumes task on success and failure. Reserve all containers before transfer.
fn registerPlanPreloadTask(
    ctx: *DrawContext,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
    task: PreloadTask,
) !void {
    var transferred = false;
    defer if (!transferred) freePreloadTask(ctx.allocator, task);
    const key = try preloadTaskKey(ctx, task);
    defer if (!transferred) ctx.allocator.free(key);
    if (seen.get(key)) |existing_index| {
        try appendUniqueIndex(ctx.allocator, page_deps, existing_index);
        return;
    }
    try seen.ensureUnusedCapacity(1);
    try tasks.ensureUnusedCapacity(ctx.allocator, 1);
    try page_deps.ensureUnusedCapacity(ctx.allocator, 1);

    const index = tasks.items.len;
    seen.putAssumeCapacityNoClobber(key, index);
    tasks.appendAssumeCapacity(task);
    page_deps.appendAssumeCapacity(index);
    transferred = true;
}

fn appendUniqueIndex(allocator: Allocator, values: *std.ArrayList(usize), value: usize) !void {
    for (values.items) |existing| {
        if (existing == value) return;
    }
    try values.append(allocator, value);
}

fn addPreloadRenderDiagnostic(state: anytype, task: PreloadTask, err: anyerror, failure: ?*const CommandFailure) !void {
    const target = preloadTaskTarget(task);
    try addTargetedRenderDiagnostic(state, target, preloadTaskLabel(task), err, failure);
}

fn addTargetedRenderDiagnostic(
    state: anytype,
    target: RenderDiagnosticTarget,
    label: []const u8,
    err: anyerror,
    failure: ?*const CommandFailure,
) !void {
    var resolved_target = target;
    if (failure) |detail| {
        if (detail.content_start) |start| {
            if (detail.content_end) |end| resolved_target = targetWithContentSpan(resolved_target, start, end);
        }
    }
    const origin = preloadTaskDiagnosticOrigin(resolved_target);
    var detail_buffer: [512]u8 = undefined;
    const recorded_message = if (failure) |value| value.message else null;
    const font_diagnostic = render_text.diagnosticForError(err);
    const detail = recorded_message orelse
        (if (font_diagnostic) |report| report.message else null) orelse
        renderFailureDiagnosticMessage(&detail_buffer, err);
    const reason = if (recorded_message != null and err == error.InvalidPdfResource)
        try std.fmt.allocPrint(state.allocator, "{s}: {s}; {s}", .{ label, renderFailureDiagnosticMessage(&detail_buffer, err), detail })
    else
        try std.fmt.allocPrint(state.allocator, "{s}: {s}", .{ label, detail });
    try state.addRenderDiagnostic(.@"error", resolved_target.page_id, resolved_target.node_id, origin, .{
        .render_failed = .{
            .reason = reason,
            .cause_code = if (font_diagnostic) |report| report.code else @errorName(err),
            .payload_kind = resolved_target.payload_kind,
        },
    });
}

pub fn addFontFaceSubstitutionWarning(
    state: *core.DocumentState,
    page_id: ?core.NodeId,
    node_id: ?core.NodeId,
    origin: ?core.SourceOrigin,
    failure: ?*const render_text.SyntheticFontFailure,
) !void {
    var message_buffer: [1024]u8 = undefined;
    const message = if (failure) |detail|
        render_text.formatSyntheticFontWarning(&message_buffer, detail)
    else
        render_text.genericSyntheticFontWarning();
    for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.phase != .render or diagnostic.severity != .warning) continue;
        const existing = switch (diagnostic.data) {
            .user_report => |report| if (std.mem.eql(u8, report.code, "FontFaceSubstituted")) report.message else continue,
            else => continue,
        };
        if (std.mem.eql(u8, existing, message)) return;
    }
    const owned_message = try state.allocator.dupe(u8, message);
    try state.addRenderDiagnostic(.warning, page_id, node_id, origin, .{
        .user_report = .{ .code = "FontFaceSubstituted", .message = owned_message },
    });
}

fn renderFailureDiagnosticMessage(buffer: []u8, err: anyerror) []const u8 {
    return switch (err) {
        error.ImageDecodeFailed => "ImageDecodeFailed: could not decode the image; verify that its contents match a supported image format",
        error.AssetConversionFailed => "AssetConversionFailed: could not convert the asset; verify the input and the required external tool",
        error.InvalidPdfCache => "InvalidPdfCache: a generated or cached PDF artifact is invalid; verify the LaTeX or PDF input, then run 'ss cache clear' if the failure persists",
        error.InvalidFontAwesomeIcon => "InvalidFontAwesomeIcon: the icon name is not in the bundled catalog; choose a valid fa-solid, fa-regular, or fa-brands icon",
        error.UnsupportedAssetType => "UnsupportedAssetType: this object cannot render the asset type; use image! for images and pdf! for PDF files",
        error.InvalidRasterResource => "InvalidRasterResource: the file is not a valid raster image; verify its contents and use pdf! for PDF files",
        error.InvalidSvgResource => "InvalidSvgResource: the file is not a valid SVG with usable intrinsic dimensions; repair or replace the SVG",
        error.InvalidPdfResource => "InvalidPdfResource: the file is not a readable PDF or the requested page is unavailable; verify the PDF and page number; use image! for images and pdf! for PDF files",
        error.ResourceChangedDuringRead => "ResourceChangedDuringRead: the asset changed repeatedly while it was being read; wait for the writer to finish and retry",
        error.UnknownTreeSitterLanguage => "UnknownTreeSitterLanguage: the configured parser is unavailable; select a supported built-in parser in ss.toml",
        error.TreeSitterParserCreateFailed => "TreeSitterParserCreateFailed: could not initialize syntax highlighting; retry or disable highlighting for this language",
        error.TreeSitterLanguageRejected => "TreeSitterLanguageRejected: the bundled parser is incompatible with the tree-sitter runtime; reinstall or update ss",
        error.TreeSitterParseFailed => "TreeSitterParseFailed: tree-sitter could not create a syntax tree; retry or disable highlighting for this language",
        error.TreeSitterQueryFailed => "TreeSitterQueryFailed: the highlight query is invalid; fix the query file or select a built-in query",
        error.TreeSitterQueryCursorCreateFailed => "TreeSitterQueryCursorCreateFailed: could not initialize the syntax highlighter; retry or disable highlighting for this language",
        else => utils.err.formatErrorReason(buffer, err),
    };
}

fn preloadTaskDiagnosticOrigin(target: RenderDiagnosticTarget) ?core.SourceOrigin {
    if (target.content_start) |start| {
        if (target.content_end) |end| {
            if (core.ContentProvenance.originForSpan(target.content_provenance, start, end)) |origin| return origin;
        }
    }
    return target.origin;
}

fn addObjectCommandDiagnostic(state: anytype, command: *const ObjectCommand, err: anyerror, failure: ?*const CommandFailure) !void {
    try addTargetedRenderDiagnostic(state, objectCommandDiagnosticTarget(command), objectCommandLabel(command), err, failure);
}

fn addObjectFontSubstitutionWarning(state: *core.DocumentState, command: *const ObjectCommand, failure: *const CommandFailure) !void {
    var target = objectCommandDiagnosticTarget(command);
    if (failure.content_start) |start| {
        if (failure.content_end) |end| target = targetWithContentSpan(target, start, end);
    }
    const origin = preloadTaskDiagnosticOrigin(target);
    const synthetic_font = if (failure.text_failure.synthetic_font) |*detail| detail else null;
    try addFontFaceSubstitutionWarning(state, target.page_id, target.node_id, origin, synthetic_font);
}

fn addMeasurementRenderDiagnostic(ctx: *DrawContext, state: anytype, command: *const ObjectCommand, err: anyerror, failure: ?*const CommandFailure) !void {
    var tasks = std.ArrayList(PreloadTask).empty;
    defer {
        freePreloadTasks(ctx.allocator, tasks.items);
        tasks.deinit(ctx.allocator);
    }
    var seen = std.StringHashMap(usize).init(ctx.allocator);
    defer {
        var key_it = seen.keyIterator();
        while (key_it.next()) |key| ctx.allocator.free(key.*);
        seen.deinit();
    }
    var page_deps = std.ArrayList(usize).empty;
    defer page_deps.deinit(ctx.allocator);

    collectObjectPreloads(ctx, command, &tasks, &seen, &page_deps) catch {
        try addObjectCommandDiagnostic(state, command, err, failure);
        return;
    };

    for (tasks.items) |task| {
        var target = CommandFailure{ .allocator = state.allocator };
        defer target.deinit();
        var diagnostic_ctx = ctx.*;
        diagnostic_ctx.command_failure = &target;
        preloadOne(&diagnostic_ctx, task) catch |task_err| {
            try addPreloadRenderDiagnostic(state, task, task_err, &target);
            return;
        };
    }

    try addObjectCommandDiagnostic(state, command, err, failure);
}

fn objectCommandDiagnosticTarget(command: *const ObjectCommand) RenderDiagnosticTarget {
    const target = objectDiagnosticTarget(command);
    return switch (command.render.kind()) {
        .latex, .vector_asset, .raster_asset => targetWithContentSpan(target, 0, command.content.len),
        else => target,
    };
}

fn objectCommandLabel(command: *const ObjectCommand) []const u8 {
    return switch (command.render.kind()) {
        .text => "text object",
        .code => "code block",
        .chrome_only => "object chrome",
        .vector_path => "vector path object",
        .latex => "LaTeX fragment",
        .vector_asset => "vector asset",
        .raster_asset => "raster asset",
    };
}

fn profileRenderMeasureKind(kind: RenderKind) utils.profile.RenderMeasureKind {
    return switch (kind) {
        .text => .text,
        .code => .code,
        .latex => .latex,
        .vector_asset => .vector_asset,
        .raster_asset => .raster_asset,
        .vector_path => .shape,
        .chrome_only => .chrome_only,
    };
}

fn preloadTaskTarget(task: PreloadTask) RenderDiagnosticTarget {
    return switch (task) {
        .latex => |latex| latex.target,
        .icon => |icon| icon.target,
        .vector_pdf => |asset| asset.target,
        .raster => |raster| raster.target,
    };
}

fn preloadTaskLabel(task: PreloadTask) []const u8 {
    return switch (task) {
        .latex => "LaTeX fragment",
        .icon => "icon",
        .vector_pdf => "PDF asset",
        .raster => "raster asset",
    };
}

fn profilePreloadKind(task: PreloadTask) utils.profile.ArtifactKind {
    return switch (task) {
        .latex => .latex,
        .icon => .icon,
        .vector_pdf => .vector_pdf,
        .raster => .raster,
    };
}

fn countCachedPreloadTasks(cached: []const bool) usize {
    var count: usize = 0;
    for (cached) |value| {
        if (value) count += 1;
    }
    return count;
}

fn preloadLatexTaskBatches(
    ctx: *DrawContext,
    tasks: []const PreloadTask,
    cached: []bool,
    progress: ?Progress,
    completed: *usize,
) !void {
    var groups = std.ArrayList(LatexBatchGroup).empty;
    var group_indices = std.StringHashMap(usize).init(ctx.allocator);
    defer group_indices.deinit();
    defer {
        for (groups.items) |*group| group.deinit(ctx.allocator);
        groups.deinit(ctx.allocator);
    }

    for (tasks, 0..) |task, index| {
        if (cached[index]) continue;
        const latex = switch (task) {
            .latex => |value| value,
            else => continue,
        };

        const out = try artifacts.cachedLatexPath(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind, "ref");
        var out_owned = true;
        errdefer if (out_owned) ctx.allocator.free(out);
        const key = try latexBatchGroupKey(ctx, latex.preamble, latex.engine);
        var key_owned = true;
        errdefer if (key_owned) ctx.allocator.free(key);

        if (group_indices.get(key)) |candidate_index| {
            ctx.allocator.free(key);
            key_owned = false;
            try groups.items[candidate_index].entries.append(ctx.allocator, .{
                .task_index = index,
                .source = latex.source,
                .preamble = latex.preamble,
                .engine = latex.engine,
                .kind = latex.kind,
                .out = out,
            });
            out_owned = false;
        } else {
            try groups.append(ctx.allocator, .{ .key = key });
            key_owned = false;
            const candidate_index = groups.items.len - 1;
            try group_indices.put(groups.items[candidate_index].key, candidate_index);
            try groups.items[candidate_index].entries.append(ctx.allocator, .{
                .task_index = index,
                .source = latex.source,
                .preamble = latex.preamble,
                .engine = latex.engine,
                .kind = latex.kind,
                .out = out,
            });
            out_owned = false;
        }
    }

    for (groups.items) |group| {
        if (group.entries.items.len == 0) continue;
        const document_entries = try latexDocumentEntries(ctx.allocator, group.entries.items);
        defer ctx.allocator.free(document_entries);
        var start: usize = 0;
        while (start < group.entries.items.len) {
            const end = latex_document.batchChunkEnd(document_entries, start);
            const chunk = group.entries.items[start..end];
            const profile_build = utils.profile.start();
            try preloadLatexBatchGroup(ctx, chunk, progress, completed, tasks.len);
            utils.profile.recordArtifactBuildMany(.latex, chunk.len, profile_build);
            for (chunk) |entry| cached[entry.task_index] = true;
            start = end;
        }
    }
}

fn latexBatchGroupKey(ctx: *DrawContext, preamble: []const u8, engine: LatexEngine) ![]u8 {
    var hasher = std.hash.Wyhash.init(0);
    hashString(&hasher, native_artifact_cache_version);
    hashString(&hasher, "latex-batch");
    hashString(&hasher, @tagName(engine));
    hashString(&hasher, preamble);
    return std.fmt.allocPrint(ctx.allocator, "{x}", .{hasher.final()});
}

fn preloadLatexBatchGroup(
    ctx: *DrawContext,
    entries: []const LatexBatchEntry,
    progress: ?Progress,
    completed: *usize,
    total: usize,
) !void {
    if (entries.len == 0) return;
    const batch = try ctx.allocator.alloc(artifacts.BatchEntry, entries.len);
    defer ctx.allocator.free(batch);
    for (entries, batch) |entry, *target| target.* = .{ .source = entry.source, .kind = entry.kind, .out = entry.out };
    try artifacts.renderLatexBatch(artifactContext(ctx), batch, entries[0].preamble, entries[0].engine);
    completed.* += entries.len;
    if (progress) |p| p.artifactCompleted(p.context, completed.*, total);
}

fn executePreloadTaskList(
    ctx: *DrawContext,
    tasks: []const PreloadTask,
    cached: []bool,
    miss_count: usize,
    options: Options,
    progress: ?Progress,
) !void {
    if (tasks.len == 0 or miss_count == 0) return;
    var completed = tasks.len - miss_count;
    try preloadLatexTaskBatches(ctx, tasks, cached, progress, &completed);

    const remaining_miss_count = tasks.len - countCachedPreloadTasks(cached);
    if (remaining_miss_count == 0) return;

    const initial_done = tasks.len - remaining_miss_count;
    const worker_count = preloadWorkerCount(tasks.len, remaining_miss_count, options);
    if (worker_count <= 1) return executePreloadTaskListSequential(ctx, tasks, cached, initial_done, progress);

    var work = PreloadWork{
        .plan = tasks,
        .cached = cached,
        .completed = .init(initial_done),
        .io = ctx.io,
        .asset_base_dir = ctx.asset_base_dir,
        .cache_dir = ctx.cache_dir,
        .highlight_languages = ctx.highlight_languages,
    };

    var threads = try ctx.allocator.alloc(std.Thread, worker_count);
    defer ctx.allocator.free(threads);

    var started: usize = 0;
    var joined = false;
    errdefer {
        if (!joined) {
            work.failed.store(true, .seq_cst);
            for (threads[0..started]) |thread| thread.join();
        }
    }

    while (started < worker_count) : (started += 1) {
        threads[started] = try utils.profile.spawn(.{}, preloadTaskWorker, .{&work});
    }

    var last_done: usize = initial_done;
    while (!work.failed.load(.seq_cst) and work.completed.load(.acquire) < tasks.len) {
        const done = work.completed.load(.acquire);
        if (progress) |p| {
            if (done != last_done) {
                p.artifactCompleted(p.context, done, tasks.len);
                last_done = done;
            }
        }
        std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }

    for (threads[0..started]) |thread| thread.join();
    joined = true;

    if (progress) |p| {
        const done = work.completed.load(.acquire);
        if (done != last_done) p.artifactCompleted(p.context, done, tasks.len);
    }

    if (work.failed.load(.seq_cst)) return NativePdfError.AssetConversionFailed;
}

fn executePreloadTaskListSequential(
    ctx: *DrawContext,
    tasks: []const PreloadTask,
    cached: []const bool,
    initial_done: usize,
    progress: ?Progress,
) !void {
    var done = initial_done;
    for (tasks, 0..) |task, index| {
        if (cached[index]) continue;
        const profile_build = utils.profile.start();
        preloadOne(ctx, task) catch |err| {
            utils.profile.recordArtifactBuild(profilePreloadKind(task), profile_build);
            return err;
        };
        utils.profile.recordArtifactBuild(profilePreloadKind(task), profile_build);
        done += 1;
        if (progress) |p| p.artifactCompleted(p.context, done, tasks.len);
    }
}

fn preloadTaskWorker(work: *PreloadWork) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();

    while (!work.failed.load(.monotonic)) {
        const index = work.next.fetchAdd(1, .monotonic);
        if (index >= work.plan.len) break;
        if (work.cached[index]) continue;
        var ctx = DrawContext{
            .allocator = arena.allocator(),
            .io = work.io,
            .asset_base_dir = work.asset_base_dir,
            .cache_dir = work.cache_dir,
            .highlight_languages = work.highlight_languages,
        };
        const profile_build = utils.profile.start();
        preloadOne(&ctx, work.plan[index]) catch {
            utils.profile.recordArtifactBuild(profilePreloadKind(work.plan[index]), profile_build);
            work.failed.store(true, .seq_cst);
            break;
        };
        utils.profile.recordArtifactBuild(profilePreloadKind(work.plan[index]), profile_build);
        _ = work.completed.fetchAdd(1, .release);
        _ = arena.reset(.retain_capacity);
    }
}

fn collectPreloadTaskDiagnostics(
    ctx: *DrawContext,
    state: *core.DocumentState,
    tasks: []const PreloadTask,
    cached: []const bool,
) !void {
    for (tasks, 0..) |task, index| {
        if (cached[index]) continue;
        if (preloadTaskCached(ctx, task) catch false) continue;
        var target = CommandFailure{ .allocator = state.allocator };
        defer target.deinit();
        var diagnostic_ctx = ctx.*;
        diagnostic_ctx.command_failure = &target;
        preloadOne(&diagnostic_ctx, task) catch |err| {
            try addPreloadRenderDiagnostic(state, task, err, &target);
        };
    }
}

fn buildRenderPage(
    compiler: *Compiler,
    parent_ctx: *DrawContext,
    state: *core.DocumentState,
    page_id: core.NodeId,
    page_index: usize,
    background: core.render_paint.VectorFillPaint,
    commands: []ObjectCommand,
    resources: *render_resources.Builder,
    fonts: *render_ir.FontBuilder,
) !render_ir.Page {
    var page = render_ir.Page{
        .page_id = page_id,
        .index = page_index,
        .width = Defaults.width,
        .height = Defaults.height,
    };
    errdefer page.deinit(parent_ctx.allocator);
    try page.items.ensureTotalCapacity(parent_ctx.allocator, commands.len + 1);

    var ctx = DrawContext{
        .allocator = parent_ctx.allocator,
        .io = parent_ctx.io,
        .asset_base_dir = parent_ctx.asset_base_dir,
        .cache_dir = parent_ctx.cache_dir,
        .highlight_languages = parent_ctx.highlight_languages,
        .text_cache = parent_ctx.text_cache,
        .highlight_cache = parent_ctx.highlight_cache,
        .resource_cache = parent_ctx.resource_cache,
        .latex_references = parent_ctx.latex_references,
        .command_failure = parent_ctx.command_failure,
        .synthetic_font_detected = parent_ctx.synthetic_font_detected,
        .emitter = .{
            .page = &page,
            .resources = resources,
            .fonts = fonts,
            .io = parent_ctx.io,
            .text_cache = parent_ctx.text_cache,
        },
    };

    // Pages are white paper: an opaque solid background replaces the white,
    // and any other visible background paints over it.
    const page_rect: render_ir.Rect = .{ .x = 0, .y = 0, .width = Defaults.width, .height = Defaults.height };
    const solid_background = if (background.isVisible()) background.opaqueSolidColor() else null;
    try activeEmitter(&ctx).fillRect(ctx.allocator, page_rect, solid_background orelse Color{ .r = 1, .g = 1, .b = 1 });
    if (solid_background == null and background.isVisible()) try paintRect(&ctx, page_rect, 0, background, null);

    var links = std.ArrayList(LinkAnnotation).empty;
    defer links.deinit(ctx.allocator);
    defer deinitLinkAnnotations(ctx.allocator, links.items);
    try links.ensureTotalCapacity(ctx.allocator, commands.len);
    var destinations = std.ArrayList(DestinationAnnotation).empty;
    defer destinations.deinit(ctx.allocator);
    defer deinitDestinationAnnotations(ctx.allocator, destinations.items);
    try destinations.ensureTotalCapacity(ctx.allocator, commands.len);
    ctx.link_annotations = &links;
    ctx.destinations = &destinations;

    for (commands) |*command| {
        if (command.render.kind() == .chrome_only) try drawObjectCommandIntoIrWithDiagnostic(compiler, &ctx, state, command);
    }
    for (commands) |*command| {
        if (command.render.kind() != .chrome_only) try drawObjectCommandIntoIrWithDiagnostic(compiler, &ctx, state, command);
    }

    for (destinations.items) |destination| {
        try page.appendDestination(ctx.allocator, destination.name, .{ .x = destination.x, .y = destination.y });
    }
    for (links.items) |link| {
        try page.appendLink(
            ctx.allocator,
            if (link.kind == .uri) .uri else .destination,
            link.target,
            .{ .x = link.x, .y = link.y, .width = link.width, .height = link.height },
        );
        page.content.owned.links.items[page.content.owned.links.items.len - 1].text_item = link.text_item;
    }

    return page;
}

fn drawObjectCommandIntoIrWithDiagnostic(
    compiler: *Compiler,
    ctx: *DrawContext,
    state: *core.DocumentState,
    command: *const ObjectCommand,
) !void {
    var failure = CommandFailure{ .allocator = ctx.allocator };
    defer failure.deinit();
    const previous_failure = ctx.command_failure;
    ctx.command_failure = &failure;
    defer ctx.command_failure = previous_failure;

    drawObjectCommandIntoIr(ctx, command) catch |err| {
        if (err == error.Canceled or render_text.diagnosticForError(err) != null) return err;
        compiler.diagnostic_mutex.lockUncancelable(compiler.io);
        defer compiler.diagnostic_mutex.unlock(compiler.io);
        try addObjectCommandDiagnostic(state, command, err, &failure);
        return err;
    };
    if (failure.text_failure.synthetic_font != null) {
        if (ctx.synthetic_font_detected) |detected| detected.* = true;
        compiler.diagnostic_mutex.lockUncancelable(compiler.io);
        defer compiler.diagnostic_mutex.unlock(compiler.io);
        try addObjectFontSubstitutionWarning(state, command, &failure);
    }
}

fn drawObjectCommandIntoIr(ctx: *DrawContext, command: *const ObjectCommand) !void {
    const emitter = activeEmitter(ctx);
    const previous_node_id = emitter.replaceNodeId(command.node_id);
    defer _ = emitter.replaceNodeId(previous_node_id);
    try drawObjectCommand(ctx, command);
}

fn isPdfAssetOp(command: *const ObjectCommand) bool {
    return command.render.kind() == .vector_asset and command.render.content.vector_asset.format == .pdf;
}

fn pdfAssetPlacement(ctx: *DrawContext, command: *const ObjectCommand, source: []const u8) !Frame {
    const content_frame = contentFrameForRender(command.frame, command.render);
    const size = try artifacts.pdfAssetSize(artifactContext(ctx), source, command.render.content.asset(), .pdf);
    return fittedImageFrame(content_frame, scaledAssetSize(size, command.render.content.asset()), assetAlignment(command.render.content.asset()));
}

fn deinitLinkAnnotations(allocator: Allocator, links: []const LinkAnnotation) void {
    for (links) |link| link.deinit(allocator);
}

fn deinitDestinationAnnotations(allocator: Allocator, destinations: []const DestinationAnnotation) void {
    for (destinations) |destination| destination.deinit(allocator);
}

fn drawObjectCommand(ctx: *DrawContext, command: *const ObjectCommand) !void {
    const previous_preamble = ctx.latex_preamble;
    const previous_engine = ctx.latex_engine;
    ctx.latex_preamble = command.latex_preamble;
    ctx.latex_engine = command.latex_engine;
    defer {
        ctx.latex_preamble = previous_preamble;
        ctx.latex_engine = previous_engine;
    }
    if (command.render.kind() == .text or
        command.render.kind() == .code or
        command.render.kind() == .latex or
        (command.render.kind() == .vector_asset and !isPdfAssetOp(command)) or
        command.render.kind() == .raster_asset)
    {
        var measurement = MeasurementScope.init(ctx);
        try measurement.beginCapturing();
        defer measurement.deinit();
        try drawObjectContent(ctx, command);
        const measured = try measurement.inkFrame();
        measurement.end();

        const visual_frame = expandFrameToMeasuredInk(command.frame, command.render, measured);
        try addDestination(ctx, command.link_id, visual_frame);
        try drawObjectChrome(ctx, visual_frame, command.render);
        try measurement.commitCapturedContent();
        return;
    }

    const visual_frame = if (isPdfAssetOp(command)) blk: {
        const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
        defer ctx.allocator.free(source);
        break :blk expandFrameToMeasuredInk(command.frame, command.render, try pdfAssetPlacement(ctx, command, source));
    } else command.frame;
    try addDestination(ctx, command.link_id, visual_frame);
    try drawObjectChrome(ctx, visual_frame, command.render);
    try drawObjectContent(ctx, command);
}

fn drawObjectContent(ctx: *DrawContext, command: *const ObjectCommand) !void {
    const content_frame = contentFrameForRender(command.frame, command.render);
    switch (command.render.content) {
        .text => |style| try drawTextCommand(ctx, command, content_frame, style),
        .code => |code| _ = try layoutCodeBlock(ctx, content_frame, command.content, code),
        .latex => |style| try drawLatexCommand(ctx, command, content_frame, style),
        .vector_asset => |style| try drawVectorAsset(ctx, content_frame, command.content, style),
        .raster_asset => |style| try drawRasterAsset(ctx, content_frame, command.content, style),
        .vector_path => |path| try drawVectorPathOp(ctx, content_frame, path),
        .chrome_only => {},
    }
}

fn expandFrameToMeasuredInk(frame: Frame, render: ResolvedRender, maybe_ink: ?Frame) Frame {
    return core.LayoutBounds.expandFrame(frame, render.chrome.pad_x, render.chrome.pad_y, if (maybe_ink) |ink|
        inkBoundsFromFrame(ink, frame.x, frame.y + frame.height)
    else
        null);
}

const MeasurementScope = struct {
    ctx: *DrawContext,
    previous_links: ?*std.ArrayList(LinkAnnotation),
    previous_destinations: ?*std.ArrayList(DestinationAnnotation),
    previous_emitter: ?render_emitter.Emitter,
    previous_measurement_bounds: ?*MeasurementBounds,
    previous_capture_measurement_content: bool,
    active: bool = false,
    bounds: MeasurementBounds = .{},
    page: render_ir.Page = .{
        .page_id = 0,
        .index = 0,
        .width = Defaults.width,
        .height = Defaults.height,
    },
    resources: render_resources.Builder = .{},
    fonts: render_ir.FontBuilder = .{},
    links: std.ArrayList(LinkAnnotation) = .empty,
    destinations: std.ArrayList(DestinationAnnotation) = .empty,

    fn init(ctx: *DrawContext) MeasurementScope {
        return .{
            .ctx = ctx,
            .previous_links = ctx.link_annotations,
            .previous_destinations = ctx.destinations,
            .previous_emitter = ctx.emitter,
            .previous_measurement_bounds = ctx.measurement_bounds,
            .previous_capture_measurement_content = ctx.capture_measurement_content,
        };
    }

    fn begin(self: *MeasurementScope) !void {
        try self.beginWithCapture(false);
    }

    fn beginCapturing(self: *MeasurementScope) !void {
        try self.beginWithCapture(true);
    }

    fn beginWithCapture(self: *MeasurementScope, capture_content: bool) !void {
        const resources = if (self.previous_emitter) |*emitter| emitter.resources else &self.resources;
        const fonts = if (self.previous_emitter) |*emitter| emitter.fonts else &self.fonts;
        self.ctx.emitter = .{
            .page = &self.page,
            .resources = resources,
            .fonts = fonts,
            .io = self.ctx.io,
            .text_cache = if (self.previous_emitter) |emitter| emitter.text_cache else self.ctx.text_cache,
            .node_id = if (self.previous_emitter) |emitter| emitter.node_id else null,
        };
        self.ctx.link_annotations = &self.links;
        self.ctx.destinations = &self.destinations;
        self.ctx.measurement_bounds = &self.bounds;
        self.ctx.capture_measurement_content = capture_content;
        self.active = true;
    }

    fn inkFrame(self: *MeasurementScope) !?Frame {
        if (self.active and self.ctx.capture_measurement_content) {
            for (self.page.items.items) |item| self.bounds.include(item.header().ink_bounds);
        }
        const ink = self.bounds.ink orelse return null;
        return .{
            .x = @floatCast(ink.x),
            .y = @floatCast(Defaults.height - ink.y - ink.height),
            .width = @floatCast(ink.width),
            .height = @floatCast(ink.height),
        };
    }

    fn end(self: *MeasurementScope) void {
        if (!self.active) return;
        self.ctx.link_annotations = self.previous_links;
        self.ctx.destinations = self.previous_destinations;
        self.ctx.emitter = self.previous_emitter;
        self.ctx.measurement_bounds = self.previous_measurement_bounds;
        self.ctx.capture_measurement_content = self.previous_capture_measurement_content;
        self.active = false;
    }

    fn commitCapturedContent(self: *MeasurementScope) !void {
        std.debug.assert(!self.active);
        const emitter = activeEmitter(self.ctx);
        const destination_page = emitter.page;
        const destination_links = self.ctx.link_annotations;
        const destination_destinations = self.ctx.destinations;

        try destination_page.items.ensureUnusedCapacity(self.ctx.allocator, self.page.items.items.len);
        if (destination_links) |links| try links.ensureUnusedCapacity(self.ctx.allocator, self.links.items.len);
        if (destination_destinations) |destinations| try destinations.ensureUnusedCapacity(self.ctx.allocator, self.destinations.items.len);

        const item_offset = destination_page.items.items.len;
        for (self.page.items.items) |item| {
            var moved = item;
            remapMovedItem(&moved, destination_page.index, destination_page.items.items.len);
            destination_page.items.appendAssumeCapacity(moved);
        }
        self.page.items.clearRetainingCapacity();

        if (destination_links) |links| {
            for (self.links.items) |link| {
                var moved = link;
                if (link.text_item) |id| {
                    moved.text_item = (@as(u64, @intCast(destination_page.index + 1)) << 32) |
                        @as(u64, @intCast(item_offset + @as(usize, @intCast(id & 0xffffffff))));
                }
                links.appendAssumeCapacity(moved);
            }
            self.links.clearRetainingCapacity();
        }
        if (destination_destinations) |destinations| {
            for (self.destinations.items) |destination| destinations.appendAssumeCapacity(destination);
            self.destinations.clearRetainingCapacity();
        }
    }

    fn deinit(self: *MeasurementScope) void {
        self.end();
        deinitLinkAnnotations(self.ctx.allocator, self.links.items);
        self.links.deinit(self.ctx.allocator);
        deinitDestinationAnnotations(self.ctx.allocator, self.destinations.items);
        self.destinations.deinit(self.ctx.allocator);
        self.page.deinit(self.ctx.allocator);
        self.resources.deinit(self.ctx.allocator);
        self.fonts.deinit(self.ctx.allocator);
    }
};

fn remapMovedItem(item: *render_ir.Item, page_index: usize, paint_index: usize) void {
    const index: u32 = @intCast(paint_index);
    const item_id = (@as(u64, @intCast(page_index + 1)) << 32) | index;
    switch (item.*) {
        inline else => |*value| {
            value.header.paint_index = index;
            value.header.item_id = item_id;
        },
    }
}

fn measureObjectCommandIntrinsic(ctx: *DrawContext, command: *const ObjectCommand, outer_width: f32, mode: core.LayoutMeasurementMode) !?core.LayoutMeasurement {
    const previous_preamble = ctx.latex_preamble;
    const previous_engine = ctx.latex_engine;
    ctx.latex_preamble = command.latex_preamble;
    ctx.latex_engine = command.latex_engine;
    defer {
        ctx.latex_preamble = previous_preamble;
        ctx.latex_engine = previous_engine;
    }
    var render = command.render;
    if (mode == .natural) {
        render.content.setWrap(false);
    }
    if (render.kind() == .vector_path or render.kind() == .chrome_only) {
        if (render.content == .vector_path) if (render.content.vector_path.natural_size) |size| {
            const shape_frame = Frame{
                .x = 0,
                .y = 0,
                .width = if (mode == .natural) size.width else outer_width,
                .height = if (mode == .natural) size.height else command.frame.height,
            };
            var measured = try measureFrameIntrinsic(ctx, command, shape_frame);
            // Stroke and markers contribute ink bounds, not the logical frame.
            measured.width = shape_frame.width;
            measured.height = shape_frame.height;
            return measured;
        };
        const frame_width: f32 = if (mode == .natural) 1 else @max(outer_width, 1);
        return try measureFrameIntrinsic(ctx, command, Frame{ .x = 0, .y = 0, .width = frame_width, .height = 1 });
    }
    const frame = Frame{ .x = 0, .y = 0, .width = if (outer_width > 0) outer_width else 1, .height = if (command.frame.height > 0) command.frame.height else 2 * render.chrome.pad_y + 1 };
    const content_frame = contentFrameForRender(frame, render);
    const content_measure = switch (render.content) {
        .text => |style| try measureTextIntrinsic(ctx, command, content_frame.width, style, mode),
        .code => |code| try measureCodeIntrinsic(ctx, command, content_frame.width, code),
        .latex => try measureLatexIntrinsic(ctx, command, content_frame.width, content_frame.height, mode),
        .vector_asset, .raster_asset => |asset| try measureAssetIntrinsic(
            ctx,
            command,
            asset,
            content_frame.width,
            content_frame.height,
            mode,
        ),
        .vector_path, .chrome_only => unreachable,
    };
    return expandContentMeasurement(render, frame, content_frame, content_measure);
}

fn measureFrameIntrinsic(ctx: *DrawContext, command: *const ObjectCommand, frame: Frame) !core.LayoutMeasurement {
    var measurement = MeasurementScope.init(ctx);
    try measurement.beginWithCapture(true);
    defer measurement.deinit();

    try drawObjectChrome(ctx, frame, command.render);
    const content_frame = contentFrameForRender(frame, command.render);
    switch (command.render.content) {
        .vector_path => |path| try drawVectorPathOp(ctx, content_frame, path),
        .chrome_only => {},
        else => unreachable,
    }
    if (try measurement.inkFrame()) |ink| {
        return .{
            .width = @max(ink.width, frame.width),
            .height = @max(ink.height, frame.height),
            .ink_bounds = inkBoundsFromFrame(ink, frame.x, frame.y + frame.height),
        };
    }
    return .{ .width = frame.width, .height = frame.height, .ink_bounds = .{} };
}

fn expandContentMeasurement(render: ResolvedRender, frame: Frame, content_frame: Frame, content: core.LayoutMeasurement) core.LayoutMeasurement {
    var result = content;
    const image = render.kind() == .raster_asset or render.kind() == .vector_asset or render.kind() == .latex;
    result.width = if (image) content.width + render.chrome.pad_x * 2 else @max(content.width + render.chrome.pad_x * 2, 1);
    result.height = if (image) content.height + render.chrome.pad_y * 2 else @max(content.height + render.chrome.pad_y * 2, 1);
    const top_inset = frame.height - content_frame.y - content_frame.height;
    if (result.ink_bounds) |*ink| {
        ink.x += render.chrome.pad_x;
        ink.y += top_inset;
    }
    if (result.first_baseline) |*baseline| baseline.* += top_inset;
    return result;
}

fn measureTextIntrinsic(ctx: *DrawContext, command: *const ObjectCommand, width: f32, text: TextPaint, mode: core.LayoutMeasurementMode) !core.LayoutMeasurement {
    return switch (command.parse_mode) {
        .none => .{ .width = 1, .height = 1, .ink_bounds = .{} },
        .block => blk: {
            const top_bl = Defaults.height * 0.5;
            var owned_doc: ?MarkdownDocument = null;
            defer if (owned_doc) |*doc| doc.deinit();
            const doc = command.markdown_doc orelse blk2: {
                owned_doc = try core.markdown.parseMarkdownContent(ctx.allocator, command.content);
                break :blk2 &owned_doc.?;
            };
            var measurement = MeasurementScope.init(ctx);
            try measurement.begin();
            defer measurement.deinit();
            const logical_width = @max(try markdownBlocksConstrainedLogicalWidth(ctx, doc.blocks.items, text, 0, width), 1);
            const frame = Frame{ .x = 0, .y = 0, .width = if (mode == .natural) logical_width else @max(width, 1), .height = Defaults.height };
            const first_text = markdownFirstBlockText(text, doc.blocks.items);
            const bottom_bl = try drawMarkdownBlocksAtTop(ctx, frame, top_bl, doc.blocks.items, text, 0);
            var measured = try measurementFromInk(
                &measurement,
                top_bl,
                @max(top_bl - bottom_bl, first_text.typography.line_height),
                try lineBaselineFromTop(ctx, first_text.typography.font, first_text.typography.font_size, first_text.typography.line_height),
            );
            measured.width = logical_width;
            break :blk measured;
        },
        .plain, .@"inline" => blk: {
            const baseline_bl = Defaults.height * 0.5;
            var owned_layout: ?core.markdown.TextLayout = null;
            defer if (owned_layout) |*layout| layout.deinit(ctx.allocator);
            const layout = command.text_layout orelse blk2: {
                owned_layout = if (command.parse_mode == .plain)
                    try core.markdown.parsePlainTextContent(ctx.allocator, command.content)
                else
                    try core.markdown.parseTextLayoutContent(ctx.allocator, command.content);
                break :blk2 &owned_layout.?;
            };
            var inline_text = text;
            if (mode == .natural) inline_text.wrap = false;
            const logical_width = @max(try inlineLinesConstrainedLogicalWidth(ctx, layout.lines.items, inline_text, width, inline_text.wrap), 1);
            var measurement = MeasurementScope.init(ctx);
            try measurement.begin();
            defer measurement.deinit();
            const next_bl = try drawInlineLines(ctx, 0, baseline_bl, if (mode == .natural) logical_width else @max(width, 1), layout.lines.items, inline_text, inline_text.wrap);
            const baseline_from_top = try lineBaselineFromTop(ctx, inline_text.typography.font, inline_text.typography.font_size, inline_text.typography.line_height);
            var measured = try measurementFromInk(
                &measurement,
                baseline_bl + baseline_from_top,
                @max(baseline_bl - next_bl, inline_text.typography.line_height),
                baseline_from_top,
            );
            measured.width = logical_width;
            break :blk measured;
        },
    };
}

fn measureCodeIntrinsic(ctx: *DrawContext, command: *const ObjectCommand, width: f32, code: CodeBlockPaint) !core.LayoutMeasurement {
    var measurement = MeasurementScope.init(ctx);
    try measurement.begin();
    defer measurement.deinit();
    const frame = Frame{ .x = 0, .y = 0, .width = if (width > 0) width else 1, .height = Defaults.height };
    const logical_height = try layoutCodeBlock(ctx, frame, command.content, code);
    const baseline = if (measurement.bounds.first_baseline) |value| value else try lineBaselineFromTop(ctx, code.style.font, code.style.font_size, code.style.line_height);
    if (try measurement.inkFrame()) |ink| {
        return .{
            .width = @max(ink.x + ink.width, 1),
            .height = logical_height,
            .ink_bounds = inkBoundsFromFrame(ink, 0, Defaults.height),
            .first_baseline = baseline,
        };
    }
    return .{ .width = 1, .height = logical_height, .ink_bounds = .{}, .first_baseline = baseline };
}

fn measureLatexIntrinsic(ctx: *DrawContext, command: *const ObjectCommand, width: f32, height: f32, mode: core.LayoutMeasurementMode) !core.LayoutMeasurement {
    const latex = try artifacts.renderLatexToPdf(artifactContext(ctx), command.content, command.latex_preamble, command.latex_engine, command.latex_kind);
    defer ctx.allocator.free(latex.path);
    const paint = command.render.content.latex;
    const styled_scale = @max(@as(f32, 1), paint.min_height / latex.height) * paint.scale;
    const styled = Size{ .width = latex.width * styled_scale, .height = latex.height * styled_scale };
    const fitted = if (mode == .natural) styled else fitImageSize(styled, width, if (command.frame.height > 0) height else null);
    const ink = core.LayoutBounds{
        .x = if (mode == .natural) 0 else alignedX(0, width, fitted.width, paint.horizontal_align),
        .y = 0,
        .width = fitted.width,
        .height = fitted.height,
    };
    return .{
        .width = fitted.width,
        .height = fitted.height,
        .ink_bounds = ink,
        .first_baseline = ink.y + fitted.height - latex.baseline_from_bottom * fitted.height / latex.height,
    };
}

fn measureAssetIntrinsic(
    ctx: *DrawContext,
    command: *const ObjectCommand,
    asset: core.render_paint.AssetPaint,
    width: f32,
    height: f32,
    mode: core.LayoutMeasurementMode,
) !core.LayoutMeasurement {
    var natural: Size = undefined;
    if (!isPdfAssetOp(command) and core.fontawesome.parseSource(command.content) != null) {
        const spec = core.fontawesome.parseSource(command.content).?;
        if (!core.fontawesome.contains(spec)) return NativePdfError.InvalidFontAwesomeIcon;
        natural = .{ .width = default_icon_size, .height = default_icon_size };
    } else {
        const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
        defer ctx.allocator.free(source);
        const extension = std.fs.path.extension(source);
        if (asset.format == .pdf) {
            natural = try artifacts.pdfAssetSize(artifactContext(ctx), source, asset, .pdf);
        } else if (std.ascii.eqlIgnoreCase(extension, ".svg")) {
            const svg = try artifacts.svgAsset(artifactContext(ctx), source);
            natural = .{ .width = svg.width, .height = svg.height };
        } else {
            natural = try artifacts.rasterAssetSize(artifactContext(ctx), source);
        }
    }
    if (!std.math.isFinite(natural.width) or !std.math.isFinite(natural.height) or natural.width <= 0 or natural.height <= 0) return error.InvalidImageDimensions;
    const scaled = scaledAssetSize(natural, asset);
    const fitted = if (mode == .natural) scaled else fitImageSize(scaled, width, if (command.frame.height > 0) height else null);
    return .{
        .width = fitted.width,
        .height = fitted.height,
        .ink_bounds = .{ .x = if (mode == .natural) 0 else alignedX(0, width, fitted.width, assetAlignment(asset)), .width = fitted.width, .height = fitted.height },
    };
}

fn measurementFromInk(measurement: *MeasurementScope, top_bl: f32, height: f32, baseline_from_top: f32) !core.LayoutMeasurement {
    const ink = if (try measurement.inkFrame()) |frame| inkBoundsFromFrame(frame, 0, top_bl) else core.LayoutBounds{};
    return .{
        .width = @max(ink.x + ink.width, 1),
        .height = height,
        .ink_bounds = ink,
        .first_baseline = if (measurement.bounds.first_baseline) |baseline| baseline - (Defaults.height - top_bl) else baseline_from_top,
    };
}

fn inkBoundsFromFrame(ink: Frame, left: f32, top_bl: f32) core.LayoutBounds {
    return .{
        .x = ink.x - left,
        .y = top_bl - ink.y - ink.height,
        .width = ink.width,
        .height = ink.height,
    };
}

fn freePreloadTasks(allocator: Allocator, tasks: []const PreloadTask) void {
    for (tasks) |task| freePreloadTask(allocator, task);
}

fn freePreloadTask(allocator: Allocator, task: PreloadTask) void {
    switch (task) {
        .latex => |latex| {
            allocator.free(latex.source);
            allocator.free(latex.preamble);
        },
        .icon => |icon| allocator.free(icon.source),
        .vector_pdf => |asset| allocator.free(asset.source),
        .raster => |raster| allocator.free(raster.source),
    }
}

fn preloadTaskKey(ctx: *DrawContext, task: PreloadTask) ![]u8 {
    return switch (task) {
        .latex => |latex| latexPreloadTaskKey(ctx, latex),
        .icon => |icon| artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg"),
        .vector_pdf => |asset| ctx.allocator.dupe(u8, asset.source),
        .raster => |raster| ctx.allocator.dupe(u8, raster.source),
    };
}

fn latexPreloadTaskKey(ctx: *DrawContext, latex: LatexPreload) ![]u8 {
    var hasher = std.hash.Wyhash.init(0);
    hashString(&hasher, native_artifact_cache_version);
    hashString(&hasher, "latex-preload");
    hashString(&hasher, latex.source);
    hashString(&hasher, @tagName(latex.engine));
    hashString(&hasher, @tagName(latex.kind));
    hashString(&hasher, latex.preamble);
    return std.fmt.allocPrint(ctx.allocator, "latex-{x}", .{hasher.final()});
}

fn preloadTaskPresent(ctx: *DrawContext, task: PreloadTask) !bool {
    switch (task) {
        .latex => |latex| return cachedLatexAvailable(ctx, latex),
        .icon => |icon| {
            const out = try artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg");
            defer ctx.allocator.free(out);
            return artifacts.fileExists(out);
        },
        .vector_pdf => return false,
        .raster => return false,
    }
}

fn preloadTaskCached(ctx: *DrawContext, task: PreloadTask) !bool {
    switch (task) {
        .latex => |latex| return cachedLatexAvailable(ctx, latex),
        .icon => |icon| {
            const out = try artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg");
            defer ctx.allocator.free(out);
            return (try artifacts.cachedSvgAsset(artifactContext(ctx), out)) != null;
        },
        .vector_pdf => return false,
        .raster => return false,
    }
}

fn cachedLatexAvailable(ctx: *DrawContext, latex: LatexPreload) !bool {
    const out = try artifacts.cachedLatexPath(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind, "ref");
    defer ctx.allocator.free(out);
    const asset = try artifacts.cachedLatexReference(artifactContext(ctx), out) orelse return false;
    ctx.allocator.free(asset.path);
    return true;
}

fn preloadOne(ctx: *DrawContext, task: PreloadTask) !void {
    switch (task) {
        .latex => |latex| {
            const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind);
            ctx.allocator.free(asset.path);
        },
        .icon => |icon| {
            const svg = try artifacts.renderIconToSvg(artifactContext(ctx), icon.source);
            ctx.allocator.free(svg.path);
        },
        .vector_pdf => |asset| _ = try artifacts.pdfAssetSize(artifactContext(ctx), asset.source, null, .pdf),
        .raster => |raster| _ = try artifacts.rasterAssetSize(artifactContext(ctx), raster.source),
    }
}

fn preloadWorkerCount(task_count: usize, missing_artifacts: usize, options: Options) usize {
    if (options.jobs) |jobs| return clampWorkerCount(jobs, task_count);
    const cpu = autoCpuCount();
    const desired = if (missing_artifacts == 0)
        @min(cpu, warm_render_job_cap)
    else if (missing_artifacts < cpu)
        @min(cpu, @max(warm_render_job_cap, missing_artifacts + artifact_job_slack))
    else
        @min(cpu * 2, cold_render_job_cap);
    return clampWorkerCount(desired, task_count);
}

fn autoCpuCount() usize {
    return @max(@as(usize, 1), std.Thread.getCpuCount() catch 1);
}

fn clampWorkerCount(value: usize, task_count: usize) usize {
    if (task_count == 0) return 0;
    return @min(@max(@as(usize, 1), value), task_count);
}

fn addDestination(ctx: *DrawContext, maybe_link_id: ?[]const u8, frame: Frame) !void {
    const link_id = maybe_link_id orelse return;
    if (link_id.len == 0) return;
    const x = frame.x;
    const y = topOf(frame);
    const destinations = ctx.destinations orelse return error.MissingRenderAnnotationSink;
    const owned_name = try ctx.allocator.dupe(u8, link_id);
    errdefer ctx.allocator.free(owned_name);
    try destinations.append(ctx.allocator, .{
        .name = owned_name,
        .x = x,
        .y = y,
    });
}

fn contentFrameForRender(frame: Frame, render: ResolvedRender) Frame {
    if (render.content == .vector_path and render.content.vector_path.natural_size != null) return frame;
    return .{
        .x = frame.x + render.chrome.pad_x,
        .y = frame.y + render.chrome.pad_y,
        .width = @max(@as(f32, 0), frame.width - 2.0 * render.chrome.pad_x),
        .height = @max(@as(f32, 0), frame.height - 2.0 * render.chrome.pad_y),
        .x_set = frame.x_set,
        .y_set = frame.y_set,
    };
}

fn drawVectorPathOp(ctx: *DrawContext, frame: Frame, paint: VectorPathPaint) !void {
    const mapping = PathMapping{
        .xx = frame.width,
        .yx = 0,
        .xy = 0,
        .yy = frame.height,
        .x0 = frame.x,
        .y0 = toTopY(frame.y + frame.height),
        .radius_scale = @min(frame.width, frame.height),
    };
    try drawStyledPath(ctx, paint.path, mapping, paint.fill, paint.stroke);
    const tangents = vectorPathTangents(paint.path, mapping) orelse return;
    if (paint.marker_start) |marker| try drawMarker(ctx, marker, tangents.start, tangents.start_tangent);
    if (paint.marker_end) |marker| try drawMarker(ctx, marker, tangents.end, tangents.end_tangent);
}

const VectorPathTangents = struct {
    start: render_ir.Point,
    start_tangent: render_ir.Point,
    end: render_ir.Point,
    end_tangent: render_ir.Point,
};

fn vectorPathTangents(path: core.Path, mapping: PathMapping) ?VectorPathTangents {
    var current: ?render_ir.Point = null;
    var subpath_start: ?render_ir.Point = null;
    var result: ?VectorPathTangents = null;
    for (path.commands) |command| switch (command) {
        .move_to => |point| {
            current = mapping.point(point);
            subpath_start = current;
        },
        .line_to => |point| {
            const previous = current orelse continue;
            const next = mapping.point(point);
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = next,
                    .end = next,
                    .end_tangent = previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = previous;
                }
            }
            current = next;
        },
        .cubic_to => |cubic| {
            const previous = current orelse continue;
            const control1 = mapping.point(cubic.control1);
            const control2 = mapping.point(cubic.control2);
            const next = mapping.point(cubic.end);
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = if (pointsDiffer(previous, control1)) control1 else next,
                    .end = next,
                    .end_tangent = if (pointsDiffer(control2, next)) control2 else previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = if (pointsDiffer(control2, next)) control2 else previous;
                }
            }
            current = next;
        },
        .close => {
            const previous = current orelse continue;
            const next = subpath_start orelse continue;
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = next,
                    .end = next,
                    .end_tangent = previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = previous;
                }
            }
            current = next;
        },
    };
    return result;
}

const PathMapping = struct {
    xx: f64,
    yx: f64,
    xy: f64,
    yy: f64,
    x0: f64,
    y0: f64,
    radius_scale: f64,

    fn point(self: PathMapping, value: core.PathPoint) render_ir.Point {
        return .{
            .x = self.xx * value.x + self.xy * value.y + self.x0,
            .y = self.yx * value.x + self.yy * value.y + self.y0,
        };
    }
};

const identity_path_mapping = PathMapping{
    .xx = 1,
    .yx = 0,
    .xy = 0,
    .yy = 1,
    .x0 = 0,
    .y0 = 0,
    .radius_scale = 1,
};

fn drawStyledPath(
    ctx: *DrawContext,
    path: core.Path,
    mapping: PathMapping,
    fill: core.render_paint.VectorFillPaint,
    stroke_paint: ?core.render_paint.VectorStrokePaint,
) !void {
    var commands = try renderPathCommands(ctx.allocator, path, mapping);
    defer commands.deinit(ctx.allocator);
    if (commands.items.len == 0) return;
    try emitStyledCommands(ctx, commands.items, mapping, fill, stroke_paint);
}

/// Emits page-space path commands with a fill and a stroke. Local-space
/// paints are placed through `mapping`, the map from the unit square of the
/// painted box to the page.
fn emitStyledCommands(
    ctx: *DrawContext,
    commands: []const render_ir.PathCommand,
    mapping: PathMapping,
    fill: core.render_paint.VectorFillPaint,
    stroke_paint: ?core.render_paint.VectorStrokePaint,
) !void {
    var stops: [2]render_ir.GradientStop = undefined;
    const base: render_ir.BaseFillPaint = switch (fill.base) {
        .none => .{ .none = {} },
        .solid => |color| .{ .solid = color },
        inline .linear, .radial => |value, kind| blk: {
            const gradient = if (kind == .linear) value else value.gradient;
            stops = .{ .{ .offset = 0, .color = gradient.colors[0] }, .{ .offset = 1, .color = gradient.colors[1] } };
            const start = paintPoint(gradient.space, mapping, gradient.start);
            const end = paintPoint(gradient.space, mapping, gradient.end);
            break :blk if (kind == .linear)
                .{ .linear = .{ .start = start, .end = end, .stops = &stops, .spread = gradient.spread } }
            else
                .{ .radial = .{
                    .start_center = start,
                    .end_center = end,
                    .start_radius = paintRadius(gradient.space, mapping, value.start_radius),
                    .end_radius = paintRadius(gradient.space, mapping, value.end_radius),
                    .stops = &stops,
                    .spread = gradient.spread,
                } };
        },
    };

    var pattern_commands = std.ArrayList(render_ir.PathCommand).empty;
    defer pattern_commands.deinit(ctx.allocator);
    var pattern_dash_storage: [8]f64 = @splat(0);
    var overlay: ?render_ir.TilePatternPaint = null;
    if (fill.pattern) |pattern| {
        pattern_commands = try renderPathCommands(ctx.allocator, pattern.path, identity_path_mapping);
        overlay = .{
            .commands = pattern_commands.items,
            .cell_width = pattern.cell_width,
            .cell_height = pattern.cell_height,
            .transform = .{
                .xx = pattern.transform.xx,
                .yx = pattern.transform.yx,
                .xy = pattern.transform.xy,
                .yy = pattern.transform.yy,
                .x0 = pattern.transform.x0 + if (pattern.space == .local) mapping.x0 else 0,
                .y0 = pattern.transform.y0 + if (pattern.space == .local) mapping.y0 else 0,
            },
            .fill = pattern.fill,
            .stroke = if (pattern.stroke) |stroke| renderStroke(stroke, &pattern_dash_storage) else null,
        };
    }

    var dash_storage: [8]f64 = @splat(0);
    const stroke = if (stroke_paint) |value| renderStroke(value, &dash_storage) else null;
    try activeEmitter(ctx).vectorPath(ctx.allocator, commands, .{
        .base = base,
        .overlay = overlay,
        .rule = fill.rule,
        .opacity = fill.opacity,
    }, stroke);
}

fn paintPoint(space: core.render_paint.PaintSpace, mapping: PathMapping, point: core.PathPoint) render_ir.Point {
    return if (space == .page) .{ .x = point.x, .y = point.y } else mapping.point(point);
}

fn paintRadius(space: core.render_paint.PaintSpace, mapping: PathMapping, value: f32) f64 {
    return if (space == .page) value else mapping.radius_scale * value;
}

fn drawMarker(ctx: *DrawContext, marker: MarkerPaint, tip: render_ir.Point, tangent: render_ir.Point) !void {
    const dx = tip.x - tangent.x;
    const dy = tip.y - tangent.y;
    const length = std.math.hypot(dx, dy);
    const direction = if (length == 0)
        render_ir.Point{ .x = 1, .y = 0 }
    else
        render_ir.Point{ .x = dx / length, .y = dy / length };
    const perpendicular = render_ir.Point{ .x = -direction.y, .y = direction.x };
    const xx = direction.x * marker.width;
    const yx = direction.y * marker.width;
    const xy = perpendicular.x * marker.height;
    const yy = perpendicular.y * marker.height;
    try drawStyledPath(ctx, marker.path, .{
        .xx = xx,
        .yx = yx,
        .xy = xy,
        .yy = yy,
        .x0 = tip.x - xx - xy * 0.5,
        .y0 = tip.y - yx - yy * 0.5,
        .radius_scale = @min(marker.width, marker.height),
    }, marker.fill, marker.stroke);
}

fn pointsDiffer(left: render_ir.Point, right: render_ir.Point) bool {
    return left.x != right.x or left.y != right.y;
}

fn renderPathCommands(allocator: Allocator, path: core.Path, mapping: PathMapping) !std.ArrayList(render_ir.PathCommand) {
    var result = std.ArrayList(render_ir.PathCommand).empty;
    errdefer result.deinit(allocator);
    for (path.commands) |command| {
        const converted: render_ir.PathCommand = switch (command) {
            .move_to => |point| .{ .move_to = mapping.point(point) },
            .line_to => |point| .{ .line_to = mapping.point(point) },
            .cubic_to => |cubic| .{ .cubic_to = .{
                .control1 = mapping.point(cubic.control1),
                .control2 = mapping.point(cubic.control2),
                .end = mapping.point(cubic.end),
            } },
            .close => .{ .close = {} },
        };
        try result.append(allocator, converted);
    }
    return result;
}

fn renderStroke(paint: core.render_paint.VectorStrokePaint, storage: *[8]f64) render_ir.StrokePaint {
    for (paint.dash.slice(), 0..) |value, index| storage[index] = value;
    return .{
        .color = paint.color,
        .width = paint.width,
        .opacity = paint.opacity,
        .cap = paint.cap,
        .join = paint.join,
        .miter_limit = paint.miter_limit,
        .dash = storage[0..paint.dash.count],
        .dash_offset = paint.dash.offset,
    };
}

fn strokeLine(ctx: *DrawContext, x1: f32, y1: f32, x2: f32, y2: f32, line_width: f32, color: Color, dash_on: f32, dash_off: f32) !void {
    if (ctx.measurement_bounds) |bounds| {
        const dx = x2 - x1;
        const dy = y2 - y1;
        const length = @sqrt(dx * dx + dy * dy);
        const half_width = @max(line_width / 2, 0);
        const x_padding = if (length > 0) half_width * @abs(dy) / length else 0;
        const y_padding = if (length > 0) half_width * @abs(dx) / length else 0;
        bounds.include(.{
            .x = @min(x1, x2) - x_padding,
            .y = @min(y1, y2) - y_padding,
            .width = @abs(dx) + x_padding * 2,
            .height = @abs(dy) + y_padding * 2,
        });
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).strokeLine(ctx.allocator, .{ .x = x1, .y = y1 }, .{ .x = x2, .y = y2 }, line_width, color, dash_on, dash_off);
}

fn drawObjectChrome(ctx: *DrawContext, frame: Frame, render: ResolvedRender) !void {
    try drawBox(ctx, frame, render.chrome.radius, render.chrome.fill, render.chrome.stroke, .inside);
    try drawBottomRule(ctx, frame, render.chrome.bottom_rule);
}

fn drawBottomRule(ctx: *DrawContext, frame: Frame, rule: core.render_paint.RulePaint) !void {
    const stroke = rule.stroke orelse return;
    const y = toTopY(frame.y + rule.offset);
    try strokeSegment(ctx, frame.x, y, frame.x + frame.width, y, stroke);
}

/// Strokes a segment in top-down page coordinates. A plain stroke is a
/// `stroke_line` item; caps, dash offsets, longer dash patterns and opacity
/// need a vector path.
fn strokeSegment(ctx: *DrawContext, x1: f32, y1: f32, x2: f32, y2: f32, stroke: core.render_paint.VectorStrokePaint) !void {
    const dash = stroke.dash.slice();
    if (stroke.opacity == 1 and stroke.cap == .butt and (dash.len == 0 or (dash.len == 2 and stroke.dash.offset == 0))) {
        return strokeLine(ctx, x1, y1, x2, y2, stroke.width, stroke.color, if (dash.len == 2) dash[0] else 0, if (dash.len == 2) dash[1] else 0);
    }
    if (ctx.measurement_bounds) |bounds| {
        const half_width = stroke.width / 2;
        bounds.include(.{
            .x = @min(x1, x2) - half_width,
            .y = @min(y1, y2) - half_width,
            .width = @abs(x2 - x1) + stroke.width,
            .height = @abs(y2 - y1) + stroke.width,
        });
        if (!ctx.capture_measurement_content) return;
    }
    const commands = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = x1, .y = y1 } },
        .{ .line_to = .{ .x = x2, .y = y2 } },
    };
    var dash_storage: [8]f64 = @splat(0);
    try activeEmitter(ctx).vectorPath(ctx.allocator, &commands, .{}, renderStroke(stroke, &dash_storage));
}

const BoxStrokePlacement = enum {
    /// The stroke lies inside the box, as for a `BoxStyle`.
    inside,
    /// The stroke is centered on the edges of the box, as for table grids.
    center,
};

/// Paints a box with the shared `Fill` and `Stroke` model. Opaque solid
/// paints become `rounded_rect` items; gradients, patterns, opacity, dashes
/// and non-miter corners become vector paths over the same rounded
/// rectangle, with local paints spanning the box.
fn drawBox(
    ctx: *DrawContext,
    frame: Frame,
    radius: f32,
    fill: core.render_paint.VectorFillPaint,
    maybe_stroke: ?core.render_paint.VectorStrokePaint,
    placement: BoxStrokePlacement,
) !void {
    const visible_fill = fill.isVisible();
    const solid_fill: ?Color = if (visible_fill) fill.opaqueSolidColor() else null;
    const stroke_frame = if (maybe_stroke) |stroke| switch (placement) {
        .inside => insetUniformFrame(frame, stroke.width / 2.0),
        .center => frame,
    } else frame;
    const stroke_radius = if (maybe_stroke) |stroke| switch (placement) {
        .inside => @max(radius - stroke.width / 2.0, 0),
        .center => radius,
    } else radius;
    const plain_stroke: ?core.render_paint.VectorStrokePaint = if (maybe_stroke) |stroke|
        if (isPlainBoxStroke(stroke, stroke_radius)) stroke else null
    else
        null;

    if (placement == .center and (!visible_fill or solid_fill != null) and (maybe_stroke == null or plain_stroke != null)) {
        if (solid_fill == null and plain_stroke == null) return;
        return drawRoundedRect(ctx, frame, radius, solid_fill, if (plain_stroke) |stroke| stroke.color else null, if (plain_stroke) |stroke| stroke.width else 0);
    }
    if (solid_fill) |color| {
        try drawRoundedRect(ctx, frame, radius, color, null, 0);
    } else if (visible_fill) {
        try drawBoxPath(ctx, frame, radius, fill, null);
    }
    const stroke = maybe_stroke orelse return;
    if (plain_stroke != null) {
        try drawRoundedRect(ctx, stroke_frame, stroke_radius, null, stroke.color, stroke.width);
    } else {
        try drawBoxPath(ctx, stroke_frame, stroke_radius, .{}, stroke);
    }
}

/// Whether a `rounded_rect` item draws the stroke: opaque, solid, and with
/// round corners or mitered square ones.
fn isPlainBoxStroke(stroke: core.render_paint.VectorStrokePaint, radius: f32) bool {
    if (stroke.opacity != 1 or stroke.dash.count != 0) return false;
    return radius > 0 or (stroke.join == .miter and stroke.miter_limit >= std.math.sqrt2);
}

fn drawBoxPath(
    ctx: *DrawContext,
    frame: Frame,
    radius: f32,
    fill: core.render_paint.VectorFillPaint,
    stroke: ?core.render_paint.VectorStrokePaint,
) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    try paintRect(ctx, rect, radius, fill, stroke);
}

/// Paints a rounded rectangle in top-down page coordinates as a vector path.
fn paintRect(
    ctx: *DrawContext,
    rect: render_ir.Rect,
    radius: f64,
    fill: core.render_paint.VectorFillPaint,
    stroke: ?core.render_paint.VectorStrokePaint,
) !void {
    if (rect.width <= 0 or rect.height <= 0) return;
    if (ctx.measurement_bounds) |bounds| {
        const half_width: f64 = if (stroke) |value| value.width / 2 else 0;
        bounds.include(.{
            .x = rect.x - half_width,
            .y = rect.y - half_width,
            .width = rect.width + half_width * 2,
            .height = rect.height + half_width * 2,
        });
        if (!ctx.capture_measurement_content) return;
    }
    var storage: [10]render_ir.PathCommand = undefined;
    const commands = roundedRectCommands(&storage, rect, radius);
    try emitStyledCommands(ctx, commands, .{
        .xx = rect.width,
        .yx = 0,
        .xy = 0,
        .yy = rect.height,
        .x0 = rect.x,
        .y0 = rect.y,
        .radius_scale = @min(rect.width, rect.height),
    }, fill, stroke);
}

fn roundedRectCommands(storage: *[10]render_ir.PathCommand, rect: render_ir.Rect, radius: f64) []const render_ir.PathCommand {
    const left = rect.x;
    const top = rect.y;
    const right = rect.x + rect.width;
    const bottom = rect.y + rect.height;
    const r = @min(@max(radius, 0), @min(rect.width, rect.height) / 2);
    if (r <= 0) {
        storage[0..5].* = .{
            .{ .move_to = .{ .x = left, .y = top } },
            .{ .line_to = .{ .x = right, .y = top } },
            .{ .line_to = .{ .x = right, .y = bottom } },
            .{ .line_to = .{ .x = left, .y = bottom } },
            .{ .close = {} },
        };
        return storage[0..5];
    }
    // Quarter circles as cubic Béziers.
    const k = r * 0.5522847498;
    storage.* = .{
        .{ .move_to = .{ .x = left + r, .y = top } },
        .{ .line_to = .{ .x = right - r, .y = top } },
        .{ .cubic_to = .{ .control1 = .{ .x = right - r + k, .y = top }, .control2 = .{ .x = right, .y = top + r - k }, .end = .{ .x = right, .y = top + r } } },
        .{ .line_to = .{ .x = right, .y = bottom - r } },
        .{ .cubic_to = .{ .control1 = .{ .x = right, .y = bottom - r + k }, .control2 = .{ .x = right - r + k, .y = bottom }, .end = .{ .x = right - r, .y = bottom } } },
        .{ .line_to = .{ .x = left + r, .y = bottom } },
        .{ .cubic_to = .{ .control1 = .{ .x = left + r - k, .y = bottom }, .control2 = .{ .x = left, .y = bottom - r + k }, .end = .{ .x = left, .y = bottom - r } } },
        .{ .line_to = .{ .x = left, .y = top + r } },
        .{ .cubic_to = .{ .control1 = .{ .x = left, .y = top + r - k }, .control2 = .{ .x = left + r - k, .y = top }, .end = .{ .x = left + r, .y = top } } },
        .{ .close = {} },
    };
    return storage[0..];
}

fn drawRoundedRect(ctx: *DrawContext, frame: Frame, radius: f32, fill: ?Color, stroke: ?Color, line_width: f32) !void {
    if (ctx.measurement_bounds) |bounds| {
        const half_width = if (stroke != null) @max(line_width / 2, 0) else 0;
        bounds.include(.{
            .x = frame.x - half_width,
            .y = topOf(frame) - half_width,
            .width = frame.width + half_width * 2,
            .height = frame.height + half_width * 2,
        });
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).roundedRect(
        ctx.allocator,
        .{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height },
        radius,
        fill,
        stroke,
        line_width,
    );
}

fn insetUniformFrame(frame: Frame, inset: f32) Frame {
    const x_inset = @min(inset, frame.width / 2.0);
    const y_inset = @min(inset, frame.height / 2.0);
    return .{
        .x = frame.x + x_inset,
        .y = frame.y + y_inset,
        .width = @max(frame.width - x_inset * 2.0, 0),
        .height = @max(frame.height - y_inset * 2.0, 0),
    };
}

fn drawTextCommand(ctx: *DrawContext, command: *const ObjectCommand, frame: Frame, text: TextPaint) !void {
    switch (command.parse_mode) {
        .none => return,
        .block => {
            var owned_doc: ?MarkdownDocument = null;
            defer if (owned_doc) |*doc| doc.deinit();
            const doc = command.markdown_doc orelse blk: {
                owned_doc = try core.markdown.parseMarkdownContent(ctx.allocator, command.content);
                break :blk &owned_doc.?;
            };
            _ = try drawMarkdownBlocks(ctx, frame, doc.blocks.items, text, 0);
        },
        .plain, .@"inline" => {
            var owned_layout: ?core.markdown.TextLayout = null;
            defer if (owned_layout) |*layout| layout.deinit(ctx.allocator);
            const layout = command.text_layout orelse blk: {
                owned_layout = if (command.parse_mode == .plain)
                    try core.markdown.parsePlainTextContent(ctx.allocator, command.content)
                else
                    try core.markdown.parseTextLayoutContent(ctx.allocator, command.content);
                break :blk &owned_layout.?;
            };
            const baseline = try baselineBlForBox(ctx, frame, text.typography.font, text.typography.font_size, text.typography.line_height);
            _ = try drawInlineLines(ctx, frame.x, baseline, frame.width, layout.lines.items, text, text.wrap);
        },
    }
}

fn drawMarkdownBlocks(ctx: *DrawContext, frame: Frame, blocks: []const *Block, text: TextPaint, list_depth: usize) anyerror!f32 {
    return drawMarkdownBlocksAtTop(ctx, frame, frame.y + frame.height, blocks, text, list_depth);
}

// Block sequencing uses logical top/bottom edges; baselines are local to each style.
fn drawMarkdownBlocksAtTop(ctx: *DrawContext, frame: Frame, top_bl: f32, blocks: []const *Block, text: TextPaint, list_depth: usize) anyerror!f32 {
    var cursor_bl = top_bl;
    for (blocks, 0..) |block, index| {
        const block_text = markdownBlockText(text, block);
        switch (block.kind) {
            .paragraph, .heading => {
                if (block.paragraph) |paragraph| {
                    const ascent = try lineBaselineFromTop(ctx, block_text.typography.font, block_text.typography.font_size, block_text.typography.line_height);
                    cursor_bl = try drawInlineLines(ctx, frame.x, cursor_bl - ascent, frame.width, paragraph.lines.items, block_text, block_text.wrap) + ascent;
                }
            },
            .block_quote => cursor_bl = try drawMarkdownQuote(ctx, frame, cursor_bl, block, text, list_depth),
            .code_block => cursor_bl = try drawMarkdownCodeBlock(ctx, frame.x, cursor_bl, frame.width, block, text),
            .bullet_list, .ordered_list => cursor_bl = try drawList(ctx, frame, cursor_bl, block, text, list_depth),
            .table => cursor_bl = try drawTable(ctx, frame.x, cursor_bl, frame.width, block, text),
        }
        if (index + 1 < blocks.len) cursor_bl -= text.markdown.block_gap;
    }
    return cursor_bl;
}

fn markdownFirstBlockText(text: TextPaint, blocks: []const *Block) TextPaint {
    if (blocks.len == 0) return text;
    return markdownBlockText(text, blocks[0]);
}

fn markdownBlockText(text: TextPaint, block: *const Block) TextPaint {
    if (block.kind != .heading) return text;
    return text.forMarkdownHeading(block.heading_level orelse 2);
}

fn markdownQuoteText(text: TextPaint) TextPaint {
    var result = text;
    if (text.markdown.quote.color) |color| result.typography.color = color;
    return result;
}

fn drawMarkdownQuote(ctx: *DrawContext, frame: Frame, top_bl: f32, block: *const Block, text: TextPaint, list_depth: usize) !f32 {
    const quote = block.quote orelse return top_bl;
    const paint = text.markdown.quote;
    const quote_x = frame.x + paint.inset;
    const quote_width = @max(frame.width - paint.inset, 1);
    const content_x = quote_x + paint.pad_x;
    const content_width = @max(quote_width - paint.pad_x * 2, 1);
    const quote_text = markdownQuoteText(text);
    const content_height = try measureMarkdownBlocksLogicalHeight(ctx, quote.blocks.items, quote_text, content_width, list_depth);
    const box_top = top_bl;
    const box_height = paint.pad_y * 2 + content_height;
    const box_bottom = box_top - box_height;
    const quote_frame = Frame{ .x = quote_x, .y = box_bottom, .width = quote_width, .height = box_height };

    try drawBox(ctx, quote_frame, paint.radius, paint.fill, paint.stroke, .inside);
    if (paint.bar) |bar| {
        const top = topOf(quote_frame) + bar.width / 2;
        const bottom = topOf(quote_frame) + quote_frame.height - bar.width / 2;
        try strokeSegment(ctx, quote_x + bar.width / 2, top, quote_x + bar.width / 2, @max(bottom, top), bar);
    }

    const content_frame = Frame{ .x = content_x, .y = frame.y, .width = content_width, .height = frame.height };
    _ = try drawMarkdownBlocksAtTop(ctx, content_frame, box_top - paint.pad_y, quote.blocks.items, quote_text, list_depth);
    return box_bottom;
}

fn measureMarkdownBlocksLogicalHeight(ctx: *DrawContext, blocks: []const *Block, text: TextPaint, width: f32, list_depth: usize) !f32 {
    if (blocks.len == 0) return text.typography.line_height;
    const top_bl = Defaults.height * 0.5;
    var measurement = MeasurementScope.init(ctx);
    try measurement.begin();
    defer measurement.deinit();
    const frame = Frame{ .x = 0, .y = 0, .width = width, .height = Defaults.height };
    const bottom_bl = try drawMarkdownBlocksAtTop(ctx, frame, top_bl, blocks, text, list_depth);
    return @max(top_bl - bottom_bl, text.typography.line_height);
}

fn drawList(ctx: *DrawContext, frame: Frame, top_bl: f32, block: *const Block, text: TextPaint, list_depth: usize) anyerror!f32 {
    const list = block.list orelse return top_bl;
    var cursor_bl = top_bl;
    const list_inset: f32 = if (list_depth == 0) @max(text.markdown.list.inset, 0) else @max(text.markdown.list.indent, 0);
    const item_x = frame.x + list_inset;
    const item_width = @max(frame.width - list_inset, 1);
    for (list.items.items, 0..) |item, item_index| {
        const marker = try listMarker(ctx.allocator, block.kind, list_depth, list.start + item_index);
        defer ctx.allocator.free(marker);
        const first_text = markdownFirstBlockText(text, item.blocks.items);
        const baseline_bl = cursor_bl - try lineBaselineFromTop(ctx, first_text.typography.font, first_text.typography.font_size, first_text.typography.line_height);
        try drawRawText(ctx, item_x, baselineTop(baseline_bl, text.typography.font_size), item_width, marker, text.typography.font, text.typography.font_size, text.typography.color, false, .{});
        const marker_width = try measureText(ctx, marker, text.typography.font, text.typography.font_size);
        const content_x = item_x + marker_width + @max(@as(f32, 8.0), text.typography.font_size * 0.35);
        const content_frame = Frame{
            .x = content_x,
            .y = frame.y,
            .width = @max(item_width - marker_width - @max(@as(f32, 8.0), text.typography.font_size * 0.35), 1),
            .height = frame.height,
        };
        cursor_bl = try drawMarkdownBlocksAtTop(ctx, content_frame, cursor_bl, item.blocks.items, text, list_depth + 1);
        if (item_index + 1 < list.items.items.len) cursor_bl -= text.markdown.block_gap;
    }
    return cursor_bl;
}

fn drawMarkdownCodeBlock(ctx: *DrawContext, x: f32, top_bl: f32, width: f32, block: *const Block, text: TextPaint) !f32 {
    const source = try markdownCodeBlockContent(ctx.allocator, block);
    defer ctx.allocator.free(source);
    const code_paint: CodePaint = .{ .language = block.language, .colors = text.code.style.colors };
    const initial_content_width = @max(width - text.code.chrome.pad_x * 2, 1);
    const measured = try measureMarkdownCodeBlockContent(ctx, source, initial_content_width, text, code_paint);
    const placement = markdownCodeBlockPlacement(x, top_bl, width, measured, text);
    const frame = placement.frame;

    try drawBox(ctx, frame, text.code.chrome.radius, text.code.chrome.fill, text.code.chrome.stroke, .inside);

    try drawBottomRule(ctx, frame, text.code.chrome.bottom_rule);
    try drawMarkdownCodeBackgrounds(ctx, placement, source, block, text);
    try drawMarkdownCodeBlockContent(ctx, placement.content_x, placement.first_baseline_bl, placement.content_width, source, text, code_paint);
    return placement.frame.y;
}

fn drawMarkdownCodeBackgrounds(ctx: *DrawContext, placement: MarkdownCodeBlockPlacement, source: []const u8, block: *const Block, text: TextPaint) !void {
    const style = text.code.style;
    const has_syntax_backgrounds = style.backgrounds.get(.addition) != null or style.backgrounds.get(.deletion) != null or style.backgrounds.get(.change) != null;
    if (!has_syntax_backgrounds and (!style.line_highlight_fill.isVisible() or block.code_line_highlights.len == 0)) return;
    var highlighted_content: ?syntax_highlight.Result = if (has_syntax_backgrounds and block.language != null)
        try highlightCodeContent(ctx, block.language.?, source)
    else
        null;
    defer if (highlighted_content) |*result| result.deinit();
    var highlighted = highlight_spans.Cursor{ .segments = if (highlighted_content) |result| result.segments() else &.{} };
    const baseline_from_top = try lineBaselineFromTop(ctx, style.font, style.font_size, style.line_height);
    const first_top = Defaults.height - placement.first_baseline_bl - baseline_from_top;
    const line_count = physicalCodeLineCount(source);
    var lines = utils.source.lineIterator(source);
    while (lines.next()) |line| {
        if (line.number > line_count) break;
        const explicit: ?core.render_paint.VectorFillPaint = if (block.highlightsCodeLine(line.number) and style.line_highlight_fill.isVisible()) style.line_highlight_fill else null;
        const fill = explicit orelse solidFill(codeLineBackground(&highlighted, line.span.start, line.span.end, style.backgrounds)) orelse continue;
        try drawParagraphBackground(ctx, .{
            .x = placement.frame.x + text.code.chrome.pad_x,
            .y = first_top + @as(f32, @floatFromInt(line.number - 1)) * style.line_height,
            .width = @max(placement.frame.width - text.code.chrome.pad_x * 2, 1),
            .height = style.line_height,
        }, fill);
    }
}

fn solidFill(color: ?Color) ?core.render_paint.VectorFillPaint {
    return if (color) |value| .solid(value) else null;
}

fn codeLineBackground(highlighted: *highlight_spans.Cursor, start: usize, end: usize, backgrounds: core.render_paint.CodeBackgrounds) ?Color {
    var position = start;
    while (highlighted.next(position, end)) |segment| {
        if (segment.background_role) |role| {
            if (backgrounds.get(role)) |color| return color;
        }
        position = segment.end;
    }
    return null;
}

fn drawMarkdownCodeBlockContent(ctx: *DrawContext, x: f32, first_baseline_bl: f32, width: f32, source: []const u8, text: TextPaint, code_paint: CodePaint) !void {
    if (code_paint.language) |language| {
        if (utils.highlight.findLanguage(ctx.highlight_languages, language) != null) {
            _ = try drawHighlightedCodeLines(ctx, x, first_baseline_bl, width, source, text.code.style.font, text.code.style.font_size, text.code.style.line_height, code_paint, text.typography.emoji_spacing, true, false, .{});
            return;
        }
    }

    var cursor_bl = first_baseline_bl;
    var physical = utils.source.lineIterator(source);
    while (physical.next()) |line| {
        const segment = line.text(source);
        if (segment.len == 0 and line.raw_end == source.len and source.len > 0 and source[source.len - 1] == '\n') break;
        _ = try drawCodeTextAtTop(ctx, x, baselineTop(cursor_bl, text.code.style.font_size), width, text.code.style.line_height, segment, text.code.style.font, text.code.style.font_size, code_paint.colors.get(.plain), text.typography.emoji_spacing);
        cursor_bl -= text.code.style.line_height;
    }
}

const MarkdownCodeBlockPlacement = struct {
    frame: Frame,
    content_x: f32,
    content_width: f32,
    first_baseline_bl: f32,
};

const MarkdownCodeBlockMeasure = struct {
    left: f32,
    right: f32,
    top_over_baseline: f32,
    bottom_under_baseline: f32,
};

fn measureMarkdownCodeBlockContent(ctx: *DrawContext, source: []const u8, width: f32, text: TextPaint, code_paint: CodePaint) !MarkdownCodeBlockMeasure {
    const baseline_bl = Defaults.height * 0.5;
    var measurement = MeasurementScope.init(ctx);
    try measurement.begin();
    defer measurement.deinit();

    try drawMarkdownCodeBlockContent(ctx, 0, baseline_bl, width, source, text, code_paint);
    const line_count: f32 = @floatFromInt(@max(physicalCodeLineCount(source), 1));
    const baseline_from_top = try lineBaselineFromTop(ctx, text.code.style.font, text.code.style.font_size, text.code.style.line_height);
    const default_height = @max(line_count * text.code.style.line_height, baseline_from_top);
    const bottom_under_baseline = @max(default_height - baseline_from_top, 0);
    // Include every source line's logical band, including leading/trailing blanks.
    if (try measurement.inkFrame()) |ink| {
        return .{
            .left = ink.x,
            .right = ink.x + ink.width,
            .top_over_baseline = @max(baseline_from_top, ink.y + ink.height - baseline_bl),
            .bottom_under_baseline = @max(bottom_under_baseline, baseline_bl - ink.y),
        };
    }

    return .{
        .left = 0,
        .right = 1,
        .top_over_baseline = baseline_from_top,
        .bottom_under_baseline = bottom_under_baseline,
    };
}

fn physicalCodeLineCount(source: []const u8) usize {
    if (source.len == 0) return 1;
    var count = utils.source.lineCount(source);
    if (source[source.len - 1] == '\n' and count > 1) count -= 1;
    return count;
}

fn markdownCodeBlockPlacement(x: f32, top_bl: f32, width: f32, measured: MarkdownCodeBlockMeasure, text: TextPaint) MarkdownCodeBlockPlacement {
    const box_top = top_bl;
    const first_baseline_bl = box_top - text.code.chrome.pad_y - measured.top_over_baseline;
    const content_left = x + text.code.chrome.pad_x + measured.left;
    const content_right = x + text.code.chrome.pad_x + measured.right;
    const frame_x = @min(x, content_left - text.code.chrome.pad_x);
    const frame_right = @max(x + width, content_right + text.code.chrome.pad_x);
    const box_height = text.code.chrome.pad_y * 2 + measured.top_over_baseline + measured.bottom_under_baseline;
    const box_bottom = box_top - box_height;
    return .{
        .frame = .{ .x = frame_x, .y = box_bottom, .width = @max(frame_right - frame_x, 1), .height = @max(box_height, 1) },
        .content_x = x + text.code.chrome.pad_x,
        .content_width = @max(width - text.code.chrome.pad_x * 2, 1),
        .first_baseline_bl = first_baseline_bl,
    };
}

fn markdownCodeBlockContent(allocator: Allocator, block: *const Block) ![]u8 {
    const paragraph = block.paragraph orelse return allocator.dupe(u8, "");
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (paragraph.lines.items, 0..) |line, line_index| {
        for (line.runs.items) |run| try out.appendSlice(allocator, run.text);
        if (line_index + 1 < paragraph.lines.items.len) try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn drawTable(ctx: *DrawContext, x: f32, top_bl: f32, width: f32, block: *const Block, text: TextPaint) !f32 {
    const table = block.table orelse return top_bl;
    var layout = try table_layout.prepare(inlineContext(ctx), table, text, width);
    defer layout.deinit(ctx.allocator);
    const table_top_bl = top_bl - layout.border_width * 0.5;
    const table_x = x + layout.border_width * 0.5;
    var body_row_index: usize = 0;
    for (layout.rows) |*row| {
        const fill: core.render_paint.VectorFillPaint = if (row.header) text.markdown.table.header_fill else if (body_row_index % 2 == 1) text.markdown.table.alt_row_fill else .{};
        if (!row.header) body_row_index += 1;
        var cell_x = table_x;
        for (layout.column_widths, 0..) |column_width, column_index| {
            try drawBox(ctx, .{ .x = cell_x, .y = table_top_bl - row.top - row.height, .width = column_width, .height = row.height }, 0, fill, text.markdown.table.grid, .center);
            if (column_index < row.cells.len) {
                const cell = &row.cells[column_index];
                try drawPreparedInlineBlock(ctx, cell_x + text.markdown.table.cell_pad_x, table_top_bl - row.content_top, layout.contentWidth(column_index), &cell.content, cell.alignment);
            }
            cell_x += column_width;
        }
    }
    return top_bl - layout.height - layout.border_width;
}

fn drawPreparedInlineBlock(ctx: *DrawContext, x: f32, top_bl: f32, width: f32, block: *inline_layout.PreparedBlock, alignment: HorizontalAlign) !void {
    for (block.segments) |*segment| {
        try std.Io.checkCancel(ctx.io);
        switch (segment.content) {
            .paragraph => |*paragraph| {
                const baseline = top_bl - segment.top - @as(f32, @floatCast(paragraph.prepared.layout.default_ascent));
                _ = try drawPreparedParagraph(ctx, x, baseline, width, paragraph.spans, block.paint, &paragraph.prepared, alignment);
            },
            .display_math => |math| {
                const frame = Frame{ .x = alignedX(x, width, math.size.width, alignment), .y = top_bl - segment.top - math.size.height, .width = math.size.width, .height = math.size.height };
                try placeLatexPdf(ctx, frame, math.asset.path, math.asset.page_index);
            },
        }
    }
}

fn drawInlineLines(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, lines: []const Line, text: TextPaint, wrap: bool) !f32 {
    var cursor_bl = baseline_bl;
    for (lines) |line| {
        if (lineContainsDisplayMath(line)) {
            cursor_bl = try drawLineWithDisplayMath(ctx, x, cursor_bl, width, line, text, wrap);
            continue;
        }
        var spans = std.ArrayList(InlineSpan).empty;
        defer spans.deinit(ctx.allocator);
        defer deinitInlineSpans(ctx.allocator, spans.items);
        try inline_layout.prepareLineSpans(inlineContext(ctx), line, text, &spans);
        cursor_bl = try drawParagraphAligned(ctx, x, cursor_bl, width, spans.items, paragraphPaint(text), wrap, text.typography.horizontal_align);
    }
    if (lines.len == 0) cursor_bl -= text.typography.line_height;
    return cursor_bl;
}

fn markdownBlocksConstrainedLogicalWidth(ctx: *DrawContext, blocks: []const *Block, text: TextPaint, list_depth: usize, width: f32) anyerror!f32 {
    var max_width: f32 = 0;
    for (blocks) |block| {
        const block_width = switch (block.kind) {
            .paragraph, .heading => blk: {
                const paragraph = block.paragraph orelse break :blk 0;
                const block_text = markdownBlockText(text, block);
                break :blk try inlineLinesConstrainedLogicalWidth(ctx, paragraph.lines.items, block_text, width, block_text.wrap);
            },
            .code_block => try markdownCodeBlockConstrainedLogicalWidth(ctx, block, text, width),
            .block_quote => try markdownQuoteConstrainedLogicalWidth(ctx, block, text, list_depth, width),
            .bullet_list, .ordered_list => try markdownListConstrainedLogicalWidth(ctx, block, text, list_depth, width),
            .table => try markdownTableConstrainedLogicalWidth(ctx, block, text, width),
        };
        max_width = @max(max_width, block_width);
    }
    return max_width;
}

fn markdownQuoteConstrainedLogicalWidth(ctx: *DrawContext, block: *const Block, text: TextPaint, list_depth: usize, width: f32) !f32 {
    const quote = block.quote orelse return 0;
    const paint = text.markdown.quote;
    const quote_width = @max(width - paint.inset, 1);
    const content_width = @max(quote_width - paint.pad_x * 2, 1);
    const child_width = try markdownBlocksConstrainedLogicalWidth(ctx, quote.blocks.items, markdownQuoteText(text), list_depth, content_width);
    return paint.inset + paint.pad_x * 2 + child_width;
}

fn markdownListConstrainedLogicalWidth(ctx: *DrawContext, block: *const Block, text: TextPaint, list_depth: usize, width: f32) anyerror!f32 {
    const list = block.list orelse return 0;
    const list_inset: f32 = if (list_depth == 0) @max(text.markdown.list.inset, 0) else @max(text.markdown.list.indent, 0);
    const item_width = @max(width - list_inset, 1);
    var max_width: f32 = 0;
    for (list.items.items, 0..) |item, item_index| {
        const marker = try listMarker(ctx.allocator, block.kind, list_depth, list.start + item_index);
        defer ctx.allocator.free(marker);
        const marker_width = try measureText(ctx, marker, text.typography.font, text.typography.font_size);
        const marker_gap = @max(@as(f32, 8.0), text.typography.font_size * 0.35);
        const content_width = @max(item_width - marker_width - marker_gap, 1);
        const item_content_width = try markdownBlocksConstrainedLogicalWidth(ctx, item.blocks.items, text, list_depth + 1, content_width);
        max_width = @max(max_width, list_inset + marker_width + marker_gap + item_content_width);
    }
    return max_width;
}

fn markdownCodeBlockConstrainedLogicalWidth(ctx: *DrawContext, block: *const Block, text: TextPaint, width: f32) !f32 {
    const source_text = try markdownCodeBlockContent(ctx.allocator, block);
    defer ctx.allocator.free(source_text);
    const code_paint: CodePaint = .{ .language = block.language, .colors = text.code.style.colors };
    const content_width = @max(width - text.code.chrome.pad_x * 2, 1);
    const measured = try measureMarkdownCodeBlockContent(ctx, source_text, content_width, text, code_paint);
    const placement = markdownCodeBlockPlacement(
        0,
        Defaults.height * 0.5,
        width,
        measured,
        text,
    );
    return placement.frame.width;
}

fn markdownTableConstrainedLogicalWidth(ctx: *DrawContext, block: *const Block, text: TextPaint, width: f32) !f32 {
    const table = block.table orelse return 0;
    var layout = try table_layout.prepare(inlineContext(ctx), table, text, width);
    defer layout.deinit(ctx.allocator);
    return layout.logical_width;
}

fn inlineLinesConstrainedLogicalWidth(ctx: *DrawContext, lines: []const Line, text: TextPaint, width: f32, wrap: bool) !f32 {
    var max_width: f32 = 0;
    for (lines) |line| {
        max_width = @max(max_width, try inlineLineConstrainedLogicalWidth(ctx, line, text, width, wrap));
    }
    return max_width;
}

fn inlineLineConstrainedLogicalWidth(ctx: *DrawContext, line: Line, text: TextPaint, width: f32, wrap: bool) !f32 {
    if (!lineContainsDisplayMath(line)) {
        var spans = std.ArrayList(InlineSpan).empty;
        defer spans.deinit(ctx.allocator);
        defer deinitInlineSpans(ctx.allocator, spans.items);
        try inline_layout.prepareLineSpans(inlineContext(ctx), line, text, &spans);
        return paragraphLogicalWidth(ctx, spans.items, paragraphPaint(text), width, wrap);
    }

    const runs = line.runs.items;
    var max_width: f32 = 0;
    var segment_start: usize = 0;
    var index: usize = 0;
    while (index < runs.len) {
        if (runs[index].kind != .display_math) {
            index += 1;
            continue;
        }

        if (segment_start < index) {
            max_width = @max(max_width, try inlineRunSliceConstrainedLogicalWidth(ctx, runs[segment_start..index], text, width, wrap));
        }

        const display_start = index;
        while (index < runs.len and runs[index].kind == .display_math) : (index += 1) {}
        const source_text = try displayMathSource(ctx.allocator, runs[display_start..index]);
        defer ctx.allocator.free(source_text);
        if (source_text.len > 0) {
            const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), source_text, ctx.latex_preamble, ctx.latex_engine, .display_math);
            defer ctx.allocator.free(asset.path);
            const fitted = displayMathBlockSize(asset, width, text);
            max_width = @max(max_width, fitted.width);
        }
        segment_start = index;
    }

    if (segment_start < runs.len) {
        max_width = @max(max_width, try inlineRunSliceConstrainedLogicalWidth(ctx, runs[segment_start..], text, width, wrap));
    }
    return max_width;
}

fn inlineRunSliceConstrainedLogicalWidth(ctx: *DrawContext, runs: []const Run, text: TextPaint, width: f32, wrap: bool) !f32 {
    var spans = std.ArrayList(InlineSpan).empty;
    defer spans.deinit(ctx.allocator);
    defer deinitInlineSpans(ctx.allocator, spans.items);
    try inline_layout.prepareRunSpans(inlineContext(ctx), runs, text, &spans);
    return paragraphLogicalWidth(ctx, spans.items, paragraphPaint(text), width, wrap);
}

fn paragraphLogicalWidth(ctx: *DrawContext, spans: []const InlineSpan, paint: ParagraphPaint, width: f32, wrap: bool) !f32 {
    var prepared = try inline_layout.prepareParagraph(inlineContext(ctx), spans, paint, width, wrap);
    defer prepared.deinit(ctx.allocator);
    return @floatCast(prepared.layout.native.logical_bounds.width);
}

fn drawLineWithDisplayMath(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, line: Line, text: TextPaint, wrap: bool) !f32 {
    return drawLineWithDisplayMathWithAlign(ctx, x, baseline_bl, width, line, text, wrap, text.typography.horizontal_align, text.math.horizontal_align);
}

fn drawLineWithDisplayMathWithAlign(
    ctx: *DrawContext,
    x: f32,
    baseline_bl: f32,
    width: f32,
    line: Line,
    text: TextPaint,
    wrap: bool,
    inline_align: HorizontalAlign,
    display_math_align: HorizontalAlign,
) !f32 {
    const runs = line.runs.items;
    var cursor_bl = baseline_bl;
    var segment_start: usize = 0;
    var index: usize = 0;
    while (index < runs.len) {
        if (runs[index].kind != .display_math) {
            index += 1;
            continue;
        }

        if (segment_start < index) {
            cursor_bl = try drawInlineRunSliceAligned(ctx, x, cursor_bl, width, runs[segment_start..index], text, wrap, inline_align);
        }

        const display_start = index;
        while (index < runs.len and runs[index].kind == .display_math) : (index += 1) {}
        const source = try displayMathSource(ctx.allocator, runs[display_start..index]);
        defer ctx.allocator.free(source);
        if (source.len > 0) {
            cursor_bl = try drawDisplayMathBlockAligned(ctx, x, cursor_bl, width, source, text, display_math_align);
        }
        segment_start = index;
    }

    if (segment_start < runs.len) {
        cursor_bl = try drawInlineRunSliceAligned(ctx, x, cursor_bl, width, runs[segment_start..], text, wrap, inline_align);
    }
    return cursor_bl;
}

fn drawInlineRunSliceAligned(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, runs: []const Run, text: TextPaint, wrap: bool, horizontal_align: HorizontalAlign) !f32 {
    var spans = std.ArrayList(InlineSpan).empty;
    defer spans.deinit(ctx.allocator);
    defer deinitInlineSpans(ctx.allocator, spans.items);
    try inline_layout.prepareRunSpans(inlineContext(ctx), runs, text, &spans);
    if (spans.items.len == 0) return baseline_bl;
    return try drawParagraphAligned(ctx, x, baseline_bl, width, spans.items, paragraphPaint(text), wrap, horizontal_align);
}

fn drawDisplayMathBlockAligned(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, source: []const u8, text: TextPaint, horizontal_align: HorizontalAlign) !f32 {
    const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), source, ctx.latex_preamble, ctx.latex_engine, .display_math);
    defer ctx.allocator.free(asset.path);
    const fitted = displayMathBlockSize(asset, width, text);
    const draw_width = fitted.width;
    const draw_height = fitted.height;
    const vertical_pad = inline_layout.displayMathGap(text);
    const block_height = draw_height + vertical_pad * 2.0;
    const baseline_from_top = try lineBaselineFromTop(ctx, text.typography.font, text.typography.font_size, text.typography.line_height);
    const block_top = baseline_bl + baseline_from_top;
    const block_bottom = block_top - block_height;
    const draw_frame = Frame{
        .x = alignedX(x, width, draw_width, horizontal_align),
        .y = block_bottom + vertical_pad,
        .width = draw_width,
        .height = draw_height,
    };
    try placeLatexPdf(ctx, draw_frame, asset.path, asset.page_index);
    return block_bottom - baseline_from_top;
}

fn drawParagraphAligned(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, spans: []InlineSpan, paint: ParagraphPaint, wrap: bool, horizontal_align: HorizontalAlign) !f32 {
    return (try drawParagraphWithAlignment(ctx, x, baseline_bl, width, spans, paint, wrap, horizontal_align)).next_baseline;
}

const ParagraphPlacement = struct { next_baseline: f32, logical_width: f32 };

fn drawParagraphWithAlignment(
    ctx: *DrawContext,
    x: f32,
    baseline_bl: f32,
    width: f32,
    spans: []InlineSpan,
    paint: ParagraphPaint,
    wrap: bool,
    horizontal_align: HorizontalAlign,
) !ParagraphPlacement {
    var prepared = try inline_layout.prepareParagraph(inlineContext(ctx), spans, paint, width, wrap);
    defer prepared.deinit(ctx.allocator);
    return drawPreparedParagraph(ctx, x, baseline_bl, width, spans, paint, &prepared, horizontal_align);
}

fn drawPreparedParagraph(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, spans: []InlineSpan, paint: ParagraphPaint, prepared: *const PreparedParagraph, horizontal_align: HorizontalAlign) !ParagraphPlacement {
    const layout = prepared.layout;
    const top_y = toTopY(baseline_bl) - layout.default_ascent;
    if (ctx.measurement_bounds) |bounds| {
        if (bounds.first_baseline == null and layout.native.line_count > 0) bounds.first_baseline = @floatCast(top_y + layout.native.lines[0].baseline_y);
    }
    var has_background = false;
    for (spans) |span| {
        if (span.background != null) {
            has_background = true;
            break;
        }
    }
    if (has_background) {
        // Emit all backgrounds before glyphs and inline assets, so adjacent paint
        // fragments cannot cover each other's ink.
        for (layout.native.lines[0..layout.native.line_count]) |line| {
            try std.Io.checkCancel(ctx.io);
            const line_x = alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
            for (line.run_start..line.run_start + line.run_count) |run_index| {
                var fragments = inline_layout.Fragments.init(prepared, run_index);
                while (fragments.next()) |fragment| {
                    const span = &spans[fragment.span_index];
                    if (span.content != .text) continue;
                    if (span.background) |fill| {
                        var rect = inline_layout.fragmentBackground(layout, run_index, fragment.start, fragment.end, line.logical_bounds.y, line.logical_bounds.height);
                        rect.x += line_x;
                        rect.y += top_y;
                        try drawParagraphBackground(ctx, rect, fill);
                    }
                }
            }
        }
        var background_object: usize = 0;
        for (spans) |span| {
            if (span.content == .text) continue;
            const position = layout.objects[background_object];
            background_object += 1;
            if (span.background) |fill| {
                const line = layout.native.lines[position.line_index];
                const line_x = alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
                try drawParagraphBackground(ctx, .{ .x = line_x + position.x, .y = top_y + line.logical_bounds.y, .width = span.width, .height = line.logical_bounds.height }, fill);
            }
        }
    }
    for (layout.native.lines[0..layout.native.line_count]) |line| {
        try std.Io.checkCancel(ctx.io);
        const line_x = alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
        for (line.run_start..line.run_start + line.run_count) |run_index| {
            var fragments = inline_layout.Fragments.init(prepared, run_index);
            while (fragments.next()) |fragment| {
                try drawParagraphFragment(ctx, layout, run_index, fragment.start, fragment.end, &spans[fragment.span_index], prepared.starts[fragment.span_index], line_x, top_y, paint);
            }
        }
    }
    var object_index: usize = 0;
    for (spans) |*span| switch (span.content) {
        .text => {},
        .latex, .icon => {
            const position = layout.objects[object_index];
            object_index += 1;
            const line = layout.native.lines[position.line_index];
            const line_x = alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
            const frame = Frame{
                .x = line_x + @as(f32, @floatCast(position.x)),
                .y = Defaults.height - @as(f32, @floatCast(top_y + position.baseline_y)) - span.baseline_from_bottom,
                .width = span.width,
                .height = span.height,
            };
            switch (span.content) {
                .latex => |latex| try placeLatexPdf(ctx, frame, latex.path, latex.page_index),
                .icon => |icon| try drawSvgFrameTinted(ctx, frame, icon.path, span.color),
                .text => unreachable,
            }
        },
    };
    return .{ .next_baseline = @floatCast(Defaults.height - top_y - layout.native.logical_bounds.height - layout.default_ascent), .logical_width = @floatCast(layout.native.logical_bounds.width) };
}

fn drawParagraphBackground(ctx: *DrawContext, rect: render_ir.Rect, fill: core.render_paint.VectorFillPaint) !void {
    if (rect.width <= 0 or rect.height <= 0 or !fill.isVisible()) return;
    const color = fill.opaqueSolidColor() orelse return paintRect(ctx, rect, 0, fill, null);
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).fillRect(ctx.allocator, rect, color);
}

fn drawParagraphFragment(ctx: *DrawContext, layout: *const render_text.paragraph.Layout, run_index: usize, start: usize, end: usize, span: *InlineSpan, span_start: usize, line_x: f32, top_y: f64, paint: ParagraphPaint) !void {
    const run = layout.native.runs[run_index];
    const clusters = layout.native.clusters[start..end];
    const first = clusters[0];
    const last = clusters[clusters.len - 1];
    const x = line_x + run.x + first.x;
    const baseline_y = top_y + run.baseline_y;
    const advance = last.x + last.advance_x - first.x;
    const decoration = spanDecoration(span);
    if (ctx.measurement_bounds) |bounds| {
        if (inline_layout.fragmentInk(layout, run_index, start, end, decoration)) |ink| bounds.include(.{ .x = line_x + ink.x, .y = top_y + ink.y, .width = ink.width, .height = ink.height });
        if (!ctx.capture_measurement_content) return;
    }
    const emitter = activeEmitter(ctx);
    const had_synthetic_font = if (emitter.text_failure) |failure| failure.synthetic_font != null else false;
    var fragment = try render_text.paragraphFragment(ctx.allocator, ctx.io, emitter.resources, emitter.fonts, layout, run_index, start, end, span.font, paint.font_size, emitter.text_failure);
    var owns_fragment = true;
    errdefer if (owns_fragment) fragment.deinit(ctx.allocator);
    if (!had_synthetic_font) if (ctx.command_failure) |failure| if (failure.text_failure.synthetic_font) |*synthetic| {
        if (span.content_range) |content_range| {
            const offset = @min(first.source_start, last.source_start) - span_start;
            const resolved = synthetic.contentRange(content_range, offset);
            failure.recordContentRange(resolved.start, resolved.end);
        }
    };
    owns_fragment = false;
    const text_item = try emitter.textLayoutBaseline(ctx.allocator, x, baseline_y, @max(advance, 1), fragment, paint.font_size, span.color, decoration);
    if (span.link_url) |url| {
        const target = if (isInternalLink(url)) url[1..] else url;
        if (target.len > 0) {
            const links = ctx.link_annotations orelse return error.MissingRenderAnnotationSink;
            const owned_target = try ctx.allocator.dupe(u8, target);
            errdefer ctx.allocator.free(owned_target);
            try links.append(ctx.allocator, .{ .kind = if (isInternalLink(url)) .dest else .uri, .target = owned_target, .x = @floatCast(x), .y = @floatCast(baseline_y - paint.font_size), .width = @floatCast(@max(advance, 1)), .height = paint.line_height, .text_item = text_item });
        }
    }
}

fn drawCodeTextAtTop(
    ctx: *DrawContext,
    x: f32,
    y_top: f32,
    width: f32,
    line_height: f32,
    content: []const u8,
    font: FontFace,
    font_size: f32,
    color: Color,
    emoji_spacing: f32,
) !f32 {
    return drawPlainTextAtTopWithOptions(ctx, x, y_top, width, line_height, content, font, font_size, color, false, emoji_spacing);
}

fn drawPlainTextAtTopWithOptions(
    ctx: *DrawContext,
    x: f32,
    y_top: f32,
    width: f32,
    line_height: f32,
    content: []const u8,
    font: FontFace,
    font_size: f32,
    color: Color,
    wrap: bool,
    emoji_spacing: f32,
) !f32 {
    var spans = std.ArrayList(InlineSpan).empty;
    defer spans.deinit(ctx.allocator);
    defer deinitInlineSpans(ctx.allocator, spans.items);
    try inline_layout.appendTextSpan(inlineContext(ctx), &spans, content, font, color, null, false, false, .{}, null);
    const paint = ParagraphPaint{
        .font = font,
        .font_size = font_size,
        .line_height = line_height,
        .emoji_spacing = emoji_spacing,
        .inline_math_spacing = 0,
    };
    const baseline_bl = Defaults.height - (y_top + font_size);
    const placed = try drawParagraphWithAlignment(ctx, x, baseline_bl, width, spans.items, paint, wrap, .left);
    return placed.logical_width;
}

fn drawHighlightedCodeLines(
    ctx: *DrawContext,
    x: f32,
    first_baseline_bl: f32,
    width: f32,
    content: []const u8,
    font: FontFace,
    font_size: f32,
    line_height: f32,
    code: CodePaint,
    emoji_spacing: f32,
    trim_trailing_empty_line: bool,
    wrap: bool,
    rows: CodeRows,
) !f32 {
    const language = code.language orelse {
        var cursor_bl = first_baseline_bl;
        var plain_lines = utils.source.lineIterator(content);
        while (plain_lines.next()) |line_view| {
            const line = line_view.text(content);
            if (trim_trailing_empty_line and line.len == 0 and line_view.raw_end == content.len and content.len > 0 and content[content.len - 1] == '\n') break;
            cursor_bl -= try drawCodeLine(ctx, x, baselineTop(cursor_bl, font_size), width, line, font, font_size, line_height, code, emoji_spacing, wrap, rows.background(line_view.number));
        }
        return first_baseline_bl - cursor_bl;
    };

    var highlighted_content = try highlightCodeContent(ctx, language, content);
    defer highlighted_content.deinit();
    var highlighted = highlight_spans.Cursor{ .segments = highlighted_content.segments() };

    var cursor_bl = first_baseline_bl;
    var lines = utils.source.lineIterator(content);
    while (lines.next()) |line_view| {
        const line = line_view.text(content);
        if (trim_trailing_empty_line and line.len == 0 and line_view.raw_end == content.len and content.len > 0 and content[content.len - 1] == '\n') break;
        const line_start = line_view.span.start;
        const line_end = line_view.span.end;
        cursor_bl -= try drawHighlightedCodeLine(ctx, x, baselineTop(cursor_bl, font_size), width, content, line_start, line_end, &highlighted, font, font_size, line_height, code, emoji_spacing, wrap, rows.background(line_view.number));
    }
    return first_baseline_bl - cursor_bl;
}

fn highlightCodeContent(ctx: *DrawContext, language: []const u8, content: []const u8) !syntax_highlight.Result {
    var local_cache = syntax_highlight.Cache.init(std.heap.smp_allocator, ctx.io);
    defer local_cache.deinit();
    const cache = ctx.highlight_cache orelse &local_cache;
    var failure: syntax_highlight.Failure = .none;
    return cache.highlight(ctx.highlight_languages, language, content, &failure) catch |err| {
        try recordSyntaxHighlightFailure(ctx, failure);
        return err;
    };
}

fn drawHighlightedCodeLine(
    ctx: *DrawContext,
    x: f32,
    y_top: f32,
    width: f32,
    content: []const u8,
    line_start: usize,
    line_end: usize,
    highlighted: *highlight_spans.Cursor,
    font: FontFace,
    font_size: f32,
    line_height: f32,
    code: CodePaint,
    emoji_spacing: f32,
    wrap: bool,
    background: ?core.render_paint.VectorFillPaint,
) !f32 {
    var spans = std.ArrayList(InlineSpan).empty;
    defer spans.deinit(ctx.allocator);
    defer deinitInlineSpans(ctx.allocator, spans.items);
    var pos = line_start;
    var line_background = background;
    while (highlighted.next(pos, line_end)) |segment| {
        if (line_background == null) {
            if (segment.background_role) |role| line_background = solidFill(code.backgrounds.get(role));
        }
        const color = if (segment.role) |role| code.colors.get(role) else code.colors.get(.plain);
        try inline_layout.appendTextSpan(inlineContext(ctx), &spans, content[segment.start..segment.end], font, color, null, false, false, .{}, .{ .start = segment.start, .end = segment.end });
        pos = segment.end;
    }
    return drawCodeSpans(ctx, x, y_top, width, spans.items, font, font_size, line_height, emoji_spacing, wrap, line_background);
}

fn recordSyntaxHighlightFailure(ctx: *DrawContext, failure: syntax_highlight.Failure) !void {
    const command_failure = ctx.command_failure orelse return;
    const message = try failure.messageAlloc(ctx.allocator) orelse return;
    defer ctx.allocator.free(message);
    try command_failure.record(message);
}

fn layoutCodeBlock(ctx: *DrawContext, frame: Frame, content: []const u8, code: CodeBlockPaint) !f32 {
    const style = code.style;
    const ranges: []const core.markdown.CodeLineRange = if (code.highlight_lines.len != 0)
        try core.markdown.parseCodeLineRanges(ctx.allocator, code.highlight_lines)
    else
        &.{};
    defer if (ranges.len != 0) ctx.allocator.free(ranges);
    const first_baseline = try baselineBlForBox(ctx, frame, style.font, style.font_size, style.line_height);
    const language = if (code.language) |lang| (if (utils.highlight.findLanguage(ctx.highlight_languages, lang) != null) lang else null) else null;
    const height = try drawHighlightedCodeLines(ctx, frame.x, first_baseline, frame.width, content, style.font, style.font_size, style.line_height, .{ .language = language, .colors = style.colors, .backgrounds = style.backgrounds }, code.emoji_spacing, false, code.wrap, .{ .ranges = ranges, .fill = style.line_highlight_fill });
    return @max(height, style.line_height);
}

fn drawCodeLine(
    ctx: *DrawContext,
    x: f32,
    y_top: f32,
    width: f32,
    line: []const u8,
    font: FontFace,
    font_size: f32,
    line_height: f32,
    code: CodePaint,
    emoji_spacing: f32,
    wrap: bool,
    background: ?core.render_paint.VectorFillPaint,
) !f32 {
    if (code.language == null or !std.ascii.eqlIgnoreCase(code.language.?, "python")) {
        var plain = [_]InlineSpan{.{ .text = line, .font = font, .color = code.colors.get(.plain) }};
        return drawCodeSpans(ctx, x, y_top, width, &plain, font, font_size, line_height, emoji_spacing, wrap, background);
    }

    var spans = std.ArrayList(InlineSpan).empty;
    defer spans.deinit(ctx.allocator);
    defer deinitInlineSpans(ctx.allocator, spans.items);
    var index: usize = 0;
    while (index < line.len) {
        const start = index;
        const byte = line[index];
        const color = if (byte == '#') blk: {
            index = line.len;
            break :blk code.colors.get(.comment);
        } else if (byte == '"' or byte == '\'') blk: {
            index = utils.source.skipQuotedString(line, index, line.len, byte);
            break :blk code.colors.get(.string);
        } else if (utils.source.isIdentifierStart(byte)) blk: {
            index += 1;
            while (index < line.len and utils.source.isIdentifierContinue(line[index])) index += 1;
            break :blk if (isPythonKeyword(line[start..index])) code.colors.get(.keyword) else code.colors.get(.plain);
        } else blk: {
            index = @min(index + (std.unicode.utf8ByteSequenceLength(byte) catch 1), line.len);
            break :blk code.colors.get(.plain);
        };
        try inline_layout.appendTextSpan(inlineContext(ctx), &spans, line[start..index], font, color, null, false, false, .{}, .{ .start = start, .end = index });
    }
    return drawCodeSpans(ctx, x, y_top, width, spans.items, font, font_size, line_height, emoji_spacing, wrap, background);
}

const CodeRows = struct {
    ranges: []const core.markdown.CodeLineRange = &.{},
    fill: core.render_paint.VectorFillPaint = .{},

    fn background(self: CodeRows, line: usize) ?core.render_paint.VectorFillPaint {
        return if (self.fill.isVisible() and core.markdown.containsCodeLine(self.ranges, line)) self.fill else null;
    }
};

fn drawCodeSpans(ctx: *DrawContext, x: f32, y_top: f32, width: f32, spans: []InlineSpan, font: FontFace, font_size: f32, line_height: f32, emoji_spacing: f32, wrap: bool, background: ?core.render_paint.VectorFillPaint) !f32 {
    const baseline = Defaults.height - y_top - font_size;
    const paint: ParagraphPaint = .{ .font = font, .font_size = font_size, .line_height = line_height, .emoji_spacing = emoji_spacing, .inline_math_spacing = 0 };
    var prepared = try inline_layout.prepareParagraph(inlineContext(ctx), spans, paint, width, wrap);
    defer prepared.deinit(ctx.allocator);
    if (background) |fill| {
        if (ctx.measurement_bounds == null or ctx.capture_measurement_content) {
            const rect = render_ir.Rect{ .x = x, .y = toTopY(baseline) - prepared.layout.default_ascent, .width = width, .height = @max(line_height, prepared.layout.native.logical_bounds.height) };
            if (fill.opaqueSolidColor()) |color| {
                try activeEmitter(ctx).fillRect(ctx.allocator, rect, color);
            } else {
                // Like the solid line background above, the item itself is
                // the only ink a captured measurement sees.
                const bounds = ctx.measurement_bounds;
                ctx.measurement_bounds = null;
                defer ctx.measurement_bounds = bounds;
                try paintRect(ctx, rect, 0, fill, null);
            }
        }
    }
    const placed = try drawPreparedParagraph(ctx, x, baseline, width, spans, paint, &prepared, .left);
    return @max(baseline - placed.next_baseline, line_height);
}

fn isPythonKeyword(segment: []const u8) bool {
    const keywords = [_][]const u8{
        "False",  "None",   "True",    "and",      "as",       "assert", "async",
        "await",  "break",  "class",   "continue", "def",      "del",    "elif",
        "else",   "except", "finally", "for",      "from",     "global", "if",
        "import", "in",     "is",      "lambda",   "nonlocal", "not",    "or",
        "pass",   "raise",  "return",  "try",      "while",    "with",   "yield",
    };
    for (keywords) |keyword| {
        if (std.mem.eql(u8, segment, keyword)) return true;
    }
    return false;
}

fn drawLatexCommand(ctx: *DrawContext, command: *const ObjectCommand, frame: Frame, latex: LatexPaint) !void {
    const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), command.content, command.latex_preamble, command.latex_engine, command.latex_kind);
    defer ctx.allocator.free(asset.path);
    const scale = @max(@as(f32, 1), latex.min_height / asset.height) * latex.scale;
    const draw_frame = fittedImageFrame(frame, .{ .width = asset.width * scale, .height = asset.height * scale }, latex.horizontal_align);
    try placeLatexPdf(ctx, draw_frame, asset.path, asset.page_index);
}

fn drawVectorAsset(ctx: *DrawContext, frame: Frame, content: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const is_pdf = asset != null and asset.?.format == .pdf;
    if (!is_pdf and core.fontawesome.parseSource(content) != null) {
        const icon = try artifacts.renderIconToSvg(artifactContext(ctx), content);
        defer ctx.allocator.free(icon.path);
        const fitted = fittedImageFrame(frame, scaledAssetSize(.{ .width = default_icon_size, .height = default_icon_size }, asset), assetAlignment(asset));
        try drawSvgFrame(ctx, fitted, icon.path, if (asset) |paint| paint.tint else null);
        return;
    }
    const source = try artifacts.resolveAssetPath(artifactContext(ctx), content);
    defer ctx.allocator.free(source);
    const extension = std.fs.path.extension(source);
    if (!is_pdf and std.ascii.eqlIgnoreCase(extension, ".svg")) {
        try drawSvgNatural(ctx, frame, source, asset);
        return;
    }
    if (is_pdf) {
        const size = try artifacts.pdfAssetSize(artifactContext(ctx), source, asset, .pdf);
        const fitted = fittedImageFrame(frame, scaledAssetSize(size, asset), assetAlignment(asset));
        const paint = asset.?;
        const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
        if (ctx.measurement_bounds) |bounds| {
            bounds.include(rect);
            if (!ctx.capture_measurement_content) return;
        }
        try activeEmitter(ctx).pdfPage(ctx.allocator, rect, source, paint.pdf_page - 1, paint.pdf_box, true);
        return;
    }
    return NativePdfError.UnsupportedAssetType;
}

fn drawRasterAsset(ctx: *DrawContext, frame: Frame, content: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const source = try artifacts.resolveAssetPath(artifactContext(ctx), content);
    defer ctx.allocator.free(source);
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(source), ".svg")) {
        try drawSvgNatural(ctx, frame, source, asset);
        return;
    }
    try drawRasterNatural(ctx, frame, source, asset);
}

fn drawRawText(
    ctx: *DrawContext,
    x: f32,
    y_top: f32,
    width: f32,
    content: []const u8,
    font: FontFace,
    font_size: f32,
    color: Color,
    wrap: bool,
    decoration: render_emitter.TextDecoration,
) !void {
    const baseline_y = y_top + font_size;
    if (ctx.measurement_bounds) |bounds| {
        if (content.len == 0) return;
        if (ctx.capture_measurement_content) {
            try activeEmitter(ctx).textBaseline(ctx.allocator, x, baseline_y, width, content, font, font_size, color, wrap, decoration);
            return;
        }
        const measurement = try text_measure.layout(ctx.allocator, content, font, font_size, width, wrap, .{
            .strikethrough = decoration.strikethrough,
            .underline = decoration.underline,
            .underline_opacity = @floatCast(decoration.underline_opacity),
            .underline_width = if (decoration.underline_width) |value| @floatCast(value) else null,
            .underline_offset = @floatCast(decoration.underline_offset),
        });
        const layout_y = baseline_y - measurement.first_baseline;
        const ink = measurement.ink_bounds;
        bounds.include(.{
            .x = x + ink.x,
            .y = layout_y + ink.y,
            .width = ink.width,
            .height = ink.height,
        });
        if (measurement.decoration_bounds) |decorated| bounds.include(.{
            .x = x + decorated.x,
            .y = layout_y + decorated.y,
            .width = decorated.width,
            .height = decorated.height,
        });
        return;
    }
    try activeEmitter(ctx).textBaseline(ctx.allocator, x, baseline_y, width, content, font, font_size, color, wrap, decoration);
}

fn isInternalLink(url: []const u8) bool {
    return url.len > 1 and url[0] == '#';
}

fn measureText(ctx: *DrawContext, content: []const u8, font: FontFace, font_size: f32) !f32 {
    return text_measure.advanceWidth(ctx.allocator, content, font, font_size);
}

fn lineBaselineFromTop(ctx: *DrawContext, font: FontFace, font_size: f32, line_height: f32) !f32 {
    const metrics = try text_measure.lineMetrics(ctx.allocator, font, font_size);
    return metrics.ascent + (line_height - metrics.ascent - metrics.descent) / 2;
}

fn baselineBlForBox(ctx: *DrawContext, frame: Frame, font: FontFace, font_size: f32, line_height: f32) !f32 {
    return frame.y + frame.height - try lineBaselineFromTop(ctx, font, font_size, line_height);
}

fn baselineTop(baseline_bl: f32, font_size: f32) f32 {
    return Defaults.height - baseline_bl - font_size;
}

fn listMarker(allocator: Allocator, kind: core.markdown.BlockKind, depth: usize, ordinal: usize) ![]const u8 {
    if (kind == .ordered_list) return std.fmt.allocPrint(allocator, "{d}.", .{ordinal});
    return allocator.dupe(u8, if (depth == 0) "•" else "◦");
}

fn drawRasterNatural(ctx: *DrawContext, frame: Frame, source: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const size = try artifacts.rasterAssetSize(artifactContext(ctx), source);
    const fitted = fittedImageFrame(frame, scaledAssetSize(size, asset), assetAlignment(asset));
    const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).raster(ctx.allocator, rect, source);
}

fn drawSvgNatural(ctx: *DrawContext, frame: Frame, svg_path: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const svg = try artifacts.svgAsset(artifactContext(ctx), svg_path);
    const fitted = fittedImageFrame(frame, scaledAssetSize(.{ .width = svg.width, .height = svg.height }, asset), assetAlignment(asset));
    const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).svg(ctx.allocator, rect, svg_path, if (asset) |paint| paint.tint else null);
}

fn drawSvgFrameTinted(ctx: *DrawContext, frame: Frame, svg_path: []const u8, color: Color) !void {
    try drawSvgFrame(ctx, frame, svg_path, color);
}

fn drawSvgFrame(ctx: *DrawContext, frame: Frame, svg_path: []const u8, tint: ?Color) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).svg(ctx.allocator, rect, svg_path, tint);
}

fn placeLatexPdf(
    ctx: *DrawContext,
    frame: Frame,
    path: []const u8,
    page_index: usize,
) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).latexPdf(ctx.allocator, rect, path, page_index);
}

const Size = artifacts.Size;

fn fitImageSize(size: Size, width: f32, height: ?f32) Size {
    var scale = @min(@as(f32, 1), width / size.width);
    if (height) |available| scale = @min(scale, available / size.height);
    return .{ .width = size.width * scale, .height = size.height * scale };
}

fn assetAlignment(asset: ?core.render_paint.AssetPaint) HorizontalAlign {
    return if (asset) |paint| paint.horizontal_align else .left;
}

fn fittedImageFrame(frame: Frame, size: Size, alignment: HorizontalAlign) Frame {
    const fitted = fitImageSize(size, frame.width, frame.height);
    return .{
        .x = alignedX(frame.x, frame.width, fitted.width, alignment),
        .y = frame.y + frame.height - fitted.height,
        .width = fitted.width,
        .height = fitted.height,
    };
}

fn assetScale(asset: ?core.render_paint.AssetPaint) f32 {
    if (asset) |paint| return paint.scale;
    return 1;
}

fn scaledAssetSize(size: Size, asset: ?core.render_paint.AssetPaint) Size {
    const scale = assetScale(asset);
    return .{
        .width = size.width * scale,
        .height = size.height * scale,
    };
}

fn fitLatexSize(source_width: f32, source_height: f32, max_width: f32, max_height: f32, latex: LatexPaint) Size {
    if (source_width <= 0 or source_height <= 0) return .{ .width = max_width, .height = max_height };
    return fitLatexObjectSize(source_width, source_height, max_width, max_height, latex);
}

fn fitLatexObjectSize(source_width: f32, source_height: f32, max_width: f32, max_height: f32, paint: LatexPaint) Size {
    const styled_height = @max(source_height * paint.scale, paint.min_height * paint.scale);
    const style_scale = styled_height / source_height;
    const styled_width = source_width * style_scale;
    const fit_scale = @min(@as(f32, 1.0), @min(max_width / styled_width, max_height / styled_height));
    return .{ .width = styled_width * fit_scale, .height = styled_height * fit_scale };
}

fn alignedX(x: f32, width: f32, content_width: f32, horizontal_align: HorizontalAlign) f32 {
    const slack = @max(width - content_width, 0);
    return switch (horizontal_align) {
        .left => x,
        .center => x + slack / 2,
        .right => x + slack,
    };
}

fn latexDocumentEntries(allocator: Allocator, entries: []const LatexBatchEntry) ![]latex_document.Entry {
    const document_entries = try allocator.alloc(latex_document.Entry, entries.len);
    for (entries, document_entries) |entry, *document_entry| {
        document_entry.* = .{ .source = entry.source, .kind = entry.kind };
    }
    return document_entries;
}

fn topOf(frame: Frame) f32 {
    return Defaults.height - frame.y - frame.height;
}

fn toTopY(bottom_y: f32) f32 {
    return Defaults.height - bottom_y;
}
