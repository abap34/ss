const std = @import("std");
const arguments_api = @import("../language/arguments.zig");
const ast = @import("ast");
const core = @import("core");
const render = @import("render");
const render_html = @import("../render/html.zig");
const utils = @import("utils");

const json = utils.json;

pub const schema_version = 1;
const display_schema_version = 2;
const translation_patch_schema_version = 3;
const assets = @import("assets.zig");
const binding_names = @import("names.zig");
const editor_edit = @import("edit.zig");
const shape_defaults = @import("shape_defaults.zig");
const resource_clients = @import("resource_clients.zig");

pub const Cache = struct {
    allocator: std.mem.Allocator,
    html: render_html.Cache,
    assets: assets.Cache,
    displays: std.AutoHashMap(render.Fingerprint, []u8),
    snapshot_displays: std.StringHashMap(render.Fingerprint),
    clients: resource_clients.Clients,
    display_bytes: usize = 0,

    const max_displays = 4;
    const max_display_bytes = 64 * 1024 * 1024;
    const max_snapshot_displays = 16;

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Cache {
        return .{
            .allocator = allocator,
            .html = render_html.Cache.init(allocator),
            .assets = assets.Cache.init(allocator, io),
            .displays = std.AutoHashMap(render.Fingerprint, []u8).init(allocator),
            .snapshot_displays = std.StringHashMap(render.Fingerprint).init(allocator),
            .clients = resource_clients.Clients.init(allocator),
        };
    }

    pub fn deinit(self: *Cache) void {
        self.clients.deinit();
        self.clearSnapshotDisplays();
        self.snapshot_displays.deinit();
        self.clearDisplays();
        self.displays.deinit();
        self.assets.deinit();
        self.html.deinit();
        self.* = undefined;
    }

    // Takes ownership only when the display is admitted to the cache.
    fn storeDisplay(self: *Cache, key: render.Fingerprint, generated: []u8) !bool {
        if (generated.len > max_display_bytes) return false;
        if (self.displays.count() >= max_displays or self.display_bytes > max_display_bytes - generated.len) {
            self.clearDisplays();
        }
        try self.displays.putNoClobber(key, generated);
        self.display_bytes += generated.len;
        return true;
    }

    fn clearDisplays(self: *Cache) void {
        var values = self.displays.valueIterator();
        while (values.next()) |display| self.allocator.free(display.*);
        self.displays.clearRetainingCapacity();
        self.display_bytes = 0;
    }

    fn clearSnapshotDisplays(self: *Cache) void {
        var keys = self.snapshot_displays.keyIterator();
        while (keys.next()) |snapshot_id| self.allocator.free(snapshot_id.*);
        self.snapshot_displays.clearRetainingCapacity();
    }

    fn rememberDisplay(self: *Cache, snapshot_id: []const u8, fingerprint: render.Fingerprint) !void {
        if (self.snapshot_displays.getPtr(snapshot_id)) |stored| {
            stored.* = fingerprint;
            return;
        }
        if (self.snapshot_displays.count() >= max_snapshot_displays) self.clearSnapshotDisplays();
        const owned_snapshot_id = try self.allocator.dupe(u8, snapshot_id);
        errdefer self.allocator.free(owned_snapshot_id);
        try self.snapshot_displays.putNoClobber(owned_snapshot_id, fingerprint);
    }

    pub fn displayForSnapshot(self: *const Cache, snapshot_id: []const u8) ?render.Fingerprint {
        return self.snapshot_displays.get(snapshot_id);
    }
};

pub const EditingTarget = struct {
    node_id: core.NodeId,
    page_id: core.NodeId,
    page_index: usize,
    page_name: []u8,
    binding: []u8,
    binding_required: bool,
    minimum_width: f64,
    statement: utils.source.ByteSpan,
    binding_introduction: ?editor_edit.BindingIntroduction = null,
    path: []u8,
    page: utils.source.ByteSpan,
};

pub const PageEditingTarget = struct {
    page_id: core.NodeId,
    module_id: core.SourceModuleId,
    path: []u8,
    page: utils.source.ByteSpan,
    first_constraint_start: ?usize,
    rectangle_binding: []u8,
    circle_binding: []u8,
    arrow_binding: []u8,
    line_binding: []u8,
    icon_binding: []u8,
    image_binding: []u8,
    speech_bubble_binding: []u8,
    /// The shape style of the page's theme, which a new shape leaves out
    /// of its own style where it agrees.
    shape_theme: ShapeTheme,
};

pub const ShapeKind = enum {
    rectangle,
    circle,
    arrow,
    speech_bubble,
    line,
};

pub const ShapePoint = struct {
    x: f64,
    y: f64,
};

pub const ShapeLineRoute = enum {
    straight,
    elbow,
};

/// What an enabled fill draws. The editor writes solid fills; a gradient
/// or a pattern comes from the page theme, shows as its first color, and
/// an edit that changes the fill writes a solid one in its place.
pub const ShapeFillPaint = enum {
    solid,
    linear,
    radial,
    pattern,
};

pub const ShapeFill = struct {
    enabled: bool,
    color: []u8,
    opacity: f64,
    paint: ShapeFillPaint = .solid,
};

pub const ShapeStrokeStyle = editor_edit.shape.StrokeStyle;

pub const ShapeStroke = struct {
    enabled: bool,
    color: []u8,
    width: f64,
    style: ShapeStrokeStyle,
};

/// The fill and stroke a page's theme gives a shape whose style leaves
/// them out, as the editor shows and writes them. A disabled paint offers
/// a color for when the user enables it. A null paint is one the editor
/// cannot show, such as a stroke with dashes of its own lengths.
pub const ShapeTheme = struct {
    fill: ?ShapeFill = null,
    stroke: ?ShapeStroke = null,

    pub fn deinit(self: ShapeTheme, allocator: std.mem.Allocator) void {
        if (self.fill) |fill| allocator.free(fill.color);
        if (self.stroke) |stroke| allocator.free(stroke.color);
    }
};

/// Where an edit writes a value of a shape: the argument or patch entry
/// the source gives, or where a new one goes when the source leaves the
/// value to its default.
pub const ShapeSlot = editor_edit.shape.Slot;

pub const ShapeLineSource = struct {
    width_expression: ShapeSlot,
    height_expression: ShapeSlot,
    start_x_expression: ShapeSlot,
    start_y_expression: ShapeSlot,
    end_x_expression: ShapeSlot,
    end_y_expression: ShapeSlot,
};

pub const ShapeClosedSource = struct {
    width_expression: ShapeSlot,
    height_expression: ShapeSlot,
};

/// The marker arguments of a line call.
pub const ShapeMarkerSource = struct {
    start_expression: ?utils.source.ByteSpan,
    end_expression: ?utils.source.ByteSpan,
    /// An empty span after the last argument, where new named marker
    /// arguments go.
    insertion: utils.source.ByteSpan,
    /// Whether the call has no arguments.
    empty_arguments: bool,
};

pub const ShapeEditingTarget = struct {
    node_id: core.NodeId,
    page_id: core.NodeId,
    binding: []u8,
    kind: ShapeKind,
    path: []u8,
    fill_expression: ?ShapeSlot,
    stroke_expression: ShapeSlot,
    /// The arguments of the constructor call.
    arguments: utils.source.ByteSpan,
    fill: ?ShapeFill,
    start: ?ShapePoint,
    end: ?ShapePoint,
    line_route: ?ShapeLineRoute,
    arrow_start: bool,
    arrow_end: bool,
    closed_source: ?ShapeClosedSource,
    line_source: ?ShapeLineSource,
    marker_source: ?ShapeMarkerSource,
    stroke: ShapeStroke,
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    snapshot_id: []u8,
    display_base_snapshot_id: ?[]u8 = null,
    display_fingerprint: ?render.Fingerprint = null,
    display_json_start: usize = 0,
    display_json_end: usize = 0,
    editing: []EditingTarget,
    page_editing: []PageEditingTarget,
    shape_editing: []ShapeEditingTarget,

    pub fn deinit(self: *Model) void {
        self.allocator.free(self.snapshot_id);
        if (self.display_base_snapshot_id) |value| self.allocator.free(value);
        deinitEditingTargets(self.allocator, self.editing);
        self.allocator.free(self.editing);
        deinitPageEditingTargets(self.allocator, self.page_editing);
        self.allocator.free(self.page_editing);
        deinitShapeEditingTargets(self.allocator, self.shape_editing);
        self.allocator.free(self.shape_editing);
        self.* = .{ .allocator = self.allocator, .snapshot_id = &.{}, .editing = &.{}, .page_editing = &.{}, .shape_editing = &.{} };
    }

    pub fn editingTarget(self: *const Model, node_id: core.NodeId) ?*const EditingTarget {
        for (self.editing) |*target| if (target.node_id == node_id) return target;
        return null;
    }

    pub fn bindingForNode(self: *const Model, node_id: core.NodeId) ?[]const u8 {
        const target = self.editingTarget(node_id) orelse return null;
        if (target.binding_required) return null;
        return target.binding;
    }

    pub fn pageEditingTarget(self: *const Model, page_id: core.NodeId) ?*const PageEditingTarget {
        for (self.page_editing) |*target| if (target.page_id == page_id) return target;
        return null;
    }

    pub fn shapeEditingTarget(self: *const Model, node_id: core.NodeId) ?*const ShapeEditingTarget {
        for (self.shape_editing) |*target| if (target.node_id == node_id) return target;
        return null;
    }
};

pub const Output = struct {
    json: []u8,
    model: Model,
    resources: ?*utils.render_cache.PublishedLease = null,

    pub fn releaseResources(self: *Output) void {
        if (self.resources) |lease| lease.deinit();
        self.resources = null;
    }

    pub fn deinit(self: *Output) void {
        self.releaseResources();
        self.model.allocator.free(self.json);
        self.model.deinit();
        self.json = &.{};
    }
};

pub const Translation = struct {
    node_id: core.NodeId,
    x: f32,
    y: f32,
};

pub fn emptyJson(allocator: std.mem.Allocator) ![]u8 {
    const layout_json = try core.layout.conflicts.emptyJson(allocator);
    defer allocator.free(layout_json);
    const display_json = try displayJson(allocator, "", "", false, &.{});
    defer allocator.free(display_json);
    const serialized = try snapshotJson(allocator, .{ .layout = layout_json, .display = display_json });
    return serialized.bytes;
}

pub fn build(
    allocator: std.mem.Allocator,
    io: std.Io,
    state: *core.DocumentState,
    render_ir: *const render.Ir,
    generation: u64,
    layout_json: []const u8,
    cache: *Cache,
    render_cache_dir: []const u8,
) !Output {
    const display_key = render_ir.displayFingerprint();
    var fragment = try render_html.prepareFragment(allocator, render_ir, display_key, &cache.html);
    defer fragment.deinit(allocator);
    var published_assets = try assets.publish(allocator, io, &fragment, render_cache_dir, &cache.assets);
    defer published_assets.deinit(allocator);
    var uncached_display: ?[]u8 = null;
    defer if (uncached_display) |value| allocator.free(value);
    const display_json = cache.displays.get(display_key) orelse blk: {
        const generated = try displayJson(allocator, fragment.html, fragment.css, fragment.assets.has_pdf, published_assets.assets);
        errdefer allocator.free(generated);
        if (!try cache.storeDisplay(display_key, generated)) uncached_display = generated;
        break :blk generated;
    };
    var output = try buildFromDisplayJson(allocator, state, generation, display_json, null, display_key, layout_json);
    errdefer output.deinit();
    output.resources = try published_assets.retainResources(cache.allocator, io, render_cache_dir);
    try cache.rememberDisplay(output.model.snapshot_id, display_key);
    return output;
}

pub fn buildTranslationPatch(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    generation: u64,
    previous: *const Output,
    translations: []const Translation,
    layout_json: []const u8,
) !Output {
    const base_snapshot_id = previous.model.snapshot_id;
    const display_json = try translationPatchJson(allocator, base_snapshot_id, translations);
    defer allocator.free(display_json);
    var output = try buildFromDisplayJson(allocator, state, generation, display_json, base_snapshot_id, null, layout_json);
    output.resources = if (previous.resources) |lease| lease.retain() else null;
    return output;
}

pub fn rebaseUnchangedDisplayJson(
    allocator: std.mem.Allocator,
    output: *const Output,
    base_snapshot_id: []const u8,
) ![]u8 {
    const patch = try translationPatchJson(allocator, base_snapshot_id, &.{});
    defer allocator.free(patch);
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, output.json.len -
        (output.model.display_json_end - output.model.display_json_start) + patch.len);
    try result.appendSlice(allocator, output.json[0..output.model.display_json_start]);
    try result.appendSlice(allocator, patch);
    try result.appendSlice(allocator, output.json[output.model.display_json_end..]);
    return try result.toOwnedSlice(allocator);
}

fn buildFromDisplayJson(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    generation: u64,
    display_json: []const u8,
    display_base_snapshot_id: ?[]const u8,
    display_fingerprint: ?render.Fingerprint,
    layout_json: []const u8,
) !Output {
    const outline_json = try outlineJson(allocator, state);
    defer allocator.free(outline_json);
    const editing = try collectEditingTargets(allocator, state);
    errdefer {
        deinitEditingTargets(allocator, editing);
        allocator.free(editing);
    }
    const page_editing = try collectPageEditingTargets(allocator, state);
    errdefer {
        deinitPageEditingTargets(allocator, page_editing);
        allocator.free(page_editing);
    }
    const shape_editing = try collectShapeEditingTargets(allocator, state, editing);
    errdefer {
        deinitShapeEditingTargets(allocator, shape_editing);
        allocator.free(shape_editing);
    }
    for (editing) |*target| {
        const module = moduleForPath(state, target.path) orelse continue;
        try physicalEditingTarget(allocator, module, target, target.page.start);
    }
    for (page_editing) |*target| {
        const module = state.moduleById(target.module_id) orelse continue;
        const offset = target.page.start - module.location(target.page).span.start;
        try physicalEditingTarget(allocator, module, target, target.page.start);
        if (target.first_constraint_start) |*start| start.* -= offset;
    }
    for (shape_editing) |*target| {
        const module = moduleForPath(state, target.path) orelse continue;
        try physicalEditingTarget(allocator, module, target, target.arguments.start);
    }
    const editing_json = try editingJson(allocator, editing);
    defer allocator.free(editing_json);
    const page_editing_json = try pageEditingJson(allocator, page_editing);
    defer allocator.free(page_editing_json);
    const shape_editing_json = try shapeEditingJson(allocator, shape_editing);
    defer allocator.free(shape_editing_json);
    const source_paths_json = try sourcePathsJson(allocator, state);
    defer allocator.free(source_paths_json);

    var hasher = std.hash.Wyhash.init(generation);
    hasher.update(state.projectPath());
    hasher.update(state.projectSource());
    hasher.update(layout_json);
    hasher.update(display_json);
    hasher.update(outline_json);
    hasher.update(editing_json);
    hasher.update(page_editing_json);
    hasher.update(shape_editing_json);
    hasher.update(source_paths_json);
    const snapshot_id = try std.fmt.allocPrint(allocator, "{d}-{x}", .{
        generation,
        hasher.final(),
    });
    errdefer allocator.free(snapshot_id);
    const owned_display_base_snapshot_id = if (display_base_snapshot_id) |value| try allocator.dupe(u8, value) else null;
    errdefer if (owned_display_base_snapshot_id) |value| allocator.free(value);

    const serialized = try snapshotJson(allocator, .{
        .snapshot_id = snapshot_id,
        .generation = generation,
        .entry_path = state.projectPath(),
        .source_paths = source_paths_json,
        .layout = layout_json,
        .display = display_json,
        .outline = outline_json,
        .editing = editing_json,
        .page_editing = page_editing_json,
        .shape_editing = shape_editing_json,
    });
    return .{
        .json = serialized.bytes,
        .model = .{
            .allocator = allocator,
            .snapshot_id = snapshot_id,
            .display_base_snapshot_id = owned_display_base_snapshot_id,
            .display_fingerprint = display_fingerprint,
            .display_json_start = serialized.display_start,
            .display_json_end = serialized.display_end,
            .editing = editing,
            .page_editing = page_editing,
            .shape_editing = shape_editing,
        },
    };
}

const SnapshotJsonParts = struct {
    snapshot_id: []const u8 = "",
    generation: u64 = 0,
    entry_path: []const u8 = "",
    source_paths: []const u8 = "[]",
    layout: []const u8,
    display: []const u8,
    outline: []const u8 = "[]",
    editing: []const u8 = "[]",
    page_editing: []const u8 = "[]",
    shape_editing: []const u8 = "[]",
};

const SerializedSnapshot = struct {
    bytes: []u8,
    display_start: usize,
    display_end: usize,
};

fn snapshotJson(allocator: std.mem.Allocator, parts: SnapshotJsonParts) !SerializedSnapshot {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":");
    try json.appendInt(allocator, &out, schema_version);
    try out.appendSlice(allocator, ",\"kind\":\"ss-editor-snapshot\",\"snapshot_id\":");
    try json.appendString(allocator, &out, parts.snapshot_id);
    try out.appendSlice(allocator, ",\"generation\":");
    try json.appendInt(allocator, &out, parts.generation);
    try out.appendSlice(allocator, ",\"entry_path\":");
    try json.appendString(allocator, &out, parts.entry_path);
    try out.appendSlice(allocator, ",\"source_paths\":");
    try out.appendSlice(allocator, parts.source_paths);
    try out.appendSlice(allocator, ",\"coordinate_space\":{\"unit\":\"pt\",\"origin\":\"page-top-left\",\"x_axis\":\"right\",\"y_axis\":\"down\"},\"layout\":");
    try out.appendSlice(allocator, std.mem.trim(u8, parts.layout, "\r\n"));
    try out.appendSlice(allocator, ",\"display\":");
    const display_json_start = out.items.len;
    try out.appendSlice(allocator, parts.display);
    const display_json_end = out.items.len;
    try out.appendSlice(allocator, ",\"outline\":");
    try out.appendSlice(allocator, parts.outline);
    try out.appendSlice(allocator, ",\"editing\":");
    try out.appendSlice(allocator, parts.editing);
    try out.appendSlice(allocator, ",\"page_editing\":");
    try out.appendSlice(allocator, parts.page_editing);
    try out.appendSlice(allocator, ",\"shape_editing\":");
    try out.appendSlice(allocator, parts.shape_editing);
    try out.appendSlice(allocator, "}\n");
    return .{
        .bytes = try out.toOwnedSlice(allocator),
        .display_start = display_json_start,
        .display_end = display_json_end,
    };
}

fn sourcePathsJson(allocator: std.mem.Allocator, state: *const core.DocumentState) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var paths = try json.Array.beginBuffer(allocator, &buffer);
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    try paths.stringItem(state.projectPath());
    try seen.put(state.projectPath(), {});
    for (state.modules.entries.items) |module| {
        for (module.syntax.source_files.items) |file| {
            if (seen.contains(file.path)) continue;
            try paths.stringItem(file.path);
            try seen.put(file.path, {});
        }
        const path = module.path orelse continue;
        if (seen.contains(path)) continue;
        try paths.stringItem(path);
        try seen.put(path, {});
    }
    try paths.end();
    return try buffer.toOwnedSlice(allocator);
}

fn physicalEditingTarget(allocator: std.mem.Allocator, module: *const core.SourceModule, target: anytype, start: usize) !void {
    const location = module.location(.{ .start = start, .end = start });
    const offset = start - location.span.start;
    if (offset == 0) return;
    const path = try allocator.dupe(u8, location.path);
    allocator.free(target.path);
    target.path = path;
    physicalSpans(target, offset);
}

fn physicalSpans(value: anytype, offset: usize) void {
    const T = @TypeOf(value.*);
    if (T == utils.source.ByteSpan) {
        value.start -= offset;
        value.end -= offset;
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => inline for (comptime std.meta.fieldNames(T)) |name| physicalSpans(&@field(value.*, name), offset),
        .optional => if (value.*) |*item| physicalSpans(item, offset),
        .@"union" => |info| {
            if (info.tag_type == null) return;
            switch (value.*) {
                inline else => |*item| physicalSpans(item, offset),
            }
        },
        else => {},
    }
}

fn displayJson(allocator: std.mem.Allocator, html: []const u8, css: []const u8, has_pdf: bool, published_assets: []const assets.Asset) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var root = try json.Object.beginBuffer(allocator, &buffer);
    try root.intField("schema", display_schema_version);
    try root.stringField("kind", "display");
    try root.stringField("html", html);
    try root.stringField("css", css);
    try root.boolField("has_pdf", has_pdf);
    var asset_values = try root.arrayField("assets");
    for (published_assets) |asset| {
        var value = try asset_values.objectItem();
        try value.stringField("kind", @tagName(asset.kind));
        const hex = std.fmt.bytesToHex(asset.resource_id, .lower);
        try value.stringField("resource_id", &hex);
        const digest = std.fmt.bytesToHex(asset.digest, .lower);
        const digest_text = try std.fmt.allocPrint(allocator, "sha256:{s}", .{digest});
        defer allocator.free(digest_text);
        try value.stringField("digest", digest_text);
        try value.stringField("media_type", asset.media_type);
        try value.stringField("relative_path", asset.relative_path);
        try value.stringField("path", asset.path);
        try value.end();
    }
    try asset_values.end();
    try root.end();
    return try buffer.toOwnedSlice(allocator);
}

fn translationPatchJson(allocator: std.mem.Allocator, base_snapshot_id: []const u8, translations: []const Translation) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var root = try json.Object.beginBuffer(allocator, &buffer);
    try root.intField("schema", translation_patch_schema_version);
    try root.stringField("kind", "translation_patch");
    try root.stringField("base_snapshot_id", base_snapshot_id);
    var values = try root.arrayField("translations");
    for (translations) |translation| {
        var value = try values.objectItem();
        try value.intField("node_id", translation.node_id);
        try value.floatField("x", translation.x);
        try value.floatField("y", translation.y);
        try value.end();
    }
    try values.end();
    try root.end();
    return try buffer.toOwnedSlice(allocator);
}

fn outlineJson(allocator: std.mem.Allocator, state: *core.DocumentState) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var items = try json.Array.beginBuffer(allocator, &buffer);
    var seen = std.AutoHashMap(core.NodeId, void).init(allocator);
    defer seen.deinit();
    var bindings = std.AutoHashMap(core.NodeId, []const u8).init(allocator);
    defer bindings.deinit();
    for (state.source_map.objects.items) |source| {
        if (source.binding_base != null or source.path.len == 0) continue;
        const entry = try bindings.getOrPut(source.node_id);
        if (!entry.found_existing) entry.value_ptr.* = source.path;
    }
    for (state.graph.page_order.items) |page_id| {
        const page = state.getNode(page_id) orelse continue;
        var page_item = try items.objectItem();
        try page_item.intField("id", page.id);
        try page_item.nullField("parent_id");
        try page_item.intField("page_id", page.id);
        try page_item.stringField("kind", "page");
        try page_item.stringField("label", page.name);
        try page_item.end();
        try seen.put(page.id, {});
        if (state.childrenOf(page_id)) |children| {
            for (children) |child_id| try appendOutlineNode(&items, state, &seen, &bindings, page_id, page_id, child_id);
        }
    }
    try items.end();
    return try buffer.toOwnedSlice(allocator);
}

fn appendOutlineNode(
    items: *json.Array,
    state: *core.DocumentState,
    seen: *std.AutoHashMap(core.NodeId, void),
    bindings: *const std.AutoHashMap(core.NodeId, []const u8),
    page_id: core.NodeId,
    parent_id: core.NodeId,
    node_id: core.NodeId,
) !void {
    if (seen.contains(node_id)) return;
    const node = state.getNode(node_id) orelse return;
    if (node.kind != .object) return;
    try seen.put(node_id, {});
    var item = try items.objectItem();
    try item.intField("id", node.id);
    try item.intField("parent_id", parent_id);
    try item.intField("page_id", page_id);
    try item.stringField("kind", if (core.layout.graph.isGroupNode(node)) "group" else "object");
    const label = if (bindings.get(node_id)) |binding|
        try items.allocator.dupe(u8, binding)
    else
        try outlineLabel(items.allocator, node);
    defer items.allocator.free(label);
    try item.stringField("label", label);
    try item.end();
    if (state.childrenOf(node_id)) |children| {
        for (children) |child_id| try appendOutlineNode(items, state, seen, bindings, page_id, node_id, child_id);
    }
}

fn outlineLabel(allocator: std.mem.Allocator, node: *const core.Node) ![]u8 {
    const placement = node.placement orelse return allocator.dupe(u8, node.name);
    const ty = placement.value.presentationType() orelse return allocator.dupe(u8, node.name);
    const type_name = ty.type_name orelse ty.label();
    if (placement.display != .native or placement.display.native != .text) return allocator.dupe(u8, type_name);
    const content = core.nodeContent(node) orelse return allocator.dupe(u8, type_name);
    const view = std.unicode.Utf8View.init(content) catch return allocator.dupe(u8, type_name);
    var iterator = view.iterator();
    var excerpt = std.ArrayList(u8).empty;
    defer excerpt.deinit(allocator);
    var count: usize = 0;
    var pending_space = false;
    const max_codepoints = 40;
    while (iterator.nextCodepointSlice()) |codepoint| {
        if (codepoint.len == 1 and std.ascii.isWhitespace(codepoint[0])) {
            pending_space = count > 0;
            continue;
        }
        if (count + @intFromBool(pending_space) >= max_codepoints) {
            try excerpt.appendSlice(allocator, "…");
            break;
        }
        if (pending_space) {
            try excerpt.append(allocator, ' ');
            count += 1;
            pending_space = false;
        }
        try excerpt.appendSlice(allocator, codepoint);
        count += 1;
    }
    if (excerpt.items.len == 0) return allocator.dupe(u8, type_name);
    return std.fmt.allocPrint(allocator, "{s} · {s}", .{ type_name, excerpt.items });
}

fn editingJson(allocator: std.mem.Allocator, editing: []const EditingTarget) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var items = try json.Array.beginBuffer(allocator, &buffer);
    for (editing) |target| {
        var item = try items.objectItem();
        try item.intField("node_id", target.node_id);
        try item.intField("page_id", target.page_id);
        try item.intField("page_index", target.page_index);
        try item.stringField("page_name", target.page_name);
        try item.stringField("binding", target.binding);
        try item.boolField("binding_required", target.binding_required);
        try item.floatField("minimum_width", target.minimum_width);
        try item.intField("statement_start", target.statement.start);
        try item.intField("statement_end", target.statement.end);
        try item.stringField("path", target.path);
        try item.intField("page_start", target.page.start);
        try item.intField("page_end", target.page.end);
        try item.end();
    }
    try items.end();
    return try buffer.toOwnedSlice(allocator);
}

fn pageEditingJson(allocator: std.mem.Allocator, targets: []const PageEditingTarget) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var items = try json.Array.beginBuffer(allocator, &buffer);
    for (targets) |target| {
        var item = try items.objectItem();
        try item.intField("page_id", target.page_id);
        // Pages that share a declaration (its stages) move together.
        try item.intField("declaration_start", target.page.start);
        try item.stringField("path", target.path);
        try item.boolField("insert_shapes", true);
        try item.boolField("insert_icons", true);
        try item.boolField("insert_images", true);
        try item.end();
    }
    try items.end();
    return try buffer.toOwnedSlice(allocator);
}

fn shapeEditingJson(allocator: std.mem.Allocator, targets: []const ShapeEditingTarget) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    var items = try json.Array.beginBuffer(allocator, &buffer);
    for (targets) |target| {
        var item = try items.objectItem();
        try item.intField("node_id", target.node_id);
        try item.intField("page_id", target.page_id);
        try item.stringField("binding", target.binding);
        try item.stringField("kind", @tagName(target.kind));
        if (target.kind != .line) try item.boolField("resize", target.closed_source != null);
        if (target.fill) |fill_value| {
            var fill = try item.objectField("fill");
            try fill.boolField("enabled", fill_value.enabled);
            try fill.stringField("color", fill_value.color);
            try fill.floatField("opacity", fill_value.opacity);
            try fill.stringField("paint", @tagName(fill_value.paint));
            try fill.end();
        }
        if (target.start) |start_value| {
            var start = try item.objectField("start");
            try start.floatField("x", start_value.x);
            try start.floatField("y", start_value.y);
            try start.end();
        }
        if (target.end) |end_value| {
            var end = try item.objectField("end");
            try end.floatField("x", end_value.x);
            try end.floatField("y", end_value.y);
            try end.end();
        }
        if (target.line_route) |route| {
            try item.stringField("route", @tagName(route));
            try item.boolField("arrow_start", target.arrow_start);
            try item.boolField("arrow_end", target.arrow_end);
        }
        var stroke = try item.objectField("stroke");
        try stroke.boolField("enabled", target.stroke.enabled);
        try stroke.stringField("color", target.stroke.color);
        try stroke.floatField("width", target.stroke.width);
        try stroke.stringField("style", @tagName(target.stroke.style));
        try stroke.end();
        try item.end();
    }
    try items.end();
    return try buffer.toOwnedSlice(allocator);
}

fn collectShapeEditingTargets(
    allocator: std.mem.Allocator,
    state: *const core.DocumentState,
    editing: []const EditingTarget,
) ![]ShapeEditingTarget {
    var targets = std.ArrayList(ShapeEditingTarget).empty;
    errdefer {
        deinitShapeEditingTargets(allocator, targets.items);
        targets.deinit(allocator);
    }
    for (editing) |editing_target| {
        if (editing_target.binding_required or std.mem.indexOfScalar(u8, editing_target.binding, '.') != null) continue;
        const module = moduleForPath(state, editing_target.path) orelse continue;
        const page = pageForSpan(module, editing_target.page) orelse continue;
        const binding_statement = statementForSpan(page, editing_target.statement) orelse continue;
        const constructor = shapeConstructor(state, module.source, binding_statement, editing_target.binding) orelse continue;
        const theme = try shapeTheme(allocator, state, editing_target.page_id);
        defer theme.deinit(allocator);
        var fill_expression: ?ShapeSlot = null;
        var fill: ?ShapeFill = null;
        var start: ?ShapePoint = null;
        var end: ?ShapePoint = null;
        var line_route: ?ShapeLineRoute = null;
        var arrow_start = false;
        var arrow_end = false;
        var closed_source: ?ShapeClosedSource = null;
        var line_source: ?ShapeLineSource = null;
        var marker_source: ?ShapeMarkerSource = null;
        if (constructor.kind == .line) {
            const start_x = constructor.numberValue("start_x") orelse continue;
            const start_y = constructor.numberValue("start_y") orelse continue;
            const end_x = constructor.numberValue("end_x") orelse continue;
            const end_y = constructor.numberValue("end_y") orelse continue;
            start = .{ .x = start_x.value, .y = start_y.value };
            end = .{ .x = end_x.value, .y = end_y.value };
            line_route = constructor.line_route;
            const start_marker = constructor.argument("start_marker");
            const end_marker = constructor.argument("end_marker");
            arrow_start = if (start_marker) |argument| shapeArrowMarker(state, argument.value) orelse continue else false;
            arrow_end = if (end_marker) |argument| shapeArrowMarker(state, argument.value) orelse continue else false;
            line_source = .{
                .width_expression = (constructor.value("width") orelse continue).slot,
                .height_expression = (constructor.value("height") orelse continue).slot,
                .start_x_expression = start_x.slot,
                .start_y_expression = start_y.slot,
                .end_x_expression = end_x.slot,
                .end_y_expression = end_y.slot,
            };
            marker_source = .{
                .start_expression = if (start_marker) |argument| argument.expression else null,
                .end_expression = if (end_marker) |argument| argument.expression else null,
                .insertion = constructor.end.at,
                .empty_arguments = constructor.end.empty,
            };
        } else {
            if (constructor.value("width")) |width| {
                if (constructor.value("height")) |height| {
                    closed_source = .{ .width_expression = width.slot, .height_expression = height.slot };
                }
            }
            const fill_entry = constructor.style.fill orelse continue;
            fill = (try shapeFill(allocator, state, theme, fill_entry.value)) orelse continue;
            fill_expression = fill_entry.slot;
        }
        errdefer if (fill) |value| allocator.free(value.color);
        const stroke_entry = constructor.style.stroke;
        const stroke = (try shapeStroke(allocator, state, theme, stroke_entry.value)) orelse {
            if (fill) |value| allocator.free(value.color);
            continue;
        };
        errdefer allocator.free(stroke.color);
        const binding = try allocator.dupe(u8, editing_target.binding);
        errdefer allocator.free(binding);
        const path = try allocator.dupe(u8, editing_target.path);
        errdefer allocator.free(path);
        try targets.append(allocator, .{
            .node_id = editing_target.node_id,
            .page_id = editing_target.page_id,
            .binding = binding,
            .kind = constructor.kind,
            .path = path,
            .fill_expression = fill_expression,
            .stroke_expression = stroke_entry.slot,
            .arguments = constructor.arguments(),
            .fill = fill,
            .start = start,
            .end = end,
            .line_route = line_route,
            .arrow_start = arrow_start,
            .arrow_end = arrow_end,
            .closed_source = closed_source,
            .line_source = line_source,
            .marker_source = marker_source,
            .stroke = stroke,
        });
    }
    return try targets.toOwnedSlice(allocator);
}

/// The std:graphics functions the editor reads and writes.
const GraphicsFunction = enum {
    @"rectangle!",
    @"circle!",
    @"block_arrow!",
    @"speech_bubble!",
    @"line!",
    @"elbow_line!",
    open_arrow_marker,
    no_fill,
    solid_fill,
    no_stroke,
    solid_stroke,
    dashed_stroke,
    dotted_stroke,
    dash_dot_stroke,
};

/// The std:graphics function a call denotes, and the declaration it
/// resolves to. The checker records the declaration each callee resolves
/// to, so a shadowing declaration of the same name is not mistaken for the
/// standard one, and a qualified or aliased name still is it.
const GraphicsCall = struct {
    function: GraphicsFunction,
    key: core.FunctionKey,
};

fn graphicsCall(state: *const core.DocumentState, callee: ast.CallableName) ?GraphicsCall {
    const id = callee.call_id orelse return null;
    const key = switch (state.resolved_references.get(id) orelse return null) {
        .function => |key| key,
        else => return null,
    };
    const graphics = state.moduleByPathOrSpec("std:graphics") orelse return null;
    if (key.module_id != graphics.id or key.instance_id != null) return null;
    return .{ .function = std.meta.stringToEnum(GraphicsFunction, key.name) orelse return null, .key = key };
}

fn graphicsFunction(state: *const core.DocumentState, callee: ast.CallableName) ?GraphicsFunction {
    return (graphicsCall(state, callee) orelse return null).function;
}

const ShapeArgument = struct {
    expression: utils.source.ByteSpan,
    value: *const ast.Expr,
};

/// A value of a shape call: where an edit writes it, and the expression
/// that gives it, from the call or from the parameter's declared default.
const ShapeValue = struct {
    slot: ShapeSlot,
    value: *const ast.Expr,
};

const ShapeNumberValue = struct {
    slot: ShapeSlot,
    value: f64,
};

/// A `fill` or `stroke` entry of a shape's style. A null value is one the
/// style leaves to the theme.
const ShapeStyleEntry = struct {
    slot: ShapeSlot,
    value: ?*const ast.Expr,
};

/// The entries of a shape's style the editor writes: `fill` and `stroke`
/// for closed shapes, `stroke` for lines.
const ShapeStyle = struct {
    fill: ?ShapeStyleEntry = null,
    stroke: ShapeStyleEntry,
};

/// Where a new named argument of a call goes: after its last argument, or
/// inside the parentheses of a call without arguments.
const ArgumentsEnd = struct {
    at: utils.source.ByteSpan,
    /// Whether the call has no arguments, so a new one needs no `, `.
    empty: bool,
};

const ShapeConstructor = struct {
    state: *const core.DocumentState,
    kind: ShapeKind,
    call: *const ast.CallExpr,
    key: core.FunctionKey,
    sources: ?[]const ast.ParamSource,
    end: ArgumentsEnd,
    style: ShapeStyle,
    line_route: ?ShapeLineRoute,

    /// The argument the checker binds to the parameter `name`, positional
    /// or named.
    fn argument(self: ShapeConstructor, comptime name: []const u8) ?ShapeArgument {
        const parameter = shape_defaults.parameterIndex(self.state, self.key, name) orelse return null;
        const index = arguments_api.argumentFor(self.sources, parameter, self.call.args.items.len) orelse return null;
        return .{ .expression = argumentExpression(self.call.*, index), .value = &self.call.args.items[index] };
    }

    /// The value the call gives a parameter, or else its declared default,
    /// which an edit replaces by adding a named argument.
    fn value(self: ShapeConstructor, comptime name: []const u8) ?ShapeValue {
        if (self.argument(name)) |found| return .{ .slot = .{ .expression = found.expression }, .value = found.value };
        const parameter = shape_defaults.parameterIndex(self.state, self.key, name) orelse return null;
        const default = shape_defaults.parameterDefault(self.state, self.key, parameter) orelse return null;
        return .{ .slot = self.namedArgument(", " ++ name ++ " = ", "", null), .value = default };
    }

    fn numberValue(self: ShapeConstructor, comptime name: []const u8) ?ShapeNumberValue {
        const found = self.value(name) orelse return null;
        return .{ .slot = found.slot, .value = shapeNumber(found.value.*) orelse return null };
    }

    fn namedArgument(self: ShapeConstructor, prefix: []const u8, suffix: []const u8, group: ?ShapeSlot.Group) ShapeSlot {
        return .{ .insertion = .{
            .at = self.end.at,
            .prefix = prefix,
            .suffix = suffix,
            .group = group,
            .empty_list = self.end.empty,
        } };
    }

    fn arguments(self: ShapeConstructor) utils.source.ByteSpan {
        const spans = self.call.arg_spans.items;
        if (spans.len == 0) return self.end.at;
        return .{ .start = spans[0].start, .end = spans[spans.len - 1].end };
    }
};

/// A `let` binding of a std:graphics shape constructor whose style, if it
/// has one, is a patch of only the entries the editor writes: `fill` and
/// `stroke` for closed shapes, `stroke` for lines.
fn shapeConstructor(state: *const core.DocumentState, source: []const u8, statement: *const ast.Statement, binding: []const u8) ?ShapeConstructor {
    const let_binding = switch (statement.kind) {
        .let_binding => |*value| value,
        else => return null,
    };
    if (!std.mem.eql(u8, let_binding.name, binding)) return null;
    const call = switch (let_binding.expr) {
        .call => |*value| value,
        else => return null,
    };
    const graphics = graphicsCall(state, call.callee) orelse return null;
    const kind: ShapeKind = switch (graphics.function) {
        .@"rectangle!" => .rectangle,
        .@"circle!" => .circle,
        .@"block_arrow!" => .arrow,
        .@"speech_bubble!" => .speech_bubble,
        .@"line!", .@"elbow_line!" => .line,
        else => return null,
    };
    const line_route: ?ShapeLineRoute = switch (graphics.function) {
        .@"line!" => .straight,
        .@"elbow_line!" => .elbow,
        else => null,
    };
    if (call.arg_spans.items.len != call.args.items.len) return null;
    var constructor = ShapeConstructor{
        .state = state,
        .kind = kind,
        .call = call,
        .key = graphics.key,
        .sources = state.argumentMap(call.*),
        .end = argumentsEnd(source, call) orelse return null,
        .style = undefined,
        .line_route = line_route,
    };
    const line = kind == .line;
    constructor.style = if (constructor.argument("style")) |style|
        shapeStylePatch(source, style.value, line) orelse return null
    else
        omittedStyle(constructor, line);
    return constructor;
}

fn argumentsEnd(source: []const u8, call: *const ast.CallExpr) ?ArgumentsEnd {
    const spans = call.arg_spans.items;
    if (spans.len != 0) {
        const position = spans[spans.len - 1].end;
        return .{ .at = .{ .start = position, .end = position }, .empty = false };
    }
    // `name()`: the parentheses follow the callee, with only trivia
    // between them.
    if (call.type_args.items.len != 0) return null;
    var position = (call.callee.span orelse return null).end;
    utils.source.skipTriviaFrom(source, &position);
    if (position >= source.len or source[position] != '(') return null;
    position += 1;
    utils.source.skipTriviaFrom(source, &position);
    if (position >= source.len or source[position] != ')') return null;
    return .{ .at = .{ .start = position, .end = position }, .empty = true };
}

/// A call without a style draws in the theme's shape style; an edit adds
/// the style argument with the entries it writes.
fn omittedStyle(constructor: ShapeConstructor, line: bool) ShapeStyle {
    if (line) return .{ .stroke = .{ .slot = constructor.namedArgument(", style = with { stroke = ", " }", null), .value = null } };
    const style_argument: ShapeSlot.Group = .{ .opening = ", style = with {", .closing = " }", .separator = "," };
    return .{
        .fill = .{ .slot = constructor.namedArgument(" fill = ", "", style_argument), .value = null },
        .stroke = .{ .slot = constructor.namedArgument(" stroke = ", "", style_argument), .value = null },
    };
}

fn shapeStylePatch(source: []const u8, expr: *const ast.Expr, line: bool) ?ShapeStyle {
    const patch = switch (expr.*) {
        .patch => |*value| value,
        else => return null,
    };
    var fill: ?ShapeStyleEntry = null;
    var stroke: ?ShapeStyleEntry = null;
    for (patch.fields.items) |*entry| {
        if (entry.op != .set or entry.path.items.len != 1 or entry.value_unfinished) return null;
        const name = entry.path.items[0].name;
        const slot = if (std.mem.eql(u8, name, "stroke"))
            &stroke
        else if (!line and std.mem.eql(u8, name, "fill"))
            &fill
        else
            return null;
        if (slot.* != null) return null;
        // The span of an entry's value starts right after its `=`.
        var start = entry.value_span.start;
        if (entry.value_span.end > source.len) return null;
        utils.source.skipTriviaFrom(source[0..entry.value_span.end], &start);
        slot.* = .{
            .slot = .{ .expression = .{ .start = start, .end = entry.value_span.end } },
            .value = &entry.value,
        };
    }
    // An entry the patch leaves out takes the theme's; an edit adds it
    // after the last entry, or before the closing brace of an empty patch.
    const brace = patch.body_span.end;
    if (brace >= source.len or source[brace] != '}') return null;
    const gap: PatchGap = if (patch.fields.items.len == 0)
        .{ .empty = .{ .brace = brace, .open = brace > 0 and source[brace - 1] == '{' } }
    else
        .{ .after = patch.fields.items[patch.fields.items.len - 1].value_span.end };
    if (!line and fill == null) fill = .{ .slot = gap.entry("fill"), .value = null };
    if (stroke == null) stroke = .{ .slot = gap.entry("stroke"), .value = null };
    return .{ .fill = fill, .stroke = stroke.? };
}

/// Where an entry an edit adds to a patch goes. Each entry an edit adds
/// stands alone, so it may add either or both.
const PatchGap = union(enum) {
    /// `with {}` or `with { }`: the entries share the space before the
    /// brace at `brace`, separated by a comma.
    empty: struct { brace: usize, open: bool },
    /// `with { stroke = s }`: after the last entry's value, which ends here.
    after: usize,

    fn entry(self: PatchGap, comptime name: []const u8) ShapeSlot {
        return switch (self) {
            .empty => |empty| .{ .insertion = .{
                .at = .{ .start = empty.brace, .end = empty.brace },
                .prefix = if (empty.open) " " ++ name ++ " = " else name ++ " = ",
                .group = if (empty.open)
                    .{ .opening = "", .closing = " ", .separator = "," }
                else
                    .{ .opening = "", .closing = " ", .separator = ", " },
            } },
            .after => |end| .{ .insertion = .{
                .at = .{ .start = end, .end = end },
                .prefix = ", " ++ name ++ " = ",
            } },
        };
    }
};

/// The source of an argument value, without the whitespace before `,` or `)`.
fn argumentExpression(call: ast.CallExpr, index: usize) utils.source.ByteSpan {
    const span = call.arg_spans.items[index];
    return .{ .start = span.start, .end = span.end };
}

/// Whether a marker argument is the open arrow; null for a marker the
/// editor cannot represent.
fn shapeArrowMarker(state: *const core.DocumentState, expr: *const ast.Expr) ?bool {
    return switch (expr.*) {
        .none => false,
        .call => |*call| if (graphicsFunction(state, call.callee)) |function|
            if (function == .open_arrow_marker) true else null
        else
            null,
        else => null,
    };
}

fn shapeNumber(expr: ast.Expr) ?f64 {
    const value = switch (expr) {
        .number => |number| number,
        else => return null,
    };
    return if (std.math.isFinite(value)) value else null;
}

/// The expression a paint call gives the parameter `name`: its argument,
/// or else the parameter's declared default.
fn paintArgument(state: *const core.DocumentState, call: *const ast.CallExpr, key: core.FunctionKey, comptime name: []const u8) ?*const ast.Expr {
    const parameter = shape_defaults.parameterIndex(state, key, name) orelse return null;
    if (arguments_api.argumentFor(state.argumentMap(call.*), parameter, call.args.items.len)) |index| return &call.args.items[index];
    return shape_defaults.parameterDefault(state, key, parameter);
}

/// Whether every argument of the call fills one of the parameters `names`,
/// the ones the editor writes; an edit would lose any other.
fn argumentsOnly(state: *const core.DocumentState, call: *const ast.CallExpr, key: core.FunctionKey, names: []const []const u8) bool {
    const declaration = state.functions.getPtr(key) orelse return false;
    const parameters = declaration.params.items;
    for (0..call.args.items.len) |index| {
        const parameter = arguments_api.parameterOfArgument(call.arg_names, index, parameters) orelse return false;
        for (names) |name| {
            if (std.mem.eql(u8, parameters[parameter].name, name)) break;
        } else return false;
    }
    return true;
}

fn colorArgument(allocator: std.mem.Allocator, expr: *const ast.Expr) !?[]u8 {
    return switch (expr.*) {
        .color => |value| try colorHex(allocator, value),
        else => null,
    };
}

/// The fill a shape's style gives, or the page theme's when the style
/// leaves it out.
fn shapeFill(allocator: std.mem.Allocator, state: *const core.DocumentState, theme: ShapeTheme, expr: ?*const ast.Expr) !?ShapeFill {
    const call = switch ((expr orelse return try copyFill(allocator, theme.fill orelse return null)).*) {
        .call => |*value| value,
        else => return null,
    };
    const graphics = graphicsCall(state, call.callee) orelse return null;
    switch (graphics.function) {
        .no_fill => {
            if (call.args.items.len != 0) return null;
            const offer = theme.fill orelse return null;
            return .{ .enabled = false, .color = try allocator.dupe(u8, offer.color), .opacity = 1 };
        },
        .solid_fill => {
            if (!argumentsOnly(state, call, graphics.key, &.{ "color", "opacity" })) return null;
            const opacity = shapeNumber((paintArgument(state, call, graphics.key, "opacity") orelse return null).*) orelse return null;
            if (opacity < 0 or opacity > 1) return null;
            const color = (try colorArgument(allocator, paintArgument(state, call, graphics.key, "color") orelse return null)) orelse return null;
            return .{ .enabled = true, .color = color, .opacity = opacity };
        },
        else => return null,
    }
}

/// The stroke a shape's style gives, or the page theme's when the style
/// leaves it out.
fn shapeStroke(allocator: std.mem.Allocator, state: *const core.DocumentState, theme: ShapeTheme, expr: ?*const ast.Expr) !?ShapeStroke {
    const call = switch ((expr orelse return try copyStroke(allocator, theme.stroke orelse return null)).*) {
        .call => |*value| value,
        else => return null,
    };
    const graphics = graphicsCall(state, call.callee) orelse return null;
    const style: ShapeStrokeStyle = switch (graphics.function) {
        .no_stroke => {
            if (call.args.items.len != 0) return null;
            var stroke = try copyStroke(allocator, theme.stroke orelse return null);
            stroke.enabled = false;
            return stroke;
        },
        .solid_stroke => .solid,
        .dashed_stroke => .dashed,
        .dotted_stroke => .dotted,
        .dash_dot_stroke => .dash_dot,
        else => return null,
    };
    if (!argumentsOnly(state, call, graphics.key, &.{ "color", "width" })) return null;
    const width = shapeNumber((paintArgument(state, call, graphics.key, "width") orelse return null).*) orelse return null;
    if (width <= 0) return null;
    const color = (try colorArgument(allocator, paintArgument(state, call, graphics.key, "color") orelse return null)) orelse return null;
    return .{ .enabled = true, .color = color, .width = width, .style = style };
}

fn copyFill(allocator: std.mem.Allocator, fill: ShapeFill) !ShapeFill {
    var copy = fill;
    copy.color = try allocator.dupe(u8, fill.color);
    return copy;
}

fn copyStroke(allocator: std.mem.Allocator, stroke: ShapeStroke) !ShapeStroke {
    var copy = stroke;
    copy.color = try allocator.dupe(u8, stroke.color);
    return copy;
}

/// The shape style of the theme of page `page_id`, which a shape on it
/// draws where its own style leaves a paint out: the shape display patches
/// `page.theme.shape` with the shape's style.
fn shapeTheme(allocator: std.mem.Allocator, state: *const core.DocumentState, page_id: core.NodeId) !ShapeTheme {
    const page = pageNode(state, page_id) orelse return .{};
    var slot = (try core.fields.get(allocator, state, page, "theme")) orelse return .{};
    defer slot.deinit(allocator);
    const fill = core.fields.pathValue(slot.value, &.{ "shape", "fill" });
    const stroke = core.fields.pathValue(slot.value, &.{ "shape", "stroke" });
    const fill_color = if (fill) |value| paintColor(value) else null;
    const stroke_color = if (stroke) |value| paintColor(value) else null;
    var theme: ShapeTheme = .{};
    errdefer theme.deinit(allocator);
    // A disabled paint offers its own color, or else the other paint's.
    if (fill) |value| theme.fill = try themeFill(allocator, value, fill_color orelse stroke_color);
    if (stroke) |value| theme.stroke = try themeStroke(allocator, value, stroke_color orelse fill_color);
    return theme;
}

fn pageNode(state: *const core.DocumentState, id: core.NodeId) ?*const core.Node {
    for (state.graph.nodes.items) |*node| {
        if (node.id == id and node.kind == .page) return node;
    }
    return null;
}

/// A theme's `Fill` as the editor shows it: none, a solid color, or a
/// gradient or a pattern by its first color, the start of the gradient or
/// the background of the pattern, or else the pattern's own color.
fn themeFill(allocator: std.mem.Allocator, value: core.Value, offer: ?[]const u8) !?ShapeFill {
    const kind = switch (core.fields.pathValue(value, &.{"kind"}) orelse return null) {
        .enum_case => |case| case.case_name,
        else => return null,
    };
    const opacity = valueNumber(core.fields.pathValue(value, &.{"opacity"}) orelse return null) orelse return null;
    if (opacity < 0 or opacity > 1) return null;
    const pattern: core.Value = core.fields.pathValue(value, &.{"pattern"}) orelse .none;
    if (std.mem.eql(u8, kind, "none") and pattern == .none) {
        const color = (try colorHex(allocator, offer orelse return null)) orelse return null;
        return .{ .enabled = false, .color = color, .opacity = opacity };
    }
    const paint: ShapeFillPaint = if (pattern != .none)
        .pattern
    else
        std.meta.stringToEnum(ShapeFillPaint, kind) orelse return null;
    const first = paintColor(value) orelse if (pattern != .none)
        patternColor(pattern) orelse offer orelse return null
    else
        return null;
    const color = (try colorHex(allocator, first)) orelse return null;
    return .{ .enabled = true, .color = color, .opacity = opacity, .paint = paint };
}

fn patternColor(pattern: core.Value) ?[]const u8 {
    if (core.fields.pathValue(pattern, &.{"fill"})) |fill| if (fill == .string) return fill.string;
    return paintColor(core.fields.pathValue(pattern, &.{"stroke"}) orelse return null);
}

/// A theme's `Stroke`, when it is a line the editor writes: one the
/// solid, dashed, dotted or dash-dot stroke function of std:graphics draws
/// with its default dash lengths. A stroke without a color draws nothing.
fn themeStroke(allocator: std.mem.Allocator, value: core.Value, offer: ?[]const u8) !?ShapeStroke {
    const width = valueNumber(core.fields.pathValue(value, &.{"width"}) orelse return null) orelse return null;
    if (width <= 0) return null;
    const opacity = valueNumber(core.fields.pathValue(value, &.{"opacity"}) orelse return null) orelse return null;
    const dash = switch (core.fields.pathValue(value, &.{"dash"}) orelse return null) {
        .string => |text| text,
        else => return null,
    };
    const style = strokeStyle(dash, width) orelse return null;
    const round = style == .dotted;
    if (!enumCaseIs(core.fields.pathValue(value, &.{"cap"}), if (round) "round" else "butt")) return null;
    if (!enumCaseIs(core.fields.pathValue(value, &.{"join"}), if (round) "round" else "miter")) return null;
    const color = paintColor(value);
    if (color != null and opacity != 1) return null;
    const hex = (try colorHex(allocator, color orelse offer orelse return null)) orelse return null;
    return .{ .enabled = color != null, .color = hex, .width = width, .style = style };
}

/// The style of a stroke of width `width` whose dashes are `dash`, when
/// they are the default dashes of a std:graphics stroke function:
/// `dashed_stroke` draws 8 on and 5 off, `dotted_stroke` dots of its
/// width 4 apart, and `dash_dot_stroke` 8 on, 4 off, a dot and 4 off.
fn strokeStyle(dash: []const u8, width: f64) ?ShapeStrokeStyle {
    if (dash.len == 0) return .solid;
    var lengths: [4]f64 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, dash, ',');
    while (parts.next()) |part| {
        if (count == lengths.len) return null;
        lengths[count] = std.fmt.parseFloat(f64, std.mem.trim(u8, part, " ")) catch return null;
        count += 1;
    }
    const patterns = [_]struct { style: ShapeStrokeStyle, lengths: []const f64 }{
        .{ .style = .dashed, .lengths = &.{ 8, 5 } },
        .{ .style = .dotted, .lengths = &.{ width, 4 } },
        .{ .style = .dash_dot, .lengths = &.{ 8, 4, width, 4 } },
    };
    for (patterns) |pattern| {
        if (std.mem.eql(f64, pattern.lengths, lengths[0..count])) return pattern.style;
    }
    return null;
}

fn enumCaseIs(value: ?core.Value, case_name: []const u8) bool {
    return switch (value orelse return false) {
        .enum_case => |case| std.mem.eql(u8, case.case_name, case_name),
        else => false,
    };
}

fn paintColor(paint: core.Value) ?[]const u8 {
    return switch (core.fields.pathValue(paint, &.{"color"}) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// A number of the document as its source writes it: the shortest decimal
/// that reads back as the same single-precision value, such as 1.6.
fn valueNumber(value: core.Value) ?f64 {
    const number = switch (value) {
        .number => |number| number,
        else => return null,
    };
    if (!std.math.isFinite(number)) return null;
    var buffer: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

fn colorHex(allocator: std.mem.Allocator, text: []const u8) !?[]u8 {
    const rgb = utils.color.parse(text) orelse return null;
    const red: u8 = @intFromFloat(@round(std.math.clamp(rgb.r, 0, 1) * 255));
    const green: u8 = @intFromFloat(@round(std.math.clamp(rgb.g, 0, 1) * 255));
    const blue: u8 = @intFromFloat(@round(std.math.clamp(rgb.b, 0, 1) * 255));
    const digits = "0123456789abcdef";
    const result = try allocator.alloc(u8, 7);
    result[0] = '#';
    result[1] = digits[red >> 4];
    result[2] = digits[red & 0x0f];
    result[3] = digits[green >> 4];
    result[4] = digits[green & 0x0f];
    result[5] = digits[blue >> 4];
    result[6] = digits[blue & 0x0f];
    return result;
}

fn moduleForPath(state: *const core.DocumentState, path: []const u8) ?*const core.SourceModule {
    for (state.modules.entries.items) |*module| {
        const module_path = module.path orelse continue;
        if (std.mem.eql(u8, module_path, path)) return module;
    }
    return null;
}

fn pageForSpan(module: *const core.SourceModule, span: utils.source.ByteSpan) ?*const ast.PageDecl {
    for (module.syntax.pages.items) |*page| {
        if (page.span.start == span.start and page.span.end == span.end) return page;
    }
    return null;
}

fn statementForSpan(page: *const ast.PageDecl, span: utils.source.ByteSpan) ?*const ast.Statement {
    for (page.statements.items) |*statement| {
        if (statement.span.start == span.start and statement.span.end == span.end) return statement;
    }
    return null;
}

fn collectPageEditingTargets(allocator: std.mem.Allocator, state: *const core.DocumentState) ![]PageEditingTarget {
    var targets = std.ArrayList(PageEditingTarget).empty;
    errdefer {
        deinitPageEditingTargets(allocator, targets.items);
        targets.deinit(allocator);
    }
    for (state.source_map.pages.items) |page_source| {
        const module = state.moduleById(page_source.module_id) orelse continue;
        if (module.path == null) continue;
        const page_decl = sourcePage(module, page_source) orelse continue;
        var names = try binding_names.Generator.initForModule(allocator, state, module.id, page_decl);
        defer names.deinit();
        const rectangle_binding = try names.forStatement(0, "rectangle");
        const circle_binding = try names.forStatement(1, "circle");
        const arrow_binding = try names.forStatement(2, "block_arrow");
        const line_binding = try names.forStatement(3, "line");
        const icon_binding = try names.forStatement(4, "icon");
        const speech_bubble_binding = try names.forStatement(5, "speech_bubble");
        const image_binding = try names.forStatement(6, "image");
        try appendPageEditingTarget(allocator, &targets, .{
            .page_id = page_source.page_id,
            .module_id = page_source.module_id,
            .path = page_source.path,
            .page = .{ .start = page_source.span_start, .end = page_source.span_end },
            .first_constraint_start = firstConstraintStart(page_decl),
            .rectangle_binding = rectangle_binding,
            .circle_binding = circle_binding,
            .arrow_binding = arrow_binding,
            .line_binding = line_binding,
            .icon_binding = icon_binding,
            .image_binding = image_binding,
            .speech_bubble_binding = speech_bubble_binding,
            .shape_theme = try shapeTheme(allocator, state, page_source.page_id),
        });
    }
    return try targets.toOwnedSlice(allocator);
}

fn collectEditingTargets(allocator: std.mem.Allocator, state: *core.DocumentState) ![]EditingTarget {
    var targets = std.ArrayList(EditingTarget).empty;
    errdefer {
        deinitEditingTargets(allocator, targets.items);
        targets.deinit(allocator);
    }
    var seen = std.AutoHashMap(core.NodeId, void).init(allocator);
    defer seen.deinit();
    for (state.source_map.pages.items) |page_source| {
        const module = state.moduleById(page_source.module_id) orelse continue;
        if (module.path == null) continue;
        const page_decl = sourcePage(module, page_source) orelse continue;
        var names = try binding_names.Generator.initForModule(allocator, state, module.id, page_decl);
        defer names.deinit();

        for (state.source_map.objects.items) |object_source| {
            if (object_source.module_id != module.id or object_source.page_id != page_source.page_id or seen.contains(object_source.node_id)) continue;
            if (state.parentPageOf(object_source.node_id) != object_source.page_id) continue;
            const statement = topLevelSourceStatement(page_decl, object_source) orelse continue;
            const page_index = pageOrderIndex(state.graph.page_order.items, object_source.page_id) orelse continue;
            const node = state.getNode(object_source.node_id) orelse continue;
            if (node.kind != .object) continue;

            const binding_required = object_source.binding_base != null;
            const binding = if (object_source.binding_base) |base| blk: {
                const generated = try names.forStatement(statement.span.start, base);
                break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ generated, object_source.path });
            } else try allocator.dupe(u8, object_source.path);
            defer allocator.free(binding);

            try seen.put(object_source.node_id, {});
            try appendEditingTarget(allocator, &targets, .{
                .node_id = node.id,
                .page_id = object_source.page_id,
                .page_index = page_index,
                .page_name = state.getNode(object_source.page_id).?.name,
                .binding = binding,
                .binding_required = binding_required,
                .binding_introduction = if (binding_required) bindingIntroduction(module.source, statement) else null,
                .minimum_width = editor_edit.minimum_component_width,
                .statement = .{ .start = statement.span.start, .end = statement.span.end },
                .path = page_source.path,
                .page = .{ .start = page_decl.span.start, .end = page_decl.span.end },
            });
        }
    }
    return try targets.toOwnedSlice(allocator);
}

fn bindingIntroduction(source: []const u8, statement: *const ast.Statement) editor_edit.BindingIntroduction {
    var result = editor_edit.BindingIntroduction{
        .statement = .{ .start = statement.span.start, .end = statement.span.end },
    };
    if (statement.kind != .expr_stmt or statement.kind.expr_stmt != .call) return result;
    const call = statement.kind.expr_stmt.call;
    const callee = call.callee.span orelse return result;
    if (callee.start != statement.span.start or call.args.items.len != 1 or call.args.items[0] != .string) return result;
    const text = call.args.items[0].string.source_span orelse return result;
    if (callee.end > text.start or text.end > source.len) return result;
    // Line-text sugar has only whitespace between the callee and its content.
    // Quoted strings, block strings and ordinary arguments retain their syntax.
    if (std.mem.trim(u8, source[callee.end..text.start], " \t").len == 0) {
        result.line_text = .{
            .callee = .{ .start = callee.start, .end = callee.end },
            .text = .{ .start = text.start, .end = text.end },
        };
    }
    return result;
}

const PageEditingTargetView = struct {
    page_id: core.NodeId,
    module_id: core.SourceModuleId,
    path: []const u8,
    page: utils.source.ByteSpan,
    first_constraint_start: ?usize,
    rectangle_binding: []const u8,
    circle_binding: []const u8,
    arrow_binding: []const u8,
    line_binding: []const u8,
    icon_binding: []const u8,
    image_binding: []const u8,
    speech_bubble_binding: []const u8,
    /// Owned; the target takes it.
    shape_theme: ShapeTheme,
};

fn appendPageEditingTarget(allocator: std.mem.Allocator, targets: *std.ArrayList(PageEditingTarget), view: PageEditingTargetView) !void {
    errdefer view.shape_theme.deinit(allocator);
    const path = try allocator.dupe(u8, view.path);
    errdefer allocator.free(path);
    const rectangle_binding = try allocator.dupe(u8, view.rectangle_binding);
    errdefer allocator.free(rectangle_binding);
    const circle_binding = try allocator.dupe(u8, view.circle_binding);
    errdefer allocator.free(circle_binding);
    const arrow_binding = try allocator.dupe(u8, view.arrow_binding);
    errdefer allocator.free(arrow_binding);
    const line_binding = try allocator.dupe(u8, view.line_binding);
    errdefer allocator.free(line_binding);
    const icon_binding = try allocator.dupe(u8, view.icon_binding);
    errdefer allocator.free(icon_binding);
    const image_binding = try allocator.dupe(u8, view.image_binding);
    errdefer allocator.free(image_binding);
    const speech_bubble_binding = try allocator.dupe(u8, view.speech_bubble_binding);
    errdefer allocator.free(speech_bubble_binding);
    try targets.append(allocator, .{
        .page_id = view.page_id,
        .module_id = view.module_id,
        .path = path,
        .page = view.page,
        .first_constraint_start = view.first_constraint_start,
        .rectangle_binding = rectangle_binding,
        .circle_binding = circle_binding,
        .arrow_binding = arrow_binding,
        .line_binding = line_binding,
        .icon_binding = icon_binding,
        .image_binding = image_binding,
        .speech_bubble_binding = speech_bubble_binding,
        .shape_theme = view.shape_theme,
    });
}

const EditingTargetView = struct {
    node_id: core.NodeId,
    page_id: core.NodeId,
    page_index: usize,
    page_name: []const u8,
    binding: []const u8,
    binding_required: bool,
    minimum_width: f64,
    statement: utils.source.ByteSpan,
    binding_introduction: ?editor_edit.BindingIntroduction = null,
    path: []const u8,
    page: utils.source.ByteSpan,
};

fn appendEditingTarget(allocator: std.mem.Allocator, targets: *std.ArrayList(EditingTarget), view: EditingTargetView) !void {
    const page_name = try allocator.dupe(u8, view.page_name);
    errdefer allocator.free(page_name);
    const binding = try allocator.dupe(u8, view.binding);
    errdefer allocator.free(binding);
    const path = try allocator.dupe(u8, view.path);
    errdefer allocator.free(path);
    try targets.append(allocator, .{
        .node_id = view.node_id,
        .page_id = view.page_id,
        .page_index = view.page_index,
        .page_name = page_name,
        .binding = binding,
        .binding_required = view.binding_required,
        .minimum_width = view.minimum_width,
        .statement = view.statement,
        .binding_introduction = view.binding_introduction,
        .path = path,
        .page = view.page,
    });
}

fn deinitEditingTargets(allocator: std.mem.Allocator, targets: []const EditingTarget) void {
    for (targets) |target| {
        allocator.free(target.page_name);
        allocator.free(target.binding);
        allocator.free(target.path);
    }
}

fn deinitPageEditingTargets(allocator: std.mem.Allocator, targets: []const PageEditingTarget) void {
    for (targets) |target| {
        allocator.free(target.path);
        allocator.free(target.rectangle_binding);
        allocator.free(target.circle_binding);
        allocator.free(target.arrow_binding);
        allocator.free(target.line_binding);
        allocator.free(target.icon_binding);
        allocator.free(target.image_binding);
        allocator.free(target.speech_bubble_binding);
        target.shape_theme.deinit(allocator);
    }
}

fn deinitShapeEditingTargets(allocator: std.mem.Allocator, targets: []const ShapeEditingTarget) void {
    for (targets) |target| {
        allocator.free(target.binding);
        allocator.free(target.path);
        if (target.fill) |fill| allocator.free(fill.color);
        allocator.free(target.stroke.color);
    }
}

fn sourcePage(module: *const core.SourceModule, page_source: core.PageSource) ?*const ast.PageDecl {
    for (module.syntax.pages.items) |*page| {
        if (page.span.start == page_source.span_start and page.span.end == page_source.span_end) return page;
    }
    return null;
}

fn firstConstraintStart(page: *const ast.PageDecl) ?usize {
    for (page.statements.items) |statement| switch (statement.kind) {
        .constrain => return statement.span.start,
        else => {},
    };
    return null;
}

fn topLevelSourceStatement(page: *const ast.PageDecl, object_source: core.ObjectSource) ?*const ast.Statement {
    for (page.statements.items) |*statement| {
        if (statement.span.start != object_source.span_start or statement.span.end != object_source.span_end) continue;
        if (object_source.binding_base != null) {
            if (statement.kind == .expr_stmt) return statement;
            return null;
        }
        const binding = switch (statement.kind) {
            .let_binding => |value| value,
            else => return null,
        };
        const base_end = std.mem.indexOfScalar(u8, object_source.path, '.') orelse object_source.path.len;
        if (std.mem.eql(u8, binding.name, object_source.path[0..base_end])) return statement;
        return null;
    }
    return null;
}

fn pageOrderIndex(page_order: []const core.NodeId, page_id: core.NodeId) ?usize {
    for (page_order, 0..) |candidate, index| {
        if (candidate == page_id) return index + 1;
    }
    return null;
}
