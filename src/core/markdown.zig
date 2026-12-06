const std = @import("std");
const fields = @import("fields.zig");
const source = @import("utils").source;

const c = @import("md4c_abi");

const Allocator = std.mem.Allocator;

const markdown_flags = c.MD_DIALECT_GITHUB |
    c.MD_FLAG_LATEXMATHSPANS |
    c.MD_FLAG_TASKLISTS |
    c.MD_FLAG_UNDERLINE |
    c.MD_FLAG_MARK |
    c.MD_FLAG_TABLECOLUMNWIDTHS |
    c.MD_FLAG_NOHTML |
    c.MD_FLAG_NOINDENTEDCODEBLOCKS;

pub const ParseMode = enum {
    none,
    plain,
    @"inline",
    block,
};

pub const RunKind = enum {
    text,
    bold,
    italic,
    code,
    link,
    math,
    display_math,
    icon,
};

pub const Run = struct {
    kind: RunKind,
    text: []const u8,
    source_start: usize = 0,
    source_end: usize = 0,
    strikethrough: bool = false,
    underline: bool = false,
    highlighted: bool = false,
    url: ?[]const u8 = null,
    icon: ?[]const u8 = null,

    pub fn deinit(self: *Run, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.url) |url| allocator.free(url);
        if (self.icon) |icon| allocator.free(icon);
    }
};

pub const Line = struct {
    runs: std.ArrayList(Run) = .empty,

    pub fn deinit(self: *Line, allocator: Allocator) void {
        for (self.runs.items) |*run| run.deinit(allocator);
        self.runs.deinit(allocator);
    }
};

pub const TextLayout = struct {
    lines: std.ArrayList(Line) = .empty,

    pub fn deinit(self: *TextLayout, allocator: Allocator) void {
        for (self.lines.items) |*line| {
            line.deinit(allocator);
        }
        self.lines.deinit(allocator);
    }
};

pub const BlockKind = enum {
    paragraph,
    heading,
    block_quote,
    code_block,
    bullet_list,
    ordered_list,
    table,
};

pub const Paragraph = struct {
    lines: std.ArrayList(Line) = .empty,
};

pub const ListItem = struct {
    blocks: std.ArrayList(*Block) = .empty,
};

pub const ListData = struct {
    start: usize = 1,
    items: std.ArrayList(*ListItem) = .empty,
};

pub const QuoteData = struct {
    blocks: std.ArrayList(*Block) = .empty,
};

pub const Align = enum {
    default,
    left,
    center,
    right,
};

pub const TableCell = struct {
    alignment: Align = .default,
    lines: std.ArrayList(Line) = .empty,
};

pub const TableRow = struct {
    header: bool = false,
    cells: std.ArrayList(*TableCell) = .empty,
};

pub const TableColumnWidth = union(enum) {
    auto,
    fixed: f32,
    fraction: f32,
};

pub const TableData = struct {
    columns: usize = 0,
    column_widths: []const TableColumnWidth = &.{},
    rows: std.ArrayList(*TableRow) = .empty,

    pub fn columnWidth(self: TableData, index: usize) TableColumnWidth {
        return if (index < self.column_widths.len) self.column_widths[index] else .{ .fraction = 1 };
    }
};

pub fn tableColumnCount(table: TableData) usize {
    var columns = table.columns;
    for (table.rows.items) |row| {
        columns = @max(columns, row.cells.items.len);
    }
    return @max(@as(usize, 1), columns);
}

/// Fixed columns keep their sizes. Auto columns fit their contents within a
/// fair share of the remaining space, then fractional columns divide the rest.
pub fn resolveTableColumnWidths(table: TableData, available_width: f32, natural_widths: []const f32, widths: []f32) void {
    std.debug.assert(natural_widths.len == widths.len);
    var remaining: f64 = @max(available_width, 0);
    var fractions: f64 = 0;
    var auto_count: usize = 0;
    for (widths, 0..) |*width, index| switch (table.columnWidth(index)) {
        .fixed => |value| {
            width.* = value;
            remaining -= value;
        },
        .fraction => |value| {
            width.* = 0;
            fractions += value;
        },
        .auto => {
            width.* = -1;
            auto_count += 1;
        },
    };
    remaining = @max(remaining, 0);
    while (auto_count > 0) {
        const share = remaining / @as(f64, @floatFromInt(auto_count));
        var settled: usize = 0;
        for (widths, natural_widths) |*width, natural| {
            if (width.* != -1 or natural > share) continue;
            width.* = @max(natural, 0);
            remaining = @max(remaining - width.*, 0);
            settled += 1;
        }
        if (settled == 0) {
            for (widths) |*width| if (width.* == -1) {
                width.* = @floatCast(share);
            };
            remaining = 0;
            break;
        }
        auto_count -= settled;
    }
    if (fractions > 0) {
        for (widths, 0..) |*width, index| switch (table.columnWidth(index)) {
            .fraction => |value| width.* = @floatCast(remaining * (@as(f64, value) / fractions)),
            else => {},
        };
    }
}

fn parseTableColumnWidth(raw: []const u8) !TableColumnWidth {
    const token = std.mem.trim(u8, raw, " \t");
    if (std.mem.eql(u8, token, "auto")) return .auto;
    if (token.len <= 2) return error.InvalidMarkdownTableColumnWidth;
    const unit = token[token.len - 2 ..];
    if (!std.mem.eql(u8, unit, "pt") and !std.mem.eql(u8, unit, "fr")) return error.InvalidMarkdownTableColumnWidth;
    const number = token[0 .. token.len - 2];
    for (number) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return error.InvalidMarkdownTableColumnWidth;
    const value = std.fmt.parseFloat(f32, number) catch return error.InvalidMarkdownTableColumnWidth;
    if (!std.math.isFinite(value) or value <= 0) return error.InvalidMarkdownTableColumnWidth;
    return if (std.mem.eql(u8, unit, "pt")) .{ .fixed = value } else .{ .fraction = value };
}

pub const CodeLineRange = struct {
    start: usize,
    end: usize,
};

pub const Block = struct {
    kind: BlockKind,
    paragraph: ?Paragraph = null,
    quote: ?QuoteData = null,
    list: ?ListData = null,
    table: ?TableData = null,
    language: ?[]const u8 = null,
    code_line_highlights: []const CodeLineRange = &.{},
    heading_level: ?u8 = null,

    pub fn highlightsCodeLine(self: Block, line_number: usize) bool {
        return containsCodeLine(self.code_line_highlights, line_number);
    }
};

pub const MarkdownDocument = struct {
    arena: std.heap.ArenaAllocator,
    blocks: std.ArrayList(*Block) = .empty,

    pub fn init(backing_allocator: Allocator) MarkdownDocument {
        const arena = std.heap.ArenaAllocator.init(backing_allocator);
        return .{
            .arena = arena,
            .blocks = .empty,
        };
    }

    pub fn allocator(self: *MarkdownDocument) Allocator {
        return self.arena.allocator();
    }

    pub fn deinit(self: *MarkdownDocument) void {
        self.arena.deinit();
    }
};

const ParserState = struct {
    temp_allocator: Allocator,
    doc: *MarkdownDocument,
    containers: std.ArrayList(*std.ArrayList(*Block)),
    lists: std.ArrayList(*ListData),
    current_paragraph: ?*Paragraph = null,
    current_code_block: ?*Block = null,
    current_table: ?*TableData = null,
    current_row: ?*TableRow = null,
    current_cell: ?*TableCell = null,
    current_table_header: bool = false,
    current_line: Line = .{},
    strong_depth: usize = 0,
    italic_depth: usize = 0,
    strikethrough_depth: usize = 0,
    underline_depth: usize = 0,
    highlight_depth: usize = 0,
    code_depth: usize = 0,
    math_depth: usize = 0,
    display_math_depth: usize = 0,
    link_url: ?[]const u8 = null,
    image: ?ImageState = null,
    source: []const u8 = "",
    source_offset: usize = 0,
    failure: ?anyerror = null,

    fn arenaAllocator(self: *ParserState) Allocator {
        return self.doc.allocator();
    }

    fn currentContainer(self: *ParserState) *std.ArrayList(*Block) {
        return self.containers.items[self.containers.items.len - 1];
    }

    fn appendBlock(self: *ParserState, block: *Block) !void {
        try self.currentContainer().append(self.arenaAllocator(), block);
    }

    fn newBlock(self: *ParserState, kind: BlockKind) !*Block {
        const arena = self.arenaAllocator();
        const block = try arena.create(Block);
        block.* = .{ .kind = kind };
        switch (kind) {
            .paragraph, .heading => block.paragraph = .{},
            .block_quote => block.quote = .{},
            .code_block => block.paragraph = .{},
            .bullet_list => block.list = .{ .start = 1 },
            .ordered_list => block.list = .{ .start = 1 },
            .table => block.table = .{},
        }
        return block;
    }

    fn newListItem(self: *ParserState) !*ListItem {
        const arena = self.arenaAllocator();
        const item = try arena.create(ListItem);
        item.* = .{};
        return item;
    }

    fn newTableRow(self: *ParserState, header: bool) !*TableRow {
        const arena = self.arenaAllocator();
        const row = try arena.create(TableRow);
        row.* = .{ .header = header };
        return row;
    }

    fn newTableCell(self: *ParserState, alignment: Align) !*TableCell {
        const arena = self.arenaAllocator();
        const cell = try arena.create(TableCell);
        cell.* = .{ .alignment = alignment };
        return cell;
    }

    fn startParagraph(self: *ParserState) !void {
        if (self.current_paragraph != null) return;
        const block = try self.newBlock(.paragraph);
        try self.appendBlock(block);
        self.current_paragraph = &block.paragraph.?;
        self.current_line = .{};
    }

    fn startHeading(self: *ParserState, level: u8) !void {
        if (self.current_paragraph != null) try self.endParagraph();
        const block = try self.newBlock(.heading);
        block.heading_level = std.math.clamp(level, 1, 6);
        try self.appendBlock(block);
        self.current_paragraph = &block.paragraph.?;
        self.current_line = .{};
    }

    fn ensureParagraph(self: *ParserState) !void {
        if (self.current_paragraph == null) try self.startParagraph();
    }

    fn flushCurrentLine(self: *ParserState, force_empty: bool) !void {
        const paragraph = self.current_paragraph orelse return;
        const has_runs = self.current_line.runs.items.len > 0;
        const should_append = has_runs or force_empty or paragraph.lines.items.len == 0;
        if (!should_append) return;
        try paragraph.lines.append(self.arenaAllocator(), self.current_line);
        self.current_line = .{};
    }

    fn endParagraph(self: *ParserState) !void {
        if (self.current_paragraph == null) return;
        try self.flushCurrentLine(true);
        self.current_paragraph = null;
    }

    fn flushCurrentTableLine(self: *ParserState, force_empty: bool) !void {
        const cell = self.current_cell orelse return;
        const has_runs = self.current_line.runs.items.len > 0;
        const should_append = has_runs or force_empty or cell.lines.items.len == 0;
        if (!should_append) return;
        try cell.lines.append(self.arenaAllocator(), self.current_line);
        self.current_line = .{};
    }

    fn endTableCell(self: *ParserState) !void {
        if (self.current_cell == null) return;
        try self.flushCurrentTableLine(true);
        self.current_cell = null;
    }
};

const ImageState = struct {
    src: []const u8,
};

pub fn parseModeForNode(state: anytype, node: anytype) ParseMode {
    if (node.placement) |placement| {
        if (placement.display == .native and placement.display.native != .text) return .none;
    }
    if (@import("model").nodeTextContentKind(node) == .code) return .none;
    if (fields.read(state.allocator, state, node, "content", &.{"markup"}, .text)) |mode| {
        if (std.meta.stringToEnum(ParseMode, mode)) |parsed| return parsed;
    }
    return .@"inline";
}

pub fn shouldParseInlineNode(state: anytype, node: anytype) bool {
    return parseModeForNode(state, node) != .none;
}

pub fn shouldParseBlocksNode(state: anytype, node: anytype) bool {
    return parseModeForNode(state, node) == .block;
}

pub fn parseMarkdownDocumentForNode(
    allocator: Allocator,
    state: anytype,
    node: anytype,
    content: []const u8,
) !MarkdownDocument {
    if (!shouldParseBlocksNode(state, node)) {
        return MarkdownDocument.init(allocator);
    }
    return parseMarkdownContent(allocator, content);
}

pub fn parseMarkdownContent(
    allocator: Allocator,
    content: []const u8,
) !MarkdownDocument {
    var doc = MarkdownDocument.init(allocator);
    errdefer doc.deinit();

    var state = ParserState{
        .temp_allocator = allocator,
        .doc = &doc,
        .containers = .empty,
        .lists = .empty,
        .source = content,
    };
    defer {
        state.containers.deinit(allocator);
        state.lists.deinit(allocator);
    }

    try state.containers.append(allocator, &doc.blocks);

    var parser = std.mem.zeroes(c.MD_PARSER);
    parser.abi_version = 0;
    parser.flags = markdown_flags;
    parser.enter_block = enterBlock;
    parser.leave_block = leaveBlock;
    parser.enter_span = enterSpan;
    parser.leave_span = leaveSpan;
    parser.text = textCallback;

    const result = c.md_parse(@ptrCast(content.ptr), @intCast(content.len), &parser, &state);
    if (state.link_url) |url| state.arenaAllocator().free(url);
    if (state.failure) |err| return err;
    if (result != 0) return error.MarkdownParseFailed;
    return doc;
}

pub fn parseTextLayoutForNode(
    allocator: Allocator,
    state: anytype,
    node: anytype,
    content: []const u8,
) !TextLayout {
    if (parseModeForNode(state, node) == .plain) return parsePlainTextContent(allocator, content);
    var layout = TextLayout{};
    errdefer layout.deinit(allocator);

    if (!shouldParseInlineNode(state, node)) {
        return layout;
    }

    try parsePlainLines(allocator, &layout, content);
    return layout;
}

pub fn parsePlainTextContent(allocator: Allocator, content: []const u8) !TextLayout {
    var layout = TextLayout{};
    errdefer layout.deinit(allocator);
    var lines = source.lineIterator(content);
    while (lines.next()) |view| {
        try layout.lines.append(allocator, .{});
        const text = try allocator.dupe(u8, view.text(content));
        errdefer allocator.free(text);
        try layout.lines.items[layout.lines.items.len - 1].runs.append(allocator, .{
            .kind = .text,
            .text = text,
            .source_start = view.span.start,
            .source_end = view.span.end,
        });
    }
    return layout;
}

pub fn parseTextLayoutContent(
    allocator: Allocator,
    content: []const u8,
) !TextLayout {
    var layout = TextLayout{};
    errdefer layout.deinit(allocator);
    try parsePlainLines(allocator, &layout, content);
    return layout;
}

pub fn codeBlockPhysicalLineCount(block: *const Block) usize {
    const paragraph = block.paragraph orelse return 1;
    var total: usize = 0;
    for (paragraph.lines.items) |line| {
        if (line.runs.items.len == 0) {
            total += 1;
            continue;
        }

        var newlines: usize = 0;
        var ends_with_newline = false;
        var saw_text = false;
        for (line.runs.items) |run| {
            if (run.text.len == 0) continue;
            saw_text = true;
            for (run.text) |ch| {
                if (ch == '\n') newlines += 1;
            }
            ends_with_newline = run.text[run.text.len - 1] == '\n';
        }
        if (!saw_text) {
            total += 1;
            continue;
        }

        var count = newlines + 1;
        if (ends_with_newline and count > 1) count -= 1;
        total += @max(@as(usize, 1), count);
    }
    return @max(@as(usize, 1), total);
}

fn parseCodeBlockInfo(allocator: Allocator, block: *Block, info: []const u8) !void {
    var annotation = std.mem.trim(u8, info, " \t");
    if (annotation.len == 0) return;
    if (annotation[0] != '{') {
        const language_end = std.mem.indexOfAny(u8, annotation, " \t") orelse annotation.len;
        block.language = annotation[0..language_end];
        annotation = std.mem.trim(u8, annotation[language_end..], " \t");
    }
    // Preserve unrelated fence metadata, as before.
    if (annotation.len == 0 or annotation[0] != '{') return;
    if (annotation[annotation.len - 1] != '}') return error.InvalidMarkdownCodeLineHighlight;
    block.code_line_highlights = try parseCodeLineRanges(allocator, annotation[1 .. annotation.len - 1]);
}

pub fn containsCodeLine(ranges: []const CodeLineRange, number: usize) bool {
    for (ranges) |range| if (number >= range.start and number <= range.end) return true;
    return false;
}

pub fn parseCodeLineRanges(allocator: Allocator, spec: []const u8) ![]const CodeLineRange {
    var ranges = std.ArrayList(CodeLineRange).empty;
    errdefer ranges.deinit(allocator);
    var tokens = std.mem.splitScalar(u8, spec, ',');
    while (tokens.next()) |token| {
        var endpoints = std.mem.splitScalar(u8, token, '-');
        const start = try parseCodeLineNumber(endpoints.next().?);
        const end = if (endpoints.next()) |last| try parseCodeLineNumber(last) else start;
        if (endpoints.next() != null or end < start) return error.InvalidMarkdownCodeLineHighlight;
        try ranges.append(allocator, .{ .start = start, .end = end });
    }
    return ranges.toOwnedSlice(allocator);
}

fn parseCodeLineNumber(raw: []const u8) !usize {
    const token = std.mem.trim(u8, raw, " \t");
    if (token.len == 0) return error.InvalidMarkdownCodeLineHighlight;
    for (token) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidMarkdownCodeLineHighlight;
    const number = std.fmt.parseInt(usize, token, 10) catch return error.InvalidMarkdownCodeLineHighlight;
    if (number == 0) return error.InvalidMarkdownCodeLineHighlight;
    return number;
}

fn validateCodeLineHighlights(block: *const Block) !void {
    if (block.code_line_highlights.len == 0) return;
    var has_content = false;
    for (block.paragraph.?.lines.items) |line| {
        for (line.runs.items) |run| has_content = has_content or run.text.len > 0;
    }
    const line_count = if (has_content) codeBlockPhysicalLineCount(block) else 0;
    for (block.code_line_highlights) |range| {
        if (range.end > line_count) return error.MarkdownCodeLineHighlightOutOfBounds;
    }
}

fn parsePlainLines(allocator: Allocator, layout: *TextLayout, content: []const u8) !void {
    var it = source.lineIterator(content);
    var saw_any = false;
    while (it.next()) |line_view| {
        saw_any = true;
        var line = try parseInlineLineAt(allocator, line_view.text(content), line_view.span.start);
        var line_transferred = false;
        errdefer if (!line_transferred) line.deinit(allocator);
        try layout.lines.append(allocator, line);
        line_transferred = true;
    }
    if (!saw_any) {
        try layout.lines.append(allocator, .{});
    }
}

fn parseInlineLineAt(allocator: Allocator, line_text: []const u8, source_offset: usize) !Line {
    var line = Line{};
    errdefer line.deinit(allocator);
    if (line_text.len == 0) return line;

    var state = InlineParserState{
        .allocator = allocator,
        .runs = &line.runs,
        .source = line_text,
        .source_offset = source_offset,
    };

    var parser = std.mem.zeroes(c.MD_PARSER);
    parser.abi_version = 0;
    parser.flags = markdown_flags;
    parser.enter_block = inlineBlockNoop;
    parser.leave_block = inlineBlockNoop;
    parser.enter_span = inlineEnterSpan;
    parser.leave_span = inlineLeaveSpan;
    parser.text = inlineTextCallback;

    const result = c.md_parse(@ptrCast(line_text.ptr), @intCast(line_text.len), &parser, &state);
    if (state.link_url) |url| allocator.free(url);
    if (state.image) |image| allocator.free(image.src);
    if (state.failure) |err| return err;
    if (result != 0) return error.MarkdownParseFailed;
    return line;
}

const InlineParserState = struct {
    allocator: Allocator,
    runs: *std.ArrayList(Run),
    strong_depth: usize = 0,
    italic_depth: usize = 0,
    strikethrough_depth: usize = 0,
    underline_depth: usize = 0,
    highlight_depth: usize = 0,
    code_depth: usize = 0,
    math_depth: usize = 0,
    display_math_depth: usize = 0,
    link_url: ?[]const u8 = null,
    image: ?ImageState = null,
    source: []const u8 = "",
    source_offset: usize = 0,
    failure: ?anyerror = null,
};

fn callbackFailure(state: anytype, err: anyerror) c_int {
    if (state.failure == null) state.failure = err;
    return 1;
}

fn inlineBlockNoop(
    block_type: c.MD_BLOCKTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    _ = block_type;
    _ = detail;
    _ = userdata;
    return 0;
}

fn enterBlock(
    block_type: c.MD_BLOCKTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    const state = getState(userdata) orelse return 1;
    if (state.current_cell != null and (block_type == c.MD_BLOCK_P or block_type == c.MD_BLOCK_H)) {
        return 0;
    }
    switch (block_type) {
        c.MD_BLOCK_P => state.startParagraph() catch |err| return callbackFailure(state, err),
        c.MD_BLOCK_H => {
            const heading_detail: *const c.MD_BLOCK_H_DETAIL = @ptrCast(@alignCast(detail orelse return 1));
            state.startHeading(@intCast(heading_detail.level)) catch |err| return callbackFailure(state, err);
        },
        c.MD_BLOCK_CODE => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            const block = state.newBlock(.code_block) catch |err| return callbackFailure(state, err);
            if (detail) |ptr| {
                const code_detail: *const c.MD_BLOCK_CODE_DETAIL = @ptrCast(@alignCast(ptr));
                const info = duplicateAttribute(state.arenaAllocator(), code_detail.info) catch |err| return callbackFailure(state, err);
                parseCodeBlockInfo(state.arenaAllocator(), block, info) catch |err| return callbackFailure(state, err);
            }
            state.appendBlock(block) catch |err| return callbackFailure(state, err);
            state.current_paragraph = &block.paragraph.?;
            state.current_code_block = block;
            state.current_line = .{};
        },
        c.MD_BLOCK_QUOTE => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            const block = state.newBlock(.block_quote) catch |err| return callbackFailure(state, err);
            state.appendBlock(block) catch |err| return callbackFailure(state, err);
            state.containers.append(state.temp_allocator, &block.quote.?.blocks) catch |err| return callbackFailure(state, err);
        },
        c.MD_BLOCK_UL => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            const block = state.newBlock(.bullet_list) catch |err| return callbackFailure(state, err);
            state.appendBlock(block) catch |err| return callbackFailure(state, err);
            state.lists.append(state.temp_allocator, &block.list.?) catch |err| return callbackFailure(state, err);
        },
        c.MD_BLOCK_OL => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            const block = state.newBlock(.ordered_list) catch |err| return callbackFailure(state, err);
            if (detail) |ptr| {
                const list_detail: *const c.MD_BLOCK_OL_DETAIL = @ptrCast(@alignCast(ptr));
                block.list.?.start = list_detail.start;
            }
            state.appendBlock(block) catch |err| return callbackFailure(state, err);
            state.lists.append(state.temp_allocator, &block.list.?) catch |err| return callbackFailure(state, err);
        },
        c.MD_BLOCK_LI => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            if (state.lists.items.len == 0) return 1;
            const item = state.newListItem() catch |err| return callbackFailure(state, err);
            const list = state.lists.items[state.lists.items.len - 1];
            list.items.append(state.arenaAllocator(), item) catch |err| return callbackFailure(state, err);
            state.containers.append(state.temp_allocator, &item.blocks) catch |err| return callbackFailure(state, err);
        },
        c.MD_BLOCK_TABLE => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            const block = state.newBlock(.table) catch |err| return callbackFailure(state, err);
            if (detail) |ptr| {
                const table_detail: *const c.MD_BLOCK_TABLE_DETAIL = @ptrCast(@alignCast(ptr));
                block.table.?.columns = @intCast(table_detail.col_count);
                const widths = state.arenaAllocator().alloc(TableColumnWidth, table_detail.col_count) catch |err| return callbackFailure(state, err);
                for (widths, 0..) |*width, index| {
                    const column = table_detail.columns[index];
                    width.* = if (column.width != null)
                        parseTableColumnWidth(column.width[0..column.width_size]) catch |err| return callbackFailure(state, err)
                    else
                        .{ .fraction = 1 };
                }
                block.table.?.column_widths = widths;
            }
            state.appendBlock(block) catch |err| return callbackFailure(state, err);
            state.current_table = &block.table.?;
            state.current_table_header = false;
        },
        c.MD_BLOCK_THEAD => {
            state.current_table_header = true;
        },
        c.MD_BLOCK_TBODY => {
            state.current_table_header = false;
        },
        c.MD_BLOCK_TR => {
            const table = state.current_table orelse return 1;
            const row = state.newTableRow(state.current_table_header) catch |err| return callbackFailure(state, err);
            table.rows.append(state.arenaAllocator(), row) catch |err| return callbackFailure(state, err);
            state.current_row = row;
        },
        c.MD_BLOCK_TH, c.MD_BLOCK_TD => {
            const row = state.current_row orelse return 1;
            const cell = state.newTableCell(tableCellAlign(detail)) catch |err| return callbackFailure(state, err);
            row.cells.append(state.arenaAllocator(), cell) catch |err| return callbackFailure(state, err);
            state.current_cell = cell;
            state.current_line = .{};
        },
        else => {},
    }
    return 0;
}

fn leaveBlock(
    block_type: c.MD_BLOCKTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    _ = detail;
    const state = getState(userdata) orelse return 1;
    if (state.current_cell != null and (block_type == c.MD_BLOCK_P or block_type == c.MD_BLOCK_H)) {
        return 0;
    }
    switch (block_type) {
        c.MD_BLOCK_P, c.MD_BLOCK_H => state.endParagraph() catch |err| return callbackFailure(state, err),
        c.MD_BLOCK_CODE => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            if (state.current_code_block) |block| {
                validateCodeLineHighlights(block) catch |err| return callbackFailure(state, err);
            }
            state.current_code_block = null;
        },
        c.MD_BLOCK_QUOTE => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            if (state.containers.items.len > 1) _ = state.containers.pop();
        },
        c.MD_BLOCK_UL, c.MD_BLOCK_OL => {
            if (state.lists.items.len > 0) _ = state.lists.pop();
        },
        c.MD_BLOCK_LI => {
            state.endParagraph() catch |err| return callbackFailure(state, err);
            if (state.containers.items.len > 1) _ = state.containers.pop();
        },
        c.MD_BLOCK_TH, c.MD_BLOCK_TD => state.endTableCell() catch |err| return callbackFailure(state, err),
        c.MD_BLOCK_TR => {
            state.endTableCell() catch |err| return callbackFailure(state, err);
            state.current_row = null;
        },
        c.MD_BLOCK_THEAD, c.MD_BLOCK_TBODY => {
            state.current_table_header = false;
        },
        c.MD_BLOCK_TABLE => {
            state.current_cell = null;
            state.current_row = null;
            state.current_table = null;
            state.current_table_header = false;
        },
        else => {},
    }
    return 0;
}

fn inlineEnterSpan(
    span_type: c.MD_SPANTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    const state = getInlineState(userdata) orelse return 1;
    handleEnterSpan(InlineParserState, state, span_type, detail) catch |err| return callbackFailure(state, err);
    return 0;
}

fn enterSpan(
    span_type: c.MD_SPANTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    const state = getState(userdata) orelse return 1;
    handleEnterSpan(ParserState, state, span_type, detail) catch |err| return callbackFailure(state, err);
    return 0;
}

fn inlineLeaveSpan(
    span_type: c.MD_SPANTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    _ = detail;
    const state = getInlineState(userdata) orelse return 1;
    handleLeaveSpan(InlineParserState, state, span_type, state.runs) catch |err| return callbackFailure(state, err);
    return 0;
}

fn leaveSpan(
    span_type: c.MD_SPANTYPE,
    detail: ?*anyopaque,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    _ = detail;
    const state = getState(userdata) orelse return 1;
    handleLeaveSpan(ParserState, state, span_type, &state.current_line.runs) catch |err| return callbackFailure(state, err);
    return 0;
}

fn handleEnterSpan(comptime T: type, state: *T, span_type: c.MD_SPANTYPE, detail: ?*anyopaque) !void {
    switch (span_type) {
        c.MD_SPAN_EM => state.italic_depth += 1,
        c.MD_SPAN_STRONG => state.strong_depth += 1,
        c.MD_SPAN_DEL => state.strikethrough_depth += 1,
        c.MD_SPAN_U => state.underline_depth += 1,
        c.MD_SPAN_MARK => state.highlight_depth += 1,
        c.MD_SPAN_CODE => state.code_depth += 1,
        c.MD_SPAN_LATEXMATH => state.math_depth += 1,
        c.MD_SPAN_LATEXMATH_DISPLAY => {
            state.math_depth += 1;
            state.display_math_depth += 1;
        },
        c.MD_SPAN_A => {
            if (detail) |ptr| {
                const link_detail: *const c.MD_SPAN_A_DETAIL = @ptrCast(@alignCast(ptr));
                const duped = try duplicateAttribute(allocatorForState(T, state), link_detail.href);
                state.link_url = duped;
            }
        },
        c.MD_SPAN_IMG => {
            if (detail) |ptr| {
                const image_detail: *const c.MD_SPAN_IMG_DETAIL = @ptrCast(@alignCast(ptr));
                const duped = try duplicateAttribute(allocatorForState(T, state), image_detail.src);
                state.image = .{ .src = duped };
            }
        },
        else => {},
    }
}

fn handleLeaveSpan(comptime T: type, state: *T, span_type: c.MD_SPANTYPE, runs: *std.ArrayList(Run)) !void {
    switch (span_type) {
        c.MD_SPAN_EM => {
            if (state.italic_depth > 0) state.italic_depth -= 1;
        },
        c.MD_SPAN_STRONG => {
            if (state.strong_depth > 0) state.strong_depth -= 1;
        },
        c.MD_SPAN_DEL => {
            if (state.strikethrough_depth > 0) state.strikethrough_depth -= 1;
        },
        c.MD_SPAN_U => {
            if (state.underline_depth > 0) state.underline_depth -= 1;
        },
        c.MD_SPAN_MARK => {
            if (state.highlight_depth > 0) state.highlight_depth -= 1;
        },
        c.MD_SPAN_CODE => {
            if (state.code_depth > 0) state.code_depth -= 1;
        },
        c.MD_SPAN_LATEXMATH => {
            if (state.math_depth > 0) state.math_depth -= 1;
        },
        c.MD_SPAN_LATEXMATH_DISPLAY => {
            if (state.math_depth > 0) state.math_depth -= 1;
            if (state.display_math_depth > 0) state.display_math_depth -= 1;
        },
        c.MD_SPAN_A => {
            if (state.link_url) |url| allocatorForState(T, state).free(url);
            state.link_url = null;
        },
        c.MD_SPAN_IMG => {
            if (state.image) |image| {
                if (std.mem.startsWith(u8, image.src, "fa:") or
                    std.mem.startsWith(u8, image.src, "fab:") or
                    std.mem.startsWith(u8, image.src, "fas:") or
                    std.mem.startsWith(u8, image.src, "far:") or
                    std.mem.startsWith(u8, image.src, "fa-brands:") or
                    std.mem.startsWith(u8, image.src, "fa-solid:") or
                    std.mem.startsWith(u8, image.src, "fa-regular:"))
                {
                    try ensureParagraphForState(T, state);
                    try appendIconRun(T, state, runs, image.src);
                }
                allocatorForState(T, state).free(image.src);
            }
            state.image = null;
        },
        else => {},
    }
}

fn inlineTextCallback(
    text_type: c.MD_TEXTTYPE,
    text_ptr: [*c]const c.MD_CHAR,
    size: c.MD_SIZE,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    const state = getInlineState(userdata) orelse return 1;
    appendTextRun(InlineParserState, state, state.runs, text_type, text_ptr, size) catch |err| return callbackFailure(state, err);
    return 0;
}

fn textCallback(
    text_type: c.MD_TEXTTYPE,
    text_ptr: [*c]const c.MD_CHAR,
    size: c.MD_SIZE,
    userdata: ?*anyopaque,
) callconv(.c) c_int {
    const state = getState(userdata) orelse return 1;
    if (state.current_cell != null) {
        if (text_type == c.MD_TEXT_BR) {
            state.flushCurrentTableLine(false) catch |err| return callbackFailure(state, err);
            return 0;
        }
        appendTextRun(ParserState, state, &state.current_line.runs, text_type, text_ptr, size) catch |err| return callbackFailure(state, err);
        return 0;
    }
    switch (text_type) {
        c.MD_TEXT_BR => {
            state.ensureParagraph() catch |err| return callbackFailure(state, err);
            state.flushCurrentLine(false) catch |err| return callbackFailure(state, err);
            return 0;
        },
        else => {},
    }
    state.ensureParagraph() catch |err| return callbackFailure(state, err);
    appendTextRun(ParserState, state, &state.current_line.runs, text_type, text_ptr, size) catch |err| return callbackFailure(state, err);
    return 0;
}

fn appendTextRun(
    comptime T: type,
    state: *T,
    runs: *std.ArrayList(Run),
    text_type: c.MD_TEXTTYPE,
    text_ptr: [*c]const c.MD_CHAR,
    size: c.MD_SIZE,
) !void {
    if (state.image != null) {
        return;
    }
    const bytes: []const u8 = if (size == 0)
        ""
    else
        @as([*]const u8, @ptrCast(text_ptr))[0..size];
    const kind = activeKind(state, text_type);
    const normalized = switch (text_type) {
        c.MD_TEXT_SOFTBR => if (kind == .display_math) "\n" else " ",
        c.MD_TEXT_BR => "\n",
        else => bytes,
    };

    const alloc = allocatorForState(T, state);
    const text_copy = try alloc.dupe(u8, normalized);
    const source_span = sourceSpanForText(T, state, text_ptr, size);
    var run = Run{
        .kind = kind,
        .text = text_copy,
        .source_start = source_span.start,
        .source_end = source_span.end,
        .strikethrough = state.strikethrough_depth > 0,
        .underline = state.underline_depth > 0,
        .highlighted = state.highlight_depth > 0,
    };
    errdefer run.deinit(alloc);
    if (run.kind == .link and state.link_url != null) {
        run.url = try alloc.dupe(u8, state.link_url.?);
    }
    try runs.append(alloc, run);
}

fn sourceSpanForText(
    comptime T: type,
    state: *T,
    text_ptr: [*c]const c.MD_CHAR,
    size: c.MD_SIZE,
) source.ByteSpan {
    if (state.source.len == 0 or size == 0) {
        return .{ .start = state.source_offset, .end = state.source_offset };
    }
    const base = @intFromPtr(state.source.ptr);
    const ptr = @intFromPtr(@as([*]const u8, @ptrCast(text_ptr)));
    const source_end = base + state.source.len;
    if (ptr < base or ptr > source_end) {
        return .{ .start = state.source_offset, .end = state.source_offset };
    }
    const relative_start = ptr - base;
    const relative_end = @min(relative_start + @as(usize, @intCast(size)), state.source.len);
    return .{
        .start = state.source_offset + relative_start,
        .end = state.source_offset + relative_end,
    };
}

fn appendIconRun(comptime T: type, state: *T, runs: *std.ArrayList(Run), src: []const u8) !void {
    const alloc = allocatorForState(T, state);
    const src_copy = try alloc.dupe(u8, src);
    errdefer alloc.free(src_copy);
    const text_copy = try alloc.dupe(u8, "");
    errdefer alloc.free(text_copy);
    try runs.append(alloc, .{
        .kind = .icon,
        .text = text_copy,
        .icon = src_copy,
        .highlighted = state.highlight_depth > 0,
    });
}

fn ensureParagraphForState(comptime T: type, state: *T) !void {
    if (T == ParserState) {
        if (state.current_cell == null) try state.ensureParagraph();
    }
}

fn allocatorForState(comptime T: type, state: *T) Allocator {
    if (T == ParserState) return state.arenaAllocator();
    return state.allocator;
}

fn activeKind(state: anytype, text_type: c.MD_TEXTTYPE) RunKind {
    if (state.display_math_depth > 0) return .display_math;
    if (text_type == c.MD_TEXT_LATEXMATH or state.math_depth > 0) return .math;
    if (text_type == c.MD_TEXT_CODE or state.code_depth > 0) return .code;
    if (state.strong_depth > 0) return .bold;
    if (state.italic_depth > 0) return .italic;
    if (state.link_url != null) return .link;
    return .text;
}

fn getState(userdata: ?*anyopaque) ?*ParserState {
    const ptr = userdata orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn getInlineState(userdata: ?*anyopaque) ?*InlineParserState {
    const ptr = userdata orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn duplicateAttribute(allocator: Allocator, attr: c.MD_ATTRIBUTE) ![]const u8 {
    if (attr.size == 0) return allocator.dupe(u8, "");
    const bytes: []const u8 = @as([*]const u8, @ptrCast(attr.text))[0..attr.size];
    return allocator.dupe(u8, bytes);
}

fn tableCellAlign(detail: ?*anyopaque) Align {
    const ptr = detail orelse return .default;
    const cell_detail: *const c.MD_BLOCK_TD_DETAIL = @ptrCast(@alignCast(ptr));
    return switch (cell_detail.@"align") {
        c.MD_ALIGN_LEFT => .left,
        c.MD_ALIGN_CENTER => .center,
        c.MD_ALIGN_RIGHT => .right,
        else => .default,
    };
}
