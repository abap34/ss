const Workspace = @import("workspace.zig").Workspace;
const std = @import("std");
const model = @import("model");
const fields = @import("../core/fields.zig");
const font_model = @import("../core/font.zig");
const markdown = @import("../core/markdown.zig");
const render_policy = @import("../core/render_policy.zig");
const render_paint = @import("../core/render_paint.zig");
const text_measure = @import("../render/text/measure.zig");
const style_defaults = @import("style.zig");
const utils = @import("utils");
const source = utils.source;

const Node = model.Node;
const Defaults = @import("document.zig").Defaults;
const LayoutStyle = model.TextStyle;

pub const MeasurementCache = struct {
    allocator: std.mem.Allocator,
    values: std.AutoHashMap([32]u8, text_measure.ParagraphMeasurement),
    /// Markdown blocks use renderer geometry instead of a separate layout algorithm.
    render_provider: ?@import("workspace.zig").MeasurementProvider = null,

    pub fn initWithRenderProvider(allocator: std.mem.Allocator, provider: ?@import("workspace.zig").MeasurementProvider) MeasurementCache {
        return .{
            .allocator = allocator,
            .values = std.AutoHashMap([32]u8, text_measure.ParagraphMeasurement).init(allocator),
            .render_provider = provider,
        };
    }

    pub fn deinit(self: *MeasurementCache) void {
        self.values.deinit();
    }

    fn paragraph(self: *MeasurementCache, text: []const u8, font: font_model.Face, font_size: f32, width: f32, wrap: bool, emoji_spacing: f32, styles: []const text_measure.ParagraphStyle) !text_measure.ParagraphMeasurement {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        std.hash.autoHashStrat(&hash, .{ text, font, @as(u32, @bitCast(font_size)), @as(u32, @bitCast(width)), wrap, @as(u32, @bitCast(emoji_spacing)), styles }, .Deep);
        const key = hash.finalResult();
        if (self.values.get(key)) |cached| return cached;
        const measured = try text_measure.paragraph(self.allocator, text, font, font_size, width, wrap, emoji_spacing, styles);
        if (self.values.count() < 4096) try self.values.put(key, measured);
        return measured;
    }

    fn renderedMeasurement(self: *MeasurementCache, state: *Workspace, node: *const Node, width: f32, mode: model.LayoutMeasurementMode) !?model.LayoutMeasurement {
        const provider = self.render_provider orelse return null;
        return try provider.measure(provider.context, state, node, width, mode);
    }
};

fn styleForNode(state: *Workspace, node: *const Node) LayoutStyle {
    return style_defaults.styleForNode(state.source, node);
}

fn maxWidthForStyle(style: LayoutStyle) f32 {
    return Defaults.width - style.default_x - style.default_right_inset;
}

fn assetScale(state: *Workspace, node: *const Node) f32 {
    return positiveRecordFloatProperty(state.source, node, "image", "scale") orelse 1.0;
}

fn chromePadding(state: *Workspace, node: *const Node, comptime field: []const u8) f32 {
    return if (model.nodeTextContentKind(node) == .code)
        fields.nonNegativePathFloatProperty(state.source, node, "code", &.{ "chrome", field }) orelse 0
    else
        nonNegativeRecordFloatProperty(state.source, node, "chrome", field) orelse 0;
}

pub fn chromePadX(state: *Workspace, node: *const Node) f32 {
    return chromePadding(state, node, "padding_x");
}

pub fn chromePadY(state: *Workspace, node: *const Node) f32 {
    return chromePadding(state, node, "padding_y");
}

pub fn contentFrame(state: *Workspace, node: *const Node, frame: model.Frame) model.Frame {
    const pad_x = chromePadX(state, node);
    const pad_y = chromePadY(state, node);
    return .{
        .x = frame.x + pad_x,
        .y = frame.y + pad_y,
        .width = @max(@as(f32, 0), frame.width - 2.0 * pad_x),
        .height = @max(@as(f32, 0), frame.height - 2.0 * pad_y),
        .x_set = frame.x_set,
        .y_set = frame.y_set,
    };
}

pub fn intrinsicWidth(state: *Workspace, node: *const Node) !f32 {
    return intrinsicWidthWithCache(state, node, null);
}

pub fn intrinsicWidthCached(state: *Workspace, node: *const Node, cache: *MeasurementCache) !f32 {
    return try intrinsicWidthWithCache(state, node, cache);
}

fn intrinsicWidthWithCache(state: *Workspace, node: *const Node, cache: ?*MeasurementCache) !f32 {
    if (render_policy.naturalPathSize(node)) |size| return size.width;
    const layout_style = styleForNode(state, node);
    const content = model.nodeDisplayContent(node);
    const chrome_width = 2.0 * chromePadX(state, node);
    if (!model.isGroupNode(node) and shouldWrapNode(state, node)) return maxWidthForStyle(layout_style);
    if (cache) |measurements| {
        const available_width = maxWidthForStyle(layout_style) + chrome_width;
        if (try measurements.renderedMeasurement(state, node, available_width, .natural)) |measured| {
            if (measured.width > 0) {
                return measured.width;
            }
        }
        if (measurements.render_provider != null and model.nodeImageSourceKind(node) != null) return error.ResourceMeasurementUnavailable;
    }
    switch (model.nodePayloadKind(node) orelse .text) {
        .image_ref, .pdf_ref => {
            return @min(maxWidthForStyle(layout_style), Defaults.default_asset_width) * assetScale(state, node) + chrome_width;
        },
        .latex => return maxWidthForStyle(layout_style) + chrome_width,
        else => {},
    }

    if (markdown.shouldParseBlocksNode(state.source, node)) return error.LayoutMeasurementUnavailable;
    if (model.nodeTextContentKind(node) == null) return maxWidthForStyle(layout_style) + chrome_width;
    var max_width: f32 = 0;
    const plain = render_policy.resolveTypography(state.source, node);
    var lines = source.lineIterator(content);
    while (lines.next()) |line_view| {
        const line = line_view.text(content);
        max_width = @max(max_width, measuredTextDrawExtent(cache, state.allocator, line, plain));
    }
    if (max_width <= 0) max_width = 1;
    return max_width + chrome_width;
}

pub fn intrinsicHeight(state: *Workspace, node: *const Node, frame: model.Frame) !f32 {
    return intrinsicHeightWithCache(state, node, frame, null);
}

pub fn intrinsicHeightCached(state: *Workspace, node: *const Node, frame: model.Frame, cache: *MeasurementCache) !f32 {
    return try intrinsicHeightWithCache(state, node, frame, cache);
}

pub fn frameConstrainedMeasurementCached(state: *Workspace, node: *const Node, frame: model.Frame, cache: *MeasurementCache) !?model.LayoutMeasurement {
    if (render_policy.naturalPathSize(node) != null) return try cache.renderedMeasurement(state, node, frame.width, .width_constrained);
    const measured_outer_width = if (frame.width > 0) frame.width else 1;
    return try cache.renderedMeasurement(state, node, measured_outer_width, .width_constrained);
}

fn intrinsicHeightWithCache(state: *Workspace, node: *const Node, frame: model.Frame, cache: ?*MeasurementCache) !f32 {
    if (render_policy.naturalPathSize(node)) |size| return size.height;
    const layout_style = styleForNode(state, node);
    const chrome_height = 2.0 * chromePadY(state, node);
    const measured_outer_width = if (frame.width > 0)
        frame.width
    else
        @max(@as(f32, 1.0), try intrinsicWidthWithCache(state, node, cache));
    if (cache) |measurements| {
        if (try measurements.renderedMeasurement(state, node, measured_outer_width, .width_constrained)) |measured| {
            if (measured.height > 0) return measured.height;
        }
    }
    return switch (model.nodePayloadKind(node) orelse .text) {
        .image_ref, .pdf_ref => Defaults.max_figure_height * assetScale(state, node) + chrome_height,
        .latex => blk: {
            const content = model.nodeDisplayContent(node);
            const lines = @max(source.lineCount(content), 1);
            const base = @as(f32, @floatFromInt(lines)) * 22.0 + 2.0;
            const latex = render_policy.resolveLatex(state.source, node);
            break :blk @min(Defaults.max_math_height, @max(latex.min_height, base)) * latex.scale + chrome_height;
        },
        else => blk: {
            const content = model.nodeDisplayContent(node);
            const width = @max(@as(f32, 1.0), measured_outer_width - 2.0 * chromePadX(state, node));
            if (model.nodeTextContentKind(node) == null) break :blk layout_style.line_height + chrome_height;
            if (markdown.shouldParseBlocksNode(state.source, node)) return error.LayoutMeasurementUnavailable;
            break :blk measuredPlainTextHeight(state, node, cache, content, width) + chrome_height;
        },
    };
}

fn measuredPlainTextHeight(state: *Workspace, node: *const Node, cache: ?*MeasurementCache, content: []const u8, width: f32) f32 {
    const plain = render_policy.resolveTypography(state.source, node);
    const lines = if (shouldWrapNode(state, node)) wrappedLineCount(state, cache, plain, content, width) else source.lineCount(content);
    return @as(f32, @floatFromInt(lines)) * plain.line_height;
}

pub fn shouldWrapNode(state: *Workspace, node: *const Node) bool {
    return style_defaults.shouldWrapNode(state.source, node);
}

const positiveRecordFloatProperty = fields.positiveRecordFloatProperty;

const nonNegativeRecordFloatProperty = fields.nonNegativeRecordFloatProperty;

fn wrappedLineCount(state: *Workspace, cache: ?*MeasurementCache, plain: render_paint.Typography, text: []const u8, max_width: f32) usize {
    var total: usize = 0;
    var lines = source.lineIterator(text);
    while (lines.next()) |line_view| {
        const line = line_view.text(text);
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) {
            total += 1;
            continue;
        }

        total += measuredWrappedTextLineCount(cache, state.allocator, trimmed, plain, max_width);
    }
    return total;
}

fn measuredWrappedTextLineCount(cache: ?*MeasurementCache, allocator: std.mem.Allocator, text: []const u8, plain: render_paint.Typography, max_width: f32) usize {
    const measured = measureParagraph(cache, allocator, text, plain.font, plain.font_size, max_width, true, plain.emojiSpacingInPoints(), &.{}) catch return 1;
    return measured.line_count;
}

fn measuredTextDrawExtent(cache: ?*MeasurementCache, allocator: std.mem.Allocator, text: []const u8, plain: render_paint.Typography) f32 {
    const measured = measureParagraph(cache, allocator, text, plain.font, plain.font_size, 0, false, plain.emojiSpacingInPoints(), &.{}) catch return 0;
    return measured.width;
}

fn measureParagraph(cache: ?*MeasurementCache, allocator: std.mem.Allocator, text: []const u8, font: font_model.Face, font_size: f32, width: f32, wrap: bool, emoji_spacing: f32, styles: []const text_measure.ParagraphStyle) !text_measure.ParagraphMeasurement {
    return if (cache) |measurements| measurements.paragraph(text, font, font_size, width, wrap, emoji_spacing, styles) else text_measure.paragraph(allocator, text, font, font_size, width, wrap, emoji_spacing, styles);
}
