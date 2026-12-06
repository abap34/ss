const std = @import("std");
const core = @import("core");
const fonts = @import("ir/fonts.zig");
const geometry = @import("ir/geometry.zig");
pub const path = @import("ir/path.zig");
const ir_fingerprint = @import("ir/fingerprint.zig");
const resources = @import("ir/resources.zig");
const semantics = @import("ir/semantics.zig");
const text_ir = @import("ir/text.zig");
const validation = @import("ir/validation.zig");

pub const Rect = geometry.Rect;
pub const Point = geometry.Point;
pub const Transform = geometry.Transform;
pub const Clip = geometry.Clip;
pub const ValidationError = validation.Error;
pub const Fingerprint = ir_fingerprint.Digest;
pub const TextLayout = text_ir.Layout;
pub const TextLine = text_ir.Line;
pub const TextRun = text_ir.Run;
pub const TextCluster = text_ir.Cluster;
pub const TextDirection = text_ir.Direction;
pub const Glyph = text_ir.Glyph;
pub const FontInstanceId = fonts.Id;
pub const MathConstants = fonts.MathConstants;
pub const FontInstance = fonts.Instance;
pub const FontCatalog = fonts.Catalog;
pub const FontBuilder = fonts.Builder;
pub const FontSpec = fonts.Spec;
pub const ResourceId = resources.Id;
pub const ResourceKind = resources.Kind;
pub const Resource = resources.Resource;
pub const ResourceGraph = resources.Graph;
pub const identifyResource = resources.identify;
pub const ResourceMetadata = resources.Metadata;
pub const RasterMetadata = resources.RasterMetadata;
pub const RasterOrientation = resources.RasterOrientation;
pub const SvgMetadata = resources.SvgMetadata;
pub const SvgAlign = resources.SvgAlign;
pub const SvgScale = resources.SvgScale;
pub const PdfResourceMetadata = resources.PdfMetadata;
pub const PdfPageMetadata = resources.PdfPageMetadata;
pub const PdfBox = resources.PdfBox;
pub const SemanticId = semantics.Id;
pub const SemanticRole = semantics.Role;
pub const SemanticNode = semantics.Node;
pub const SemanticTree = semantics.Tree;

pub const ItemId = u64;

pub const SourceRange = struct {
    module_id: core.SourceModuleId,
    start: usize,
    end: usize,
};

pub const BlendMode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
};

pub const ItemHeader = struct {
    item_id: ItemId,
    node_id: ?core.NodeId,
    source: ?SourceRange = null,
    semantic_id: ?SemanticId = null,
    bounds: Rect,
    ink_bounds: Rect,
    transform: Transform = .{},
    clip: ?Clip = null,
    opacity: f64 = 1,
    blend_mode: BlendMode = .normal,
    paint_index: u32,
};

pub const PathCommand = path.Command;

pub const LineCap = core.render_paint.LineCap;
pub const LineJoin = core.render_paint.LineJoin;
pub const FillRule = core.render_paint.FillRule;
pub const GradientSpread = core.render_paint.GradientSpread;

pub const StrokePaint = struct {
    color: core.render_paint.Color,
    width: f64,
    opacity: f64 = 1,
    cap: LineCap = .butt,
    join: LineJoin = .miter,
    miter_limit: f64 = 10,
    dash: []const f64 = &.{},
    dash_offset: f64 = 0,

    pub fn outline(self: StrokePaint) path.Outline {
        return .{
            .width = self.width,
            .cap = self.cap,
            .join = self.join,
            .miter_limit = self.miter_limit,
            .dashed = self.dash.len != 0,
        };
    }

    fn clone(self: StrokePaint, allocator: std.mem.Allocator) !StrokePaint {
        var result = self;
        result.dash = try allocator.dupe(f64, self.dash);
        return result;
    }

    fn deinit(self: *StrokePaint, allocator: std.mem.Allocator) void {
        allocator.free(self.dash);
        self.dash = &.{};
    }
};

pub const GradientStop = struct {
    offset: f64,
    color: core.render_paint.Color,
};

pub const LinearGradientPaint = struct {
    start: Point,
    end: Point,
    stops: []const GradientStop,
    spread: GradientSpread = .pad,
};

pub const RadialGradientPaint = struct {
    start_center: Point,
    start_radius: f64,
    end_center: Point,
    end_radius: f64,
    stops: []const GradientStop,
    spread: GradientSpread = .pad,
};

pub const BaseFillPaint = union(enum) {
    none: void,
    solid: core.render_paint.Color,
    linear: LinearGradientPaint,
    radial: RadialGradientPaint,
};

pub const TilePatternPaint = struct {
    commands: []const PathCommand,
    cell_width: f64,
    cell_height: f64,
    transform: Transform = .{},
    fill: ?core.render_paint.Color = null,
    stroke: ?StrokePaint = null,

    fn clone(self: TilePatternPaint, allocator: std.mem.Allocator) !TilePatternPaint {
        var result = self;
        result.commands = try allocator.dupe(PathCommand, self.commands);
        errdefer allocator.free(result.commands);
        if (self.stroke) |stroke| result.stroke = try stroke.clone(allocator);
        return result;
    }

    fn deinit(self: *TilePatternPaint, allocator: std.mem.Allocator) void {
        allocator.free(self.commands);
        if (self.stroke) |*stroke| stroke.deinit(allocator);
        self.commands = &.{};
    }
};

pub const FillPaint = struct {
    base: BaseFillPaint = .{ .none = {} },
    overlay: ?TilePatternPaint = null,
    rule: FillRule = .nonzero,
    opacity: f64 = 1,

    fn clone(self: FillPaint, allocator: std.mem.Allocator) !FillPaint {
        var result = self;
        switch (self.base) {
            .linear => |linear| {
                result.base.linear.stops = try allocator.dupe(GradientStop, linear.stops);
            },
            .radial => |radial| {
                result.base.radial.stops = try allocator.dupe(GradientStop, radial.stops);
            },
            .none, .solid => {},
        }
        errdefer switch (result.base) {
            .linear => |linear| allocator.free(linear.stops),
            .radial => |radial| allocator.free(radial.stops),
            .none, .solid => {},
        };
        if (self.overlay) |overlay| result.overlay = try overlay.clone(allocator);
        return result;
    }

    fn deinit(self: *FillPaint, allocator: std.mem.Allocator) void {
        switch (self.base) {
            .linear => |linear| allocator.free(linear.stops),
            .radial => |radial| allocator.free(radial.stops),
            .none, .solid => {},
        }
        if (self.overlay) |*overlay| overlay.deinit(allocator);
    }
};

pub const VectorPath = struct {
    header: ItemHeader,
    commands: []const PathCommand,
    fill: FillPaint,
    stroke: ?StrokePaint,

    fn deinit(self: *VectorPath, allocator: std.mem.Allocator) void {
        allocator.free(self.commands);
        self.fill.deinit(allocator);
        if (self.stroke) |*stroke| stroke.deinit(allocator);
    }
};

pub const Text = struct {
    header: ItemHeader,
    x: f64,
    y: f64,
    width: f64,
    layout: TextLayout,
    font_size: f64,
    color: core.render_paint.Color,

    fn deinit(self: *Text, allocator: std.mem.Allocator) void {
        self.layout.deinit(allocator);
    }
};

pub const Raster = struct {
    header: ItemHeader,
    rect: Rect,
    resource: ResourceId,
};

pub const Svg = struct {
    header: ItemHeader,
    rect: Rect,
    resource: ResourceId,
    tint: ?core.render_paint.Color,
};

pub const PdfPage = struct {
    header: ItemHeader,
    rect: Rect,
    resource: ResourceId,
    page_index: usize,
    box: core.render_paint.PdfPageBox,
    copy_annotations: bool,
};

pub const Latex = struct {
    header: ItemHeader,
    rect: Rect,
    resource: ResourceId,
    page_index: usize,
    box: core.render_paint.PdfPageBox,
};

pub const Item = union(enum) {
    vector_path: VectorPath,
    text: Text,
    raster: Raster,
    svg: Svg,
    latex: Latex,
    pdf_page: PdfPage,

    pub fn deinit(self: *Item, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .text => |*item| item.deinit(allocator),
            .vector_path => |*item| item.deinit(allocator),
            .raster, .svg, .latex, .pdf_page => {},
        }
    }

    pub fn nodeId(self: Item) ?core.NodeId {
        return switch (self) {
            inline else => |item| item.header.node_id,
        };
    }

    pub fn header(self: Item) ItemHeader {
        return switch (self) {
            inline else => |item| item.header,
        };
    }

    pub fn setSemanticId(self: *Item, semantic_id: ?SemanticId) void {
        switch (self.*) {
            inline else => |*item| item.header.semantic_id = semantic_id,
        }
    }

    pub fn setSource(self: *Item, source: ?SourceRange) void {
        switch (self.*) {
            inline else => |*item| item.header.source = source,
        }
    }
};

pub const LinkKind = enum {
    uri,
    destination,
};

pub const Link = struct {
    kind: LinkKind,
    target: [:0]const u8,
    rect: Rect,
    text_item: ?ItemId = null,

    fn deinit(self: *Link, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
    }
};

pub const Destination = struct {
    name: [:0]const u8,
    point: Point,

    fn deinit(self: *Destination, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const PageContent = struct {
    owner_allocator: std.mem.Allocator,
    content_allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    items: std.ArrayList(Item),
    links: std.ArrayList(Link),
    destinations: std.ArrayList(Destination),

    fn retain(self: *PageContent) void {
        _ = self.references.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *PageContent) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        for (self.items.items) |*item| item.deinit(self.content_allocator);
        self.items.deinit(self.content_allocator);
        for (self.links.items) |*link| link.deinit(self.content_allocator);
        self.links.deinit(self.content_allocator);
        for (self.destinations.items) |*destination| destination.deinit(self.content_allocator);
        self.destinations.deinit(self.content_allocator);
        self.owner_allocator.destroy(self);
    }

    pub fn materialize(
        self: *PageContent,
        allocator: std.mem.Allocator,
        page_id: core.NodeId,
        index: usize,
        width: f64,
        height: f64,
    ) !Page {
        const copied_items = try self.items.clone(allocator);
        self.retain();
        return .{
            .page_id = page_id,
            .index = index,
            .width = width,
            .height = height,
            .items = copied_items,
            .content = .{ .shared = self },
        };
    }
};

pub const Page = struct {
    page_id: core.NodeId,
    index: usize,
    name: []u8 = &.{},
    notes: []u8 = &.{},
    width: f64,
    height: f64,
    items: std.ArrayList(Item) = .empty,
    reading_order: []SemanticId = &.{},
    // The item array and metadata are page-local. Item payloads and annotations
    // are either owned here or retained together through PageContent.
    content: union(enum) {
        owned: Annotations,
        shared: *PageContent,
    } = .{ .owned = .{} },

    pub const Annotations = struct {
        links: std.ArrayList(Link) = .empty,
        destinations: std.ArrayList(Destination) = .empty,
    };

    pub fn links(self: *const Page) []const Link {
        return switch (self.content) {
            .owned => |owned| owned.links.items,
            .shared => |shared| shared.links.items,
        };
    }

    pub fn destinations(self: *const Page) []const Destination {
        return switch (self.content) {
            .owned => |owned| owned.destinations.items,
            .shared => |shared| shared.destinations.items,
        };
    }

    fn requireOwnedContent(self: *const Page) !void {
        if (self.content == .shared) return error.SharedPageContent;
    }

    pub fn deinit(self: *Page, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.notes);
        switch (self.content) {
            .owned => |*owned| {
                for (self.items.items) |*item| item.deinit(allocator);
                for (owned.links.items) |*link| link.deinit(allocator);
                owned.links.deinit(allocator);
                for (owned.destinations.items) |*destination| destination.deinit(allocator);
                owned.destinations.deinit(allocator);
            },
            .shared => |shared| shared.release(),
        }
        self.items.deinit(allocator);
        allocator.free(self.reading_order);
        self.* = undefined;
    }

    pub fn takeContent(
        self: *Page,
        owner_allocator: std.mem.Allocator,
        content_allocator: std.mem.Allocator,
    ) !*PageContent {
        try self.requireOwnedContent();
        std.debug.assert(self.name.len == 0);
        std.debug.assert(self.notes.len == 0);
        std.debug.assert(self.reading_order.len == 0);
        const content = try owner_allocator.create(PageContent);
        content.* = .{
            .owner_allocator = owner_allocator,
            .content_allocator = content_allocator,
            .items = self.items,
            .links = self.content.owned.links,
            .destinations = self.content.owned.destinations,
        };
        self.items = .empty;
        self.content = .{ .owned = .{} };
        return content;
    }

    pub fn ownedContentByteSize(self: *const Page) usize {
        std.debug.assert(self.content == .owned);
        var total = @sizeOf(PageContent) +|
            self.items.capacity *| @sizeOf(Item) +|
            self.content.owned.links.capacity *| @sizeOf(Link) +|
            self.content.owned.destinations.capacity *| @sizeOf(Destination);
        for (self.items.items) |item| switch (item) {
            .text => |value| total +|= value.layout.ownedByteSize(),
            .vector_path => |value| {
                total +|= value.commands.len *| @sizeOf(PathCommand);
                total +|= fillPaintOwnedByteSize(value.fill);
                if (value.stroke) |stroke| total +|= stroke.dash.len *| @sizeOf(f64);
            },
            .raster, .svg, .latex, .pdf_page => {},
        };
        for (self.links()) |link| total +|= link.target.len +| 1;
        for (self.destinations()) |destination| total +|= destination.name.len +| 1;
        return total;
    }

    pub fn hasPdfPages(self: *const Page) bool {
        for (self.items.items) |item| {
            if (item == .pdf_page) return true;
            if (item == .latex) return true;
        }
        return false;
    }

    pub fn appendVectorPath(
        self: *Page,
        allocator: std.mem.Allocator,
        node_id: ?core.NodeId,
        commands: []const PathCommand,
        fill: FillPaint,
        stroke: ?StrokePaint,
    ) !void {
        try self.requireOwnedContent();
        const owned_commands = try allocator.dupe(PathCommand, commands);
        errdefer allocator.free(owned_commands);
        var owned_fill = try fill.clone(allocator);
        errdefer owned_fill.deinit(allocator);
        var owned_stroke: ?StrokePaint = if (stroke) |value| try value.clone(allocator) else null;
        errdefer if (owned_stroke) |*value| value.deinit(allocator);

        const empty = Rect{ .x = 0, .y = 0, .width = 0, .height = 0 };
        const bounds = path.bounds(commands) orelse empty;
        const ink_bounds = path.inkBounds(commands, if (stroke) |value| value.outline() else null) orelse empty;
        try self.items.append(allocator, .{ .vector_path = .{
            .header = self.itemHeader(node_id, bounds, ink_bounds),
            .commands = owned_commands,
            .fill = owned_fill,
            .stroke = owned_stroke,
        } });
    }

    pub fn appendTextLayout(
        self: *Page,
        allocator: std.mem.Allocator,
        node_id: ?core.NodeId,
        x: f64,
        baseline_y: f64,
        width: f64,
        layout: TextLayout,
        font_size: f64,
        color: core.render_paint.Color,
    ) !void {
        var owned_layout = layout;
        errdefer owned_layout.deinit(allocator);
        try self.requireOwnedContent();
        const y = baseline_y - owned_layout.firstBaseline();
        const logical = owned_layout.logical_bounds;
        const ink = owned_layout.ink_bounds;
        const bounds = Rect{ .x = x + logical.x, .y = y + logical.y, .width = logical.width, .height = logical.height };
        const ink_bounds = Rect{ .x = x + ink.x, .y = y + ink.y, .width = ink.width, .height = ink.height };
        try self.items.append(allocator, .{ .text = .{
            .header = self.itemHeader(node_id, bounds, ink_bounds),
            .x = x,
            .y = y,
            .width = width,
            .layout = owned_layout,
            .font_size = font_size,
            .color = color,
        } });
    }

    pub fn appendRaster(self: *Page, allocator: std.mem.Allocator, node_id: ?core.NodeId, rect: Rect, resource: ResourceId) !void {
        try self.requireOwnedContent();
        try self.items.append(allocator, .{ .raster = .{
            .header = self.itemHeader(node_id, rect, rect),
            .rect = rect,
            .resource = resource,
        } });
    }

    pub fn appendSvg(
        self: *Page,
        allocator: std.mem.Allocator,
        node_id: ?core.NodeId,
        rect: Rect,
        resource: ResourceId,
        tint: ?core.render_paint.Color,
    ) !void {
        try self.requireOwnedContent();
        try self.items.append(allocator, .{ .svg = .{
            .header = self.itemHeader(node_id, rect, rect),
            .rect = rect,
            .resource = resource,
            .tint = tint,
        } });
    }

    pub fn appendPdfPage(
        self: *Page,
        allocator: std.mem.Allocator,
        node_id: ?core.NodeId,
        rect: Rect,
        resource: ResourceId,
        page_index: usize,
        box: core.render_paint.PdfPageBox,
        copy_annotations: bool,
    ) !void {
        try self.requireOwnedContent();
        try self.items.append(allocator, .{ .pdf_page = .{
            .header = self.itemHeader(node_id, rect, rect),
            .rect = rect,
            .resource = resource,
            .page_index = page_index,
            .box = box,
            .copy_annotations = copy_annotations,
        } });
    }

    pub fn appendLatexPdf(
        self: *Page,
        allocator: std.mem.Allocator,
        node_id: ?core.NodeId,
        rect: Rect,
        resource: ResourceId,
        page_index: usize,
        box: core.render_paint.PdfPageBox,
    ) !void {
        try self.requireOwnedContent();
        try self.items.append(allocator, .{ .latex = .{
            .header = self.itemHeader(node_id, rect, rect),
            .rect = rect,
            .resource = resource,
            .page_index = page_index,
            .box = box,
        } });
    }

    pub fn appendLink(self: *Page, allocator: std.mem.Allocator, kind: LinkKind, target: []const u8, rect: Rect) !void {
        try self.requireOwnedContent();
        const owned_target = try allocator.dupeSentinel(u8, target, 0);
        errdefer allocator.free(owned_target);
        try self.content.owned.links.append(allocator, .{
            .kind = kind,
            .target = owned_target,
            .rect = rect,
        });
    }

    pub fn appendDestination(self: *Page, allocator: std.mem.Allocator, name: []const u8, point: Point) !void {
        try self.requireOwnedContent();
        const owned_name = try allocator.dupeSentinel(u8, name, 0);
        errdefer allocator.free(owned_name);
        try self.content.owned.destinations.append(allocator, .{
            .name = owned_name,
            .point = point,
        });
    }

    fn itemHeader(self: *const Page, node_id: ?core.NodeId, bounds: Rect, ink_bounds: Rect) ItemHeader {
        const paint_index: u32 = @intCast(self.items.items.len);
        return .{
            .item_id = (@as(u64, @intCast(self.index + 1)) << 32) | paint_index,
            .node_id = node_id,
            .bounds = bounds,
            .ink_bounds = ink_bounds,
            .paint_index = paint_index,
        };
    }
};

fn fillPaintOwnedByteSize(fill: FillPaint) usize {
    var total: usize = switch (fill.base) {
        .linear => |value| value.stops.len *| @sizeOf(GradientStop),
        .radial => |value| value.stops.len *| @sizeOf(GradientStop),
        .none, .solid => 0,
    };
    if (fill.overlay) |overlay| {
        total +|= overlay.commands.len *| @sizeOf(PathCommand);
        if (overlay.stroke) |stroke| total +|= stroke.dash.len *| @sizeOf(f64);
    }
    return total;
}

pub const Ir = struct {
    /// The version this build writes and validates. It changes whenever an
    /// item's meaning or layout changes.
    pub const current_schema_version: u32 = 10;

    schema_version: u32 = current_schema_version,
    resources: ResourceGraph = .{},
    fonts: FontCatalog = .{},
    semantics: SemanticTree = .{},
    pages: []Page,

    pub fn deinit(self: *Ir, allocator: std.mem.Allocator) void {
        for (self.pages) |*page| page.deinit(allocator);
        allocator.free(self.pages);
        self.resources.deinit(allocator);
        self.fonts.deinit(allocator);
        self.semantics.deinit(allocator);
        self.* = .{ .pages = &.{} };
    }

    pub fn validate(self: *const Ir) ValidationError!void {
        try validation.document(self);
    }

    pub fn fingerprint(self: *const Ir) Fingerprint {
        return ir_fingerprint.document(self);
    }

    pub fn displayFingerprint(self: *const Ir) Fingerprint {
        return ir_fingerprint.displayDocument(self);
    }
};

pub fn pageFingerprint(page: *const Page) Fingerprint {
    return ir_fingerprint.page(page);
}

pub fn pageContentFingerprint(page: *const Page) Fingerprint {
    return ir_fingerprint.pageContent(page);
}

/// The page fingerprint computed by `Hasher` in place of the buffered
/// SHA-256 hasher of `pageFingerprint` (`include_annotations`) and
/// `pageContentFingerprint`.
pub fn pageFingerprintWith(comptime Hasher: type, page: *const Page, comptime include_annotations: bool) Fingerprint {
    return ir_fingerprint.pageWithHasher(Hasher, page, include_annotations);
}
