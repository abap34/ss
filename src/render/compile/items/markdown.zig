//! Text objects: Markdown blocks, lists, quotes and tables, and the
//! paragraphs and display math they lay out.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const render_ir = @import("render");
const render_text = @import("render_text");
const artifacts = @import("../artifacts.zig");
const inline_layout = @import("../inline.zig");
const table_layout = @import("../table.zig");
const InlineSpan = inline_layout.InlineSpan;
const ParagraphPaint = inline_layout.ParagraphPaint;
const PreparedParagraph = inline_layout.PreparedParagraph;
const paragraphPaint = inline_layout.paragraphPaint;
const deinitInlineSpans = inline_layout.deinitInlineSpans;
const displayMathSource = inline_layout.displayMathSource;
const displayMathBlockSize = inline_layout.displayMathBlockSize;
const spanDecoration = inline_layout.spanDecoration;
const lineContainsDisplayMath = inline_layout.lineContainsDisplayMath;
const syntax_highlight = @import("../syntax_highlight.zig");
const highlight_spans = @import("../highlight_spans.zig");
const Allocator = std.mem.Allocator;
const Frame = core.Frame;
const Defaults = core.layout.Defaults;
const HorizontalAlign = core.render_paint.HorizontalAlign;
const content_placement = core.placement;
const TextPaint = core.render_paint.TextPaint;
const MarkdownDocument = core.markdown.MarkdownDocument;
const Line = core.markdown.Line;
const Block = core.markdown.Block;
const Run = core.markdown.Run;
const items = @import("../items.zig");
const measuring = @import("measurement.zig");
const vector = @import("vector.zig");
const code_blocks = @import("code.zig");
const assets = @import("assets.zig");
const DrawContext = items.DrawContext;
const inlineContext = items.inlineContext;
const artifactContext = items.artifactContext;
const activeEmitter = items.activeEmitter;
const ObjectCommand = items.ObjectCommand;
const drawRawText = items.drawRawText;
const isInternalLink = items.isInternalLink;
const measureText = items.measureText;
const lineBaselineFromTop = items.lineBaselineFromTop;
const baselineBlForBox = items.baselineBlForBox;
const baselineTop = items.baselineTop;
const topOf = items.topOf;
const toTopY = items.toTopY;
const MeasurementScope = measuring.MeasurementScope;
const drawBottomRule = vector.drawBottomRule;
const strokeSegment = vector.strokeSegment;
const drawBox = vector.drawBox;
const paintRect = vector.paintRect;
const solidFill = vector.solidFill;
const CodePaint = code_blocks.CodePaint;
const codeLineBackground = code_blocks.codeLineBackground;
const drawCodeTextAtTop = code_blocks.drawCodeTextAtTop;
const drawHighlightedCodeLines = code_blocks.drawHighlightedCodeLines;
const highlightCodeContent = code_blocks.highlightCodeContent;
const drawSvgFrameTinted = assets.drawSvgFrameTinted;
const placeLatexPdf = assets.placeLatexPdf;

pub fn drawTextCommand(ctx: *DrawContext, command: *const ObjectCommand, frame: Frame, text: TextPaint) !void {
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
pub fn drawMarkdownBlocksAtTop(ctx: *DrawContext, frame: Frame, top_bl: f32, blocks: []const *Block, text: TextPaint, list_depth: usize) anyerror!f32 {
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

pub fn markdownFirstBlockText(text: TextPaint, blocks: []const *Block) TextPaint {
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
                const frame = Frame{ .x = content_placement.alignedX(x, width, math.size.width, alignment), .y = top_bl - segment.top - math.size.height, .width = math.size.width, .height = math.size.height };
                try placeLatexPdf(ctx, frame, math.asset.path, math.asset.page_index);
            },
        }
    }
}

pub fn drawInlineLines(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, lines: []const Line, text: TextPaint, wrap: bool) !f32 {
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

pub fn markdownBlocksConstrainedLogicalWidth(ctx: *DrawContext, blocks: []const *Block, text: TextPaint, list_depth: usize, width: f32) anyerror!f32 {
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

pub fn inlineLinesConstrainedLogicalWidth(ctx: *DrawContext, lines: []const Line, text: TextPaint, width: f32, wrap: bool) !f32 {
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
        .x = content_placement.alignedX(x, width, draw_width, horizontal_align),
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

pub fn drawParagraphWithAlignment(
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

pub fn drawPreparedParagraph(ctx: *DrawContext, x: f32, baseline_bl: f32, width: f32, spans: []InlineSpan, paint: ParagraphPaint, prepared: *const PreparedParagraph, horizontal_align: HorizontalAlign) !ParagraphPlacement {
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
            const line_x = content_placement.alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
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
                const line_x = content_placement.alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
                try drawParagraphBackground(ctx, .{ .x = line_x + position.x, .y = top_y + line.logical_bounds.y, .width = span.width, .height = line.logical_bounds.height }, fill);
            }
        }
    }
    for (layout.native.lines[0..layout.native.line_count]) |line| {
        try std.Io.checkCancel(ctx.io);
        const line_x = content_placement.alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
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
            const line_x = content_placement.alignedX(x, width, @floatCast(line.logical_bounds.width), horizontal_align);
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
    try paintRect(ctx, rect, 0, fill, null);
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

fn listMarker(allocator: Allocator, kind: core.markdown.BlockKind, depth: usize, ordinal: usize) ![]const u8 {
    if (kind == .ordered_list) return std.fmt.allocPrint(allocator, "{d}.", .{ordinal});
    return allocator.dupe(u8, if (depth == 0) "•" else "◦");
}
