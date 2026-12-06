//! Layout measurements: the renderer measures an object's intrinsic size and
//! ink by drawing it into a scope that records bounds instead of items.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const render_emitter = @import("render_emitter");
const render_ir = @import("render");
const render_resources = @import("render_resources");
const render_text = @import("render_text");
const fingerprint = @import("../fingerprint.zig");
const latex_references = @import("../latex_references.zig");
const artifacts = @import("../artifacts.zig");
const cache_versions = @import("../cache_versions.zig");
const measurement_store = @import("render_measurements");
const syntax_highlight = @import("../syntax_highlight.zig");
const Allocator = std.mem.Allocator;
const Frame = core.Frame;
const Defaults = core.layout.Defaults;
const RenderKind = core.render_paint.RenderKind;
const ResolvedRender = core.render_paint.ResolvedRender;
const content_placement = core.placement;
const TextPaint = core.render_paint.TextPaint;
const CodeBlockPaint = core.render_paint.CodeBlockPaint;
const MarkdownDocument = core.markdown.MarkdownDocument;
const native_artifact_cache_version = cache_versions.native_artifacts;
const items = @import("../items.zig");
const preload = @import("preload.zig");
const diagnostics = @import("diagnostics.zig");
const vector = @import("vector.zig");
const markdown = @import("markdown.zig");
const code_blocks = @import("code.zig");
const assets = @import("assets.zig");
const NativePdfError = items.NativePdfError;
const DrawContext = items.DrawContext;
const artifactContext = items.artifactContext;
const MeasurementBounds = items.MeasurementBounds;
const activeEmitter = items.activeEmitter;
const LinkAnnotation = items.LinkAnnotation;
const DestinationAnnotation = items.DestinationAnnotation;
const CommandFailure = items.CommandFailure;
const ObjectCommand = items.ObjectCommand;
const deinitLinkAnnotations = items.deinitLinkAnnotations;
const deinitDestinationAnnotations = items.deinitDestinationAnnotations;
const lineBaselineFromTop = items.lineBaselineFromTop;
const commandUsesLatex = preload.commandUsesLatex;
const buildPreparedObjectLookup = preload.buildPreparedObjectLookup;
const createRenderCacheDirectory = preload.createRenderCacheDirectory;
const addMeasurementRenderDiagnostic = diagnostics.addMeasurementRenderDiagnostic;
const drawVectorPathOp = vector.drawVectorPathOp;
const drawObjectChrome = vector.drawObjectChrome;
const drawMarkdownBlocksAtTop = markdown.drawMarkdownBlocksAtTop;
const markdownFirstBlockText = markdown.markdownFirstBlockText;
const drawInlineLines = markdown.drawInlineLines;
const markdownBlocksConstrainedLogicalWidth = markdown.markdownBlocksConstrainedLogicalWidth;
const inlineLinesConstrainedLogicalWidth = markdown.inlineLinesConstrainedLogicalWidth;
const layoutCodeBlock = code_blocks.layoutCodeBlock;
const default_icon_size = assets.default_icon_size;
const isPdfAssetOp = assets.isPdfAssetOp;
const Size = assets.Size;
const assetAlignment = assets.assetAlignment;
const scaledAssetSize = assets.scaledAssetSize;

const layout_measurement_cache_version = measurement_store.version ++ ":table-v1:width-allocation-v1:path-ink-v1";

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
        cache_dir: []const u8,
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
        };
    }

    fn preparedObject(self: *const LayoutMeasurementScope, node_id: core.NodeId) ?*const core.prepared.PreparedObject {
        return self.prepared_objects.get(node_id);
    }
};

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

pub fn expandFrameToMeasuredInk(frame: Frame, render: ResolvedRender, maybe_ink: ?Frame) Frame {
    return core.LayoutBounds.expandFrame(frame, render.chrome.pad_x, render.chrome.pad_y, if (maybe_ink) |ink|
        inkBoundsFromFrame(ink, frame.x, frame.y + frame.height)
    else
        null);
}

pub const MeasurementScope = struct {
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

    pub fn init(ctx: *DrawContext) MeasurementScope {
        return .{
            .ctx = ctx,
            .previous_links = ctx.link_annotations,
            .previous_destinations = ctx.destinations,
            .previous_emitter = ctx.emitter,
            .previous_measurement_bounds = ctx.measurement_bounds,
            .previous_capture_measurement_content = ctx.capture_measurement_content,
        };
    }

    pub fn begin(self: *MeasurementScope) !void {
        try self.beginWithCapture(false);
    }

    pub fn beginCapturing(self: *MeasurementScope) !void {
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

    pub fn inkFrame(self: *MeasurementScope) !?Frame {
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

    pub fn end(self: *MeasurementScope) void {
        if (!self.active) return;
        self.ctx.link_annotations = self.previous_links;
        self.ctx.destinations = self.previous_destinations;
        self.ctx.emitter = self.previous_emitter;
        self.ctx.measurement_bounds = self.previous_measurement_bounds;
        self.ctx.capture_measurement_content = self.previous_capture_measurement_content;
        self.active = false;
    }

    pub fn commitCapturedContent(self: *MeasurementScope) !void {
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

    pub fn deinit(self: *MeasurementScope) void {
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
    const content_frame = content_placement.contentFrame(frame, render);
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
    const content_frame = content_placement.contentFrame(frame, command.render);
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
    const fitted = if (mode == .natural) styled else content_placement.fitSize(styled, width, if (command.frame.height > 0) height else null);
    const ink = core.LayoutBounds{
        .x = if (mode == .natural) 0 else content_placement.alignedX(0, width, fitted.width, paint.horizontal_align),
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
    const fitted = if (mode == .natural) scaled else content_placement.fitSize(scaled, width, if (command.frame.height > 0) height else null);
    return .{
        .width = fitted.width,
        .height = fitted.height,
        .ink_bounds = .{ .x = if (mode == .natural) 0 else content_placement.alignedX(0, width, fitted.width, assetAlignment(asset)), .width = fitted.width, .height = fitted.height },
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
