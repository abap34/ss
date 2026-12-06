//! Code blocks: plain and syntax-highlighted lines, line backgrounds and
//! highlighted rows.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const render_ir = @import("render");
const inline_layout = @import("../inline.zig");
const InlineSpan = inline_layout.InlineSpan;
const ParagraphPaint = inline_layout.ParagraphPaint;
const deinitInlineSpans = inline_layout.deinitInlineSpans;
const syntax_highlight = @import("../syntax_highlight.zig");
const highlight_spans = @import("../highlight_spans.zig");
const Color = core.render_paint.Color;
const Frame = core.Frame;
const Defaults = core.layout.Defaults;
const FontFace = core.font.Face;
const CodeBlockPaint = core.render_paint.CodeBlockPaint;
const items = @import("../items.zig");
const vector = @import("vector.zig");
const markdown = @import("markdown.zig");
const DrawContext = items.DrawContext;
const inlineContext = items.inlineContext;
const baselineBlForBox = items.baselineBlForBox;
const baselineTop = items.baselineTop;
const toTopY = items.toTopY;
const paintRect = vector.paintRect;
const solidFill = vector.solidFill;
const drawParagraphWithAlignment = markdown.drawParagraphWithAlignment;
const drawPreparedParagraph = markdown.drawPreparedParagraph;

pub const CodePaint = struct {
    language: ?[]const u8,
    colors: core.render_paint.CodeColors,
    backgrounds: core.render_paint.CodeBackgrounds = .initFill(null),
};

pub fn codeLineBackground(highlighted: *highlight_spans.Cursor, start: usize, end: usize, backgrounds: core.render_paint.CodeBackgrounds) ?Color {
    var position = start;
    while (highlighted.next(position, end)) |segment| {
        if (segment.background_role) |role| {
            if (backgrounds.get(role)) |color| return color;
        }
        position = segment.end;
    }
    return null;
}

pub fn drawCodeTextAtTop(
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

pub fn drawHighlightedCodeLines(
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

pub fn highlightCodeContent(ctx: *DrawContext, language: []const u8, content: []const u8) !syntax_highlight.Result {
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

pub fn layoutCodeBlock(ctx: *DrawContext, frame: Frame, content: []const u8, code: CodeBlockPaint) !f32 {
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

/// A line of code without a highlight language, drawn in the plain color.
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
    var plain = [_]InlineSpan{.{ .text = line, .font = font, .color = code.colors.get(.plain) }};
    return drawCodeSpans(ctx, x, y_top, width, &plain, font, font_size, line_height, emoji_spacing, wrap, background);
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
            // The item itself is the only ink a captured measurement sees.
            const bounds = ctx.measurement_bounds;
            ctx.measurement_bounds = null;
            defer ctx.measurement_bounds = bounds;
            try paintRect(ctx, rect, 0, fill, null);
        }
    }
    const placed = try drawPreparedParagraph(ctx, x, baseline, width, spans, paint, &prepared, .left);
    return @max(baseline - placed.next_baseline, line_height);
}
