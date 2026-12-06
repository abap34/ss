const std = @import("std");
const model = @import("model");
const color_utils = @import("utils").color;
const fields = @import("fields.zig");
const font_model = @import("font.zig");

const Node = model.Node;

const paint = @import("render_paint.zig");
const FALLBACK_TEXT_COLOR = paint.Color{ .r = 0.08, .g = 0.08, .b = 0.08 };
const FALLBACK_LINK_COLOR = paint.Color{ .r = 0.1, .g = 0.25, .b = 0.75 };

pub fn resolve(state: anytype, node: *const Node) paint.ResolvedRender {
    const kind = resolveKind(node);
    return .{
        .content = switch (kind) {
            .text => .{ .text = resolveText(state, node) },
            .code => .{ .code = .{
                .style = resolveCodeStyle(state, node),
                .language = fields.readExplicit(node, "content", &.{"language"}, .text),
                .highlight_lines = fields.readExplicit(node, "content", &.{"highlight_lines"}, .text) orelse "",
                .emoji_spacing = textEmojiSpacing(state, node),
                .wrap = shouldWrapText(state, node),
            } },
            .latex => .{ .latex = resolveLatex(state, node) },
            .raster_asset => .{ .raster_asset = resolveAsset(state, node) },
            .vector_asset => .{ .vector_asset = resolveAsset(state, node) },
            .vector_path => if (resolveVectorPath(node)) |path| .{ .vector_path = path } else .chrome_only,
            .chrome_only => .chrome_only,
        },
        .chrome = if (kind == .code) resolveChrome(state, node, "code", &.{"box"}) else resolveChrome(state, node, "box", &.{}),
    };
}

pub fn resolveKind(node: *const Node) paint.RenderKind {
    if (node.placement) |placement| switch (placement.display) {
        .expanded, .group => return .chrome_only,
        .native => |kind| return switch (kind) {
            .text => if (model.nodeTextContentKind(node) == .code) .code else .text,
            .image => switch (model.nodeImageSourceKind(node) orelse return .chrome_only) {
                .file => .raster_asset,
                .pdf, .icon => .vector_asset,
                .latex => .latex,
            },
            .path_shape => .vector_path,
        },
        .pending, .running => {},
    };
    return .chrome_only;
}

pub fn resolveTextForNode(state: anytype, node: *const Node) ?paint.TextPaint {
    return switch (resolveKind(node)) {
        .text => resolveText(state, node),
        else => null,
    };
}

const heading_keys = [_][]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };

/// The line height of text whose style has none, per point of size.
pub const text_line_height_factor: f32 = 1.3;
/// The line height of code whose style has none, per point of size.
pub const code_line_height_factor: f32 = 1.45;
/// The size of text without a positive `size`, as declared by the default
/// of `std:internal/style::TextStyle.size`.
pub const fallback_text_size: f32 = 24;
/// The size of code without a positive `size`, as declared by the default
/// of `std:internal/style::CodeStyle.size`.
pub const fallback_code_size: f32 = 18;

fn typographyMetrics(state: anytype, node: *const Node) paint.TextMetrics {
    const size = positiveRecordFloatProperty(state, node, "size", &.{}) orelse fallback_text_size;
    return .{ .font_size = size, .line_height = positiveRecordFloatProperty(state, node, "line_height", &.{}) orelse size * text_line_height_factor };
}

/// A heading patch over the text's metrics. A patch that keeps the line
/// height scales the text's line height with the size, as
/// `std:internal/content::heading_style` does for heading objects.
fn headingMetrics(heading: model.Value, base: paint.TextMetrics) paint.TextMetrics {
    const size = positiveNumber(patchNumber(heading, &.{"size"})) orelse base.font_size;
    return .{ .font_size = size, .line_height = positiveNumber(patchNumber(heading, &.{"line_height"})) orelse base.line_height * (size / base.font_size) };
}

fn codeMetrics(state: anytype, node: *const Node) paint.TextMetrics {
    const size = positiveRecordFloatProperty(state, node, "code", &.{"size"}) orelse fallback_code_size;
    return .{ .font_size = size, .line_height = positiveRecordFloatProperty(state, node, "code", &.{"line_height"}) orelse size * code_line_height_factor };
}

fn textEmojiSpacing(state: anytype, node: *const Node) f32 {
    return nonNegativeRecordFloatProperty(state, node, "emoji_spacing", &.{}) orelse 0;
}

pub fn resolveTextMetrics(state: anytype, node: *const Node) paint.TextMetrics {
    if (model.nodeTextContentKind(node) == .code) return codeMetrics(state, node);
    return typographyMetrics(state, node);
}

pub fn shouldWrapText(state: anytype, node: *const Node) bool {
    if (node.placement) |placement| if (placement.display == .native and placement.display.native != .text) return false;
    if (naturalPathSize(node) != null) return false;
    switch (model.nodePayloadKind(node) orelse .text) {
        .image_ref, .pdf_ref => return false,
        else => {},
    }
    const wrap = if (model.nodeTextContentKind(node) == .code)
        fields.read(state.allocator, state, node, "code", &.{"wrap"}, .text)
    else
        fields.read(state.allocator, state, node, "wrap", &.{}, .text);
    if (wrap) |wrap_mode| {
        if (std.mem.eql(u8, wrap_mode, "on")) return true;
        if (std.mem.eql(u8, wrap_mode, "off")) return false;
    }
    return if (node.placement) |placement| placement.display == .native and placement.display.native == .text else false;
}

fn baseTypography(state: anytype, node: *const Node) paint.Typography {
    const text_metrics = typographyMetrics(state, node);
    return .{
        .font = font_model.bodyFont(node),
        .font_size = text_metrics.font_size,
        .line_height = text_metrics.line_height,
        .horizontal_align = parseRecordHorizontalAlign(state, node, "align", &.{}) orelse .left,
        .color = parseRecordColorProperty(state, node, "color", &.{}) orelse FALLBACK_TEXT_COLOR,
        .emoji_spacing = textEmojiSpacing(state, node),
    };
}

pub fn resolveTypography(state: anytype, node: *const Node) paint.Typography {
    if (model.nodeTextContentKind(node) == .code) {
        const metrics = codeMetrics(state, node);
        return .{
            .font = font_model.codeFont(node),
            .font_size = metrics.font_size,
            .line_height = metrics.line_height,
            .color = codePlainColor(state, node),
            .emoji_spacing = textEmojiSpacing(state, node),
        };
    }
    return baseTypography(state, node);
}

fn resolveText(state: anytype, node: *const Node) paint.TextPaint {
    const typography = baseTypography(state, node);
    var base: paint.TextPaint = .{
        .typography = typography,
        .headings = @splat(null),
        .markdown = resolveMarkdown(state, node, typography.font_size),
        .code = .{ .style = resolveCodeStyle(state, node), .chrome = resolveChrome(state, node, "code", &.{"box"}) },
        .math = .{
            .scale = positiveRecordFloatProperty(state, node, "math", &.{"scale"}) orelse 1,
            .inline_spacing = nonNegativeRecordFloatProperty(state, node, "math", &.{"inline_spacing"}) orelse 0,
            .display_gap = nonNegativeRecordFloatProperty(state, node, "math", &.{"display_gap"}) orelse 0.2,
            .display_fit = parseEnum(paint.MathFit, fields.read(state.allocator, state, node, "math", &.{"display_fit"}, .text)) orelse .none,
            .horizontal_align = parseRecordHorizontalAlign(state, node, "math", &.{"align"}) orelse .center,
        },
        .wrap = shouldWrapText(state, node),
    };
    for (heading_keys, 0..) |key, i| {
        base.headings[i] = resolveHeading(node, key, typography);
    }
    return base;
}

/// The typography of a Markdown heading: the text's typography with the
/// patch the style's `headings` give its level, read without applying it.
fn resolveHeading(node: *const Node, key: []const u8, base: paint.Typography) ?paint.Typography {
    const levels = model.nodeField(node, "headings") orelse return null;
    const heading = fields.pathValue(levels, &.{key}) orelse return null;
    if (heading != .record and heading != .patch) return null;
    const metrics = headingMetrics(heading, .{ .font_size = base.font_size, .line_height = base.line_height });
    return .{
        .font = font_model.patchedFont(heading, base.font),
        .font_size = metrics.font_size,
        .line_height = metrics.line_height,
        .horizontal_align = parseEnum(paint.HorizontalAlign, patchText(heading, &.{"align"})) orelse base.horizontal_align,
        .color = parseColor(patchText(heading, &.{"color"}) orelse "") orelse base.color,
        .emoji_spacing = nonNegativeNumber(patchNumber(heading, &.{"emoji_spacing"})) orelse base.emoji_spacing,
    };
}

fn patchNumber(patch: model.Value, path: []const []const u8) ?f32 {
    return fields.readValue(fields.patchPathValue(patch, path) orelse return null, .number);
}

fn patchText(patch: model.Value, path: []const []const u8) ?[]const u8 {
    return fields.readValue(fields.patchPathValue(patch, path) orelse return null, .text);
}

fn positiveNumber(value: ?f32) ?f32 {
    const number = value orelse return null;
    return if (number > 0) number else null;
}

fn resolveMarkdown(state: anytype, node: *const Node, font_size: f32) paint.MarkdownPaint {
    return .{
        .emphasis = .{
            .bold_color = parseRecordColorProperty(state, node, "markdown", &.{ "bold", "color" }),
            .link_color = parseRecordColorProperty(state, node, "markdown", &.{ "link", "color" }) orelse FALLBACK_LINK_COLOR,
            .code_color = parseRecordColorProperty(state, node, "markdown", &.{ "inline_code", "color" }),
            .code_fill = fillProperty(state, node, "markdown", &.{ "inline_code", "fill" }),
            .highlight_fill = fillProperty(state, node, "markdown", &.{"highlight"}),
            .underline = resolveMarkdownUnderline(state, node),
            .bold_weight = font_model.boldWeight(state, node),
            .italic_style = font_model.italicStyle(state, node),
        },
        .table = .{
            .cell_pad_x = nonNegativeRecordFloatProperty(state, node, "markdown", &.{ "table", "cell_padding_x" }) orelse @max(@as(f32, 6.0), font_size * 0.55),
            .cell_pad_y = nonNegativeRecordFloatProperty(state, node, "markdown", &.{ "table", "cell_padding_y" }) orelse @max(@as(f32, 4.0), font_size * 0.32),
            .grid = strokeProperty(state, node, "markdown", &.{ "table", "grid" }),
            .header_fill = fillProperty(state, node, "markdown", &.{ "table", "header_fill" }),
            .alt_row_fill = fillProperty(state, node, "markdown", &.{ "table", "alternate_row_fill" }),
        },
        .quote = resolveMarkdownQuote(state, node),
        .list = .{
            .inset = nonNegativeRecordFloatProperty(state, node, "markdown", &.{ "list", "inset" }) orelse 0,
            .indent = nonNegativeRecordFloatProperty(state, node, "markdown", &.{ "list", "indent" }) orelse 0,
        },
        .block_gap = nonNegativeRecordFloatProperty(state, node, "markdown", &.{"block_gap"}) orelse 0,
    };
}

fn codePlainColor(state: anytype, node: *const Node) paint.Color {
    return parseRecordColorProperty(state, node, "code", &.{ "colors", "plain" }) orelse parseRecordColorProperty(state, node, "color", &.{}) orelse FALLBACK_TEXT_COLOR;
}

fn resolveCodeStyle(state: anytype, node: *const Node) paint.CodeStyle {
    const metrics = codeMetrics(state, node);
    const plain = codePlainColor(state, node);
    var colors: paint.CodeColors = undefined;
    var backgrounds: paint.CodeBackgrounds = .initFill(null);
    inline for (comptime std.meta.tags(paint.CodeRole)) |role| {
        const name = if (role == .type) "type_name" else @tagName(role);
        colors.set(role, if (role == .plain) plain else parseRecordColorProperty(state, node, "code", &.{ "colors", name }) orelse plain);
    }
    inline for (.{ .addition, .deletion, .change }) |role| {
        backgrounds.set(role, parseRecordColorProperty(state, node, "code", &.{ "colors", @tagName(role) ++ "_fill" }));
    }
    return .{
        .font = font_model.codeFont(node),
        .font_size = metrics.font_size,
        .line_height = metrics.line_height,
        .line_highlight_fill = fillProperty(state, node, "code", &.{"line_highlight"}),
        .colors = colors,
        .backgrounds = backgrounds,
    };
}

/// The underline `Rule`. Unlike other strokes, an underline without a color
/// is drawn in the color of its text.
fn resolveMarkdownUnderline(state: anytype, node: *const Node) paint.MarkdownUnderlinePaint {
    const rule = recordProperty(state, node, "markdown", &.{"underline"}) orelse return .{};
    const stroke = recordField(rule, "stroke") orelse return .{ .offset = recordNumber(rule, "offset") orelse 0 };
    var dash = parseDashPattern(recordText(stroke, "dash") orelse "");
    dash.offset = recordNumber(stroke, "dash_offset") orelse 0;
    return .{
        .color = recordColor(stroke, "color"),
        .opacity = normalizedOpacity(recordNumber(stroke, "opacity") orelse 1),
        .width = nonNegativeNumber(recordNumber(stroke, "width")),
        .offset = recordNumber(rule, "offset") orelse 0,
        .dash = dash,
    };
}

fn resolveMarkdownQuote(state: anytype, node: *const Node) paint.MarkdownQuotePaint {
    const box = resolveChrome(state, node, "markdown", &.{ "quote", "box" });
    return .{
        .color = parseRecordColorProperty(state, node, "markdown", &.{ "quote", "color" }),
        .inset = nonNegativeRecordFloatProperty(state, node, "markdown", &.{ "quote", "indent" }) orelse 0,
        .pad_x = box.pad_x,
        .pad_y = box.pad_y,
        .fill = box.fill,
        .stroke = box.stroke,
        .radius = box.radius,
        .bar = strokeProperty(state, node, "markdown", &.{ "quote", "bar" }),
    };
}

pub fn resolveLatex(state: anytype, node: *const Node) paint.LatexPaint {
    return .{
        .min_height = positiveRecordFloatProperty(state, node, "image_source", &.{"min_height"}) orelse paint.default_latex_min_height,
        .scale = positiveRecordFloatProperty(state, node, "image", &.{"scale"}) orelse 1,
        .horizontal_align = parseRecordHorizontalAlign(state, node, "image", &.{"align"}) orelse .center,
    };
}

fn resolveAsset(state: anytype, node: *const Node) paint.AssetPaint {
    return .{
        .format = if (isPdfInput(node)) .pdf else .image,
        .scale = positiveRecordFloatProperty(state, node, "image", &.{"scale"}) orelse 1,
        .tint = parseRecordColorProperty(state, node, "image", &.{"tint"}),
        .pdf_page = resolvedPdfPage(state, node),
        .pdf_box = resolvedPdfPageBox(state, node),
        .horizontal_align = parseRecordHorizontalAlign(state, node, "image", &.{"align"}) orelse .left,
    };
}

fn isPdfInput(node: *const Node) bool {
    return model.nodeImageSourceKind(node) == .pdf;
}

fn resolvedPdfPage(state: anytype, node: *const Node) usize {
    const number = positiveRecordFloatProperty(state, node, "image_source", &.{"pdf_page"}) orelse 1;
    return pdfPageNumber(@floor(number)) orelse 1;
}

pub fn pdfPageNumber(number: f32) ?usize {
    if (!std.math.isFinite(number) or number < 1 or @floor(number) != number) return null;
    const upper_bound = @as(f64, @floatFromInt(std.math.maxInt(usize))) + 1;
    if (@as(f64, number) >= upper_bound) return null;
    return @intFromFloat(number);
}

fn resolvedPdfPageBox(state: anytype, node: *const Node) paint.PdfPageBox {
    const name = fields.read(state.allocator, state, node, "image_source", &.{"pdf_box"}, .text) orelse return .crop;
    return std.meta.stringToEnum(paint.PdfPageBox, name) orelse .crop;
}

pub fn naturalPathSize(node: *const Node) ?paint.VectorPathPaint.Size {
    const placement = node.placement orelse return null;
    if (placement.display != .native or placement.display.native != .path_shape) return null;
    return .{
        .width = @floatCast(placement.value.record.field("width").?.number),
        .height = @floatCast(placement.value.record.field("height").?.number),
    };
}

fn resolveVectorPath(node: *const Node) ?paint.VectorPathPaint {
    const path_value = model.nodeField(node, "path") orelse return null;
    const path = switch (path_value) {
        .path => |value| value,
        else => return null,
    };
    const fill = if (model.nodeField(node, "fill")) |fill_value| switch (fill_value) {
        .record => |record| vectorFillFromRecord(record),
        else => paint.VectorFillPaint{},
    } else paint.VectorFillPaint{};
    const stroke = resolveVectorStroke(node, "stroke");
    return .{
        .path = path,
        .natural_size = naturalPathSize(node),
        .fill = fill,
        .stroke = stroke,
        .marker_start = markerFromNode(node, "start_marker"),
        .marker_end = markerFromNode(node, "end_marker"),
    };
}

fn markerFromNode(node: *const Node, field_name: []const u8) ?paint.MarkerPaint {
    const value = model.nodeField(node, field_name) orelse return null;
    const marker = switch (value) {
        .record => |record| record,
        else => return null,
    };
    return markerFromValue(marker);
}

fn resolveVectorStroke(node: *const Node, key: []const u8) ?paint.VectorStrokePaint {
    const value = model.nodeField(node, key) orelse return null;
    return switch (value) {
        .record => |record| vectorStrokeFromRecord(record),
        else => null,
    };
}

pub fn vectorFillFromRecord(record: model.RecordValue) paint.VectorFillPaint {
    const kind = parseEnum(paint.VectorFillKind, recordText(record, "kind")) orelse .none;
    return .{
        .base = switch (kind) {
            .none => .none,
            .solid => if (recordColor(record, "color")) |color| .{ .solid = color } else .none,
            .linear, .radial => blk: {
                const gradient: paint.Gradient = .{
                    .colors = .{ recordColor(record, "color") orelse break :blk .none, recordColor(record, "end_color") orelse break :blk .none },
                    .start = .{ .x = recordNumber(record, "start_x") orelse 0, .y = recordNumber(record, "start_y") orelse 0 },
                    .end = .{ .x = recordNumber(record, "end_x") orelse 1, .y = recordNumber(record, "end_y") orelse 1 },
                    .spread = parseEnum(paint.GradientSpread, recordText(record, "spread")) orelse .pad,
                    .space = parseEnum(paint.PaintSpace, recordText(record, "space")) orelse .local,
                };
                break :blk if (kind == .linear) .{ .linear = gradient } else .{ .radial = .{
                    .gradient = gradient,
                    .start_radius = recordNumber(record, "start_radius") orelse 0,
                    .end_radius = recordNumber(record, "end_radius") orelse 1,
                } };
            },
        },
        .rule = parseEnum(paint.FillRule, recordText(record, "rule")) orelse .nonzero,
        .opacity = normalizedOpacity(recordNumber(record, "opacity") orelse 1),
        .pattern = resolvePattern(record),
    };
}

fn markerFromValue(marker: model.RecordValue) ?paint.MarkerPaint {
    const path_value = marker.field("path") orelse return null;
    const path = switch (path_value) {
        .path => |path| path,
        else => return null,
    };
    const fill = if (marker.field("fill")) |fill_value| switch (fill_value) {
        .record => |fill_record| vectorFillFromRecord(fill_record),
        else => paint.VectorFillPaint{},
    } else paint.VectorFillPaint{};
    const stroke = if (marker.field("stroke")) |stroke_value| switch (stroke_value) {
        .record => |stroke_record| vectorStrokeFromRecord(stroke_record),
        else => null,
    } else null;
    return .{
        .path = path,
        .width = recordNumber(marker, "width") orelse 10,
        .height = recordNumber(marker, "height") orelse 10,
        .fill = fill,
        .stroke = stroke,
    };
}

fn resolvePattern(fill_record: model.RecordValue) ?paint.PatternPaint {
    const pattern_value = fill_record.field("pattern") orelse return null;
    const pattern = switch (pattern_value) {
        .record => |record| record,
        else => return null,
    };
    const path_value = pattern.field("path") orelse return null;
    const path = switch (path_value) {
        .path => |value| value,
        else => return null,
    };
    const fill = recordColor(pattern, "fill");
    const stroke = if (pattern.field("stroke")) |value| switch (value) {
        .record => |record| vectorStrokeFromRecord(record),
        else => null,
    } else null;
    if (fill == null and stroke == null) return null;
    const rotation = (recordNumber(pattern, "rotation") orelse 0) * std.math.pi / 180;
    const cosine = @cos(rotation);
    const sine = @sin(rotation);
    const xx = recordNumber(pattern, "xx") orelse 1;
    const yx = recordNumber(pattern, "yx") orelse 0;
    const xy = recordNumber(pattern, "xy") orelse 0;
    const yy = recordNumber(pattern, "yy") orelse 1;
    return .{
        .path = path,
        .cell_width = recordNumber(pattern, "cell_width") orelse 8,
        .cell_height = recordNumber(pattern, "cell_height") orelse 8,
        .transform = .{
            .xx = cosine * xx - sine * yx,
            .yx = sine * xx + cosine * yx,
            .xy = cosine * xy - sine * yy,
            .yy = sine * xy + cosine * yy,
            .x0 = recordNumber(pattern, "x0") orelse 0,
            .y0 = recordNumber(pattern, "y0") orelse 0,
        },
        .space = parseEnum(paint.PaintSpace, recordText(pattern, "space")) orelse .local,
        .fill = fill,
        .stroke = stroke,
    };
}

/// A `Stroke` record. A stroke draws nothing, and resolves to no paint,
/// without a color, a positive width or a positive opacity.
pub fn vectorStrokeFromRecord(record: model.RecordValue) ?paint.VectorStrokePaint {
    const color = recordColor(record, "color") orelse return null;
    const width = recordNumber(record, "width") orelse 1.6;
    const opacity = normalizedOpacity(recordNumber(record, "opacity") orelse 1);
    if (width <= 0 or opacity <= 0) return null;
    var dash = parseDashPattern(recordText(record, "dash") orelse "");
    dash.offset = recordNumber(record, "dash_offset") orelse 0;
    return .{
        .color = color,
        .width = width,
        .opacity = opacity,
        .cap = parseEnum(paint.LineCap, recordText(record, "cap")) orelse .butt,
        .join = parseEnum(paint.LineJoin, recordText(record, "join")) orelse .miter,
        .miter_limit = @max(recordNumber(record, "miter_limit") orelse 10, 1),
        .dash = dash,
    };
}

/// A `BoxStyle` record at `path` under the node's `key` field.
fn resolveChrome(state: anytype, node: *const Node, comptime key: []const u8, comptime path: []const []const u8) paint.ChromePaint {
    const box = recordProperty(state, node, key, path) orelse return .{};
    return .{
        .fill = if (recordField(box, "fill")) |fill| vectorFillFromRecord(fill) else .{},
        .stroke = if (recordField(box, "stroke")) |stroke| vectorStrokeFromRecord(stroke) else null,
        .radius = nonNegativeNumber(recordNumber(box, "radius")) orelse 0,
        .pad_x = nonNegativeNumber(recordNumber(box, "padding_x")) orelse 0,
        .pad_y = nonNegativeNumber(recordNumber(box, "padding_y")) orelse 0,
        .bottom_rule = if (recordField(box, "bottom_rule")) |rule| .{
            .stroke = if (recordField(rule, "stroke")) |stroke| vectorStrokeFromRecord(stroke) else null,
            .offset = recordNumber(rule, "offset") orelse 0,
        } else .{},
    };
}

fn fillProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) paint.VectorFillPaint {
    const record = recordProperty(state, node, record_key, path) orelse return .{};
    return vectorFillFromRecord(record);
}

fn strokeProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?paint.VectorStrokePaint {
    const record = recordProperty(state, node, record_key, path) orelse return null;
    return vectorStrokeFromRecord(record);
}

/// The record at `path` under the node's effective `record_key` field.
fn recordProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?model.RecordValue {
    const slot = (fields.get(state.allocator, state, node, record_key) catch return null) orelse return null;
    // Effective field values are borrowed from the node or the settings defaults.
    std.debug.assert(!slot.owned);
    return switch (fields.pathValue(slot.value, path) orelse return null) {
        .record => |record| record,
        else => null,
    };
}

fn recordField(record: model.RecordValue, field_name: []const u8) ?model.RecordValue {
    return switch (record.field(field_name) orelse return null) {
        .record => |value| value,
        else => null,
    };
}

fn nonNegativeNumber(value: ?f32) ?f32 {
    const number = value orelse return null;
    return if (number >= 0) number else null;
}

const recordFloatProperty = fields.recordPathFloatProperty;

const positiveRecordFloatProperty = fields.positivePathFloatProperty;

const nonNegativeRecordFloatProperty = fields.nonNegativePathFloatProperty;

fn normalizedOpacity(value: f32) f32 {
    if (!std.math.isFinite(value)) return 1;
    return std.math.clamp(value, 0, 1);
}

fn parseRecordColorProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?paint.Color {
    const value = fields.read(state.allocator, state, node, record_key, path, .text) orelse return null;
    return parseColor(value);
}

fn parseEnum(comptime T: type, maybe_value: ?[]const u8) ?T {
    const value = maybe_value orelse return null;
    return std.meta.stringToEnum(T, value);
}

fn recordNumber(record: model.RecordValue, field_name: []const u8) ?f32 {
    return fields.readValue(record.field(field_name) orelse return null, .number);
}

fn recordText(record: model.RecordValue, field_name: []const u8) ?[]const u8 {
    const value = record.field(field_name) orelse return null;
    return switch (value) {
        .string => |text| text,
        .enum_case => |case| case.case_name,
        else => null,
    };
}

fn recordColor(record: model.RecordValue, field_name: []const u8) ?paint.Color {
    return parseColor(recordText(record, field_name) orelse return null);
}

fn parseDashPattern(value: []const u8) paint.DashPattern {
    var result = paint.DashPattern{};
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        if (result.count == result.values.len) return .{};
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) return .{};
        const parsed = std.fmt.parseFloat(f32, trimmed) catch return .{};
        if (!std.math.isFinite(parsed) or parsed <= 0) return .{};
        result.values[result.count] = parsed;
        result.count += 1;
    }
    if (result.count % 2 == 1) {
        if (result.count * 2 > result.values.len) return .{};
        const original_count = result.count;
        for (0..original_count) |index| result.values[original_count + index] = result.values[index];
        result.count *= 2;
    }
    return result;
}

fn parseRecordHorizontalAlign(state: anytype, node: *const Node, key: []const u8, path: []const []const u8) ?paint.HorizontalAlign {
    return parseEnum(paint.HorizontalAlign, fields.read(state.allocator, state, node, key, path, .text));
}

const parseColor = color_utils.parse;
