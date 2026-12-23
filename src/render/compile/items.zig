const std = @import("std");
const core = @import("core");
const utils = @import("utils");

const render_emitter = @import("render_emitter");
const render_ir = @import("render");
const render_resources = @import("render_resources");
const render_text = @import("render_text");
const render_compile = @import("../compile.zig");
const fingerprint = @import("fingerprint.zig");
const latex_references = @import("latex_references.zig");
const artifacts = @import("artifacts.zig");
const inline_layout = @import("inline.zig");
const cache_versions = @import("cache_versions.zig");
const page_cache = @import("page_cache.zig");
const syntax_highlight = @import("syntax_highlight.zig");
const text_measure = core.render_text_measure;

const Allocator = std.mem.Allocator;
const Color = core.render_paint.Color;
const Frame = core.Frame;
const Defaults = core.layout.Defaults;
const FontFace = core.font.Face;
const ResolvedRender = core.render_paint.ResolvedRender;
const content_placement = core.placement;
const MarkdownDocument = core.markdown.MarkdownDocument;
const LatexEngine = core.latex_config.LatexEngine;

const preload = @import("items/preload.zig");
const diagnostics = @import("items/diagnostics.zig");
const measuring = @import("items/measurement.zig");
const vector = @import("items/vector.zig");
const markdown = @import("items/markdown.zig");
const code_blocks = @import("items/code.zig");
const assets = @import("items/assets.zig");
const LatexFragmentKind = preload.LatexFragmentKind;
pub const preloadPreparedPageArtifacts = preload.preloadPreparedPageArtifacts;
pub const addFontFaceSubstitutionWarning = diagnostics.addFontFaceSubstitutionWarning;
const addObjectCommandDiagnostic = diagnostics.addObjectCommandDiagnostic;
const addObjectFontSubstitutionWarning = diagnostics.addObjectFontSubstitutionWarning;
pub const LayoutMeasurementScope = measuring.LayoutMeasurementScope;
const expandFrameToMeasuredInk = measuring.expandFrameToMeasuredInk;
const MeasurementScope = measuring.MeasurementScope;
const drawVectorPathOp = vector.drawVectorPathOp;
const drawObjectChrome = vector.drawObjectChrome;
const paintRect = vector.paintRect;
const drawTextCommand = markdown.drawTextCommand;
const layoutCodeBlock = code_blocks.layoutCodeBlock;
const isPdfAssetOp = assets.isPdfAssetOp;
const pdfAssetPlacement = assets.pdfAssetPlacement;
const drawLatexCommand = assets.drawLatexCommand;
const drawVectorAsset = assets.drawVectorAsset;
const drawRasterAsset = assets.drawRasterAsset;

pub const NativePdfError = error{
    ImageDecodeFailed,
    AssetConversionFailed,
    InvalidPdfCache,
    InvalidFontAwesomeIcon,
    UnsupportedAssetType,
    InvalidRenderPolicy,
};

pub const native_artifact_cache_version = cache_versions.native_artifacts;
const render_page_cache_version = cache_versions.render_page;

pub const DrawContext = struct {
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

pub fn inlineContext(ctx: *const DrawContext) inline_layout.Context {
    return .{ .assets = artifactContext(ctx), .text_cache = ctx.text_cache, .latex_preamble = ctx.latex_preamble, .latex_engine = ctx.latex_engine };
}

pub fn artifactContext(ctx: *const DrawContext) artifacts.Context {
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

pub const MeasurementBounds = struct {
    ink: ?render_ir.Rect = null,
    first_baseline: ?f32 = null,

    pub fn include(self: *MeasurementBounds, rect: render_ir.Rect) void {
        if (rect.width <= 0 or rect.height <= 0) return;
        self.ink = if (self.ink) |current| current.unioned(rect) else rect;
    }
};

pub fn activeEmitter(ctx: *DrawContext) *render_emitter.Emitter {
    const emitter = if (ctx.emitter) |*value| value else unreachable;
    emitter.text_failure = if (ctx.command_failure) |failure| &failure.text_failure else null;
    return emitter;
}

pub const LinkAnnotation = struct {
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

pub const DestinationAnnotation = struct {
    name: []const u8,
    x: f32,
    y: f32,

    fn deinit(self: DestinationAnnotation, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

pub const CommandFailure = struct {
    allocator: Allocator,
    message: ?[]u8 = null,
    text_failure: render_text.ShapeFailure = .{},
    content_start: ?usize = null,
    content_end: ?usize = null,

    pub fn deinit(self: *CommandFailure) void {
        if (self.message) |message| self.allocator.free(message);
        self.text_failure.deinit(self.allocator);
    }

    pub fn record(self: *CommandFailure, message: []const u8) !void {
        if (self.message != null) return;
        self.message = try self.allocator.dupe(u8, message);
    }

    pub fn recordArtifactFailure(context: *anyopaque, message: []const u8) anyerror!void {
        const self: *CommandFailure = @ptrCast(@alignCast(context));
        try self.record(message);
    }

    pub fn recordContentRange(self: *CommandFailure, start: usize, end: usize) void {
        if (self.content_start != null or self.content_end != null) return;
        self.content_start = start;
        self.content_end = @max(start, end);
    }
};

pub const Options = struct {
    jobs: ?usize = null,
    cache_dir: []const u8,
    highlight_languages: []const utils.highlight.Language = &.{},
    resource_cache: ?*render_resources.SourceCache = null,
};

pub const ObjectCommand = struct {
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
};

pub const Progress = struct {
    context: *anyopaque,
    artifactCompleted: *const fn (context: *anyopaque, completed: usize, total: usize) void,
};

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
            .resource_cache = self.options.resource_cache,
        }, self.latex_references, null);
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
    };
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
    try paintRect(&ctx, page_rect, 0, .solid(solid_background orelse Color{ .r = 1, .g = 1, .b = 1 }), null);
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

pub fn deinitLinkAnnotations(allocator: Allocator, links: []const LinkAnnotation) void {
    for (links) |link| link.deinit(allocator);
}

pub fn deinitDestinationAnnotations(allocator: Allocator, destinations: []const DestinationAnnotation) void {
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
    const content_frame = content_placement.contentFrame(command.frame, command.render);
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

pub fn drawRawText(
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

pub fn isInternalLink(url: []const u8) bool {
    return url.len > 1 and url[0] == '#';
}

pub fn measureText(ctx: *DrawContext, content: []const u8, font: FontFace, font_size: f32) !f32 {
    return text_measure.advanceWidth(ctx.allocator, content, font, font_size);
}

pub fn lineBaselineFromTop(ctx: *DrawContext, font: FontFace, font_size: f32, line_height: f32) !f32 {
    const metrics = try text_measure.lineMetrics(ctx.allocator, font, font_size);
    return metrics.ascent + (line_height - metrics.ascent - metrics.descent) / 2;
}

pub fn baselineBlForBox(ctx: *DrawContext, frame: Frame, font: FontFace, font_size: f32, line_height: f32) !f32 {
    return frame.y + frame.height - try lineBaselineFromTop(ctx, font, font_size, line_height);
}

pub fn baselineTop(baseline_bl: f32, font_size: f32) f32 {
    return Defaults.height - baseline_bl - font_size;
}

pub fn topOf(frame: Frame) f32 {
    return Defaults.height - frame.y - frame.height;
}

pub fn toTopY(bottom_y: f32) f32 {
    return Defaults.height - bottom_y;
}
