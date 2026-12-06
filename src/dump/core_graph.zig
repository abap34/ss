const std = @import("std");
const core = @import("core");

const utils = @import("utils");
const json = utils.json;
const values = @import("values.zig");

pub fn writeNodesField(allocator: std.mem.Allocator, root: *json.Object, state: *core.DocumentState, layouts: *const core.layout.Document) !void {
    var nodes = try root.arrayField("nodes");
    for (state.graph.nodes.items) |node| {
        if (node.kind == .object and !node.attached) continue;
        try writeNode(allocator, &nodes, state, node, layouts);
    }
    try nodes.end();
}

fn writeNode(allocator: std.mem.Allocator, nodes: *json.Array, state: *core.DocumentState, node: core.Node, layouts: *const core.layout.Document) !void {
    const render = core.render_policy.resolve(state, &node);
    const display_content = core.nodeDisplayContent(&node);
    const content = core.nodeContent(&node);
    const has_display_content = content != null;
    const should_parse_blocks = core.markdown.shouldParseBlocksNode(state, &node) and has_display_content;
    const should_parse_inline = core.markdown.shouldParseInlineNode(state, &node) and has_display_content and !should_parse_blocks;

    var markdown_doc_storage = core.markdown.MarkdownDocument.init(allocator);
    defer markdown_doc_storage.deinit();
    var inline_layout_storage: core.markdown.TextLayout = .{};
    defer if (should_parse_inline) inline_layout_storage.deinit(allocator);
    if (should_parse_blocks) {
        markdown_doc_storage = try core.markdown.parseMarkdownDocumentForNode(
            allocator,
            state,
            &node,
            display_content,
        );
    }
    if (should_parse_inline) {
        inline_layout_storage = try core.markdown.parseTextLayoutForNode(
            allocator,
            state,
            &node,
            display_content,
        );
    }

    var item = try nodes.objectItem();
    try item.intField("id", node.id);
    try item.enumTagField("kind", node.kind);
    try item.stringField("name", node.name);
    try item.boolField("drawn", state.isDrawn(node.id));
    try item.optionalEnumTagField("payload_kind", core.nodePayloadKind(&node));
    try item.optionalStringField("content", content);
    try writePlacement(&item, state, &node);
    if (should_parse_blocks) {
        try writeMarkdownBlocks(&item, "blocks", markdown_doc_storage.blocks.items);
    } else {
        try item.nullField("blocks");
    }
    if (should_parse_inline) {
        try writeInlineLines(&item, "inline_lines", inline_layout_storage.lines.items);
    } else {
        try item.nullField("inline_lines");
    }
    try writeFields(allocator, &item, node.fields.items);
    try item.optionalIntField("page_index", node.page_index);
    try utils.err.writeOriginField(&item, "origin", node.origin);
    const frame = layouts.nodeFrame(node.id) orelse core.Frame{};
    try item.floatField("x", frame.x, "{d:.1}");
    try item.floatField("y", frame.y, "{d:.1}");
    try item.floatField("width", frame.width, "{d:.1}");
    try item.floatField("height", frame.height, "{d:.1}");
    if (layouts.measurementOf(node.id)) |measured| {
        var measurement = try item.objectField("measurement");
        try writeMeasurementBounds(&measurement, "logical_bounds", measured.logicalBounds());
        if (measured.ink_bounds) |ink| {
            try writeMeasurementBounds(&measurement, "ink_bounds", ink);
        } else {
            try measurement.nullField("ink_bounds");
        }
        if (measured.first_baseline) |baseline| {
            try measurement.floatField("first_baseline", baseline, "{d}");
        } else {
            try measurement.nullField("first_baseline");
        }
        if (measured.measured_width) |width| {
            try measurement.floatField("measured_width", width, "{d}");
        } else {
            try measurement.nullField("measured_width");
        }
        try measurement.end();
    }
    try writeRender(&item, render);
    try item.end();
}

fn writePlacement(item: *json.Object, state: *core.DocumentState, node: *const core.Node) !void {
    const placement = node.placement orelse return;
    var out = try item.objectField("placement");
    try values.writeField(&out, "input", placement.value);
    try out.intField("document", state.graph.document_id);
    try out.intField("page", placement.page_id);
    try out.intField("parent", placement.parent_id);
    var children = try out.arrayField("children");
    for (state.childrenOf(node.id) orelse &.{}) |child| try children.intItem(child);
    try children.end();
    if (node.composition_order) |order| {
        var position = try out.objectField("order");
        try position.intField("source_order", order.source_order);
        try position.intField("sequence", order.sequence);
        try position.end();
    }
    var display = try out.objectField("display");
    try display.enumTagField("state", placement.display);
    switch (placement.display) {
        .pending, .running, .group => {},
        .native => |kind| try display.enumTagField("kind", kind),
        .expanded => |expanded| {
            var target = try display.objectField("target");
            try target.stringField("name", expanded.target.name);
            try target.intField("module", expanded.target.module_id);
            try target.optionalIntField("instance", expanded.target.instance_id);
            try target.optionalIntField("declaration_start", expanded.target.declaration_start);
            try target.end();
        },
    }
    try display.end();
    try out.end();
}

fn writeMeasurementBounds(parent: *json.Object, key: []const u8, bounds: core.LayoutBounds) !void {
    var object = try parent.objectField(key);
    try object.floatField("x", bounds.x, "{d}");
    try object.floatField("y", bounds.y, "{d}");
    try object.floatField("width", bounds.width, "{d}");
    try object.floatField("height", bounds.height, "{d}");
    try object.end();
}

fn writeFields(allocator: std.mem.Allocator, object: *json.Object, fields: anytype) !void {
    var out = try object.objectField("fields");
    for (fields) |field| {
        if (field.value == .none) {
            try out.nullField(field.key);
            continue;
        }
        const text = try core.value_text.propertyString(allocator, field.value);
        defer if (core.value_text.propertyStringNeedsFree(field.value)) allocator.free(text);
        try out.stringField(field.key, text);
    }
    try out.end();
}

fn writeInlineLines(object: *json.Object, key: []const u8, lines: []const core.markdown.Line) !void {
    var outer = try object.arrayField(key);
    for (lines) |line| {
        var line_array = try outer.arrayItem();
        for (line.runs.items) |run| {
            var run_item = try line_array.objectItem();
            try run_item.enumTagField("kind", run.kind);
            try run_item.stringField("text", run.text);
            if (run.strikethrough) try run_item.boolField("strikethrough", true);
            if (run.underline) try run_item.boolField("underline", true);
            try run_item.optionalStringField("url", run.url);
            try run_item.optionalStringField("icon", run.icon);
            try run_item.end();
        }
        try line_array.end();
    }
    try outer.end();
}

fn writeMarkdownBlocks(object: *json.Object, key: []const u8, blocks: []const *core.markdown.Block) anyerror!void {
    var outer = try object.arrayField(key);
    for (blocks) |block| {
        try writeMarkdownBlock(&outer, block);
    }
    try outer.end();
}

fn writeMarkdownBlock(blocks: *json.Array, block: *const core.markdown.Block) anyerror!void {
    var item = try blocks.objectItem();
    try item.enumTagField("kind", block.kind);
    switch (block.kind) {
        .paragraph, .heading => {
            if (block.heading_level) |level| try item.intField("level", level);
            try writeInlineLines(&item, "lines", block.paragraph.?.lines.items);
        },
        .code_block => {
            try item.optionalStringField("language", block.language);
            try writeInlineLines(&item, "lines", block.paragraph.?.lines.items);
        },
        .block_quote => try writeMarkdownBlocks(&item, "blocks", block.quote.?.blocks.items),
        .bullet_list, .ordered_list => {
            try item.intField("start", block.list.?.start);
            var items = try item.arrayField("items");
            for (block.list.?.items.items) |list_item| {
                var list_json = try items.objectItem();
                try writeMarkdownBlocks(&list_json, "blocks", list_item.blocks.items);
                try list_json.end();
            }
            try items.end();
        },
        .table => {
            try item.intField("columns", block.table.?.columns);
            var rows = try item.arrayField("rows");
            for (block.table.?.rows.items) |row| {
                var row_json = try rows.objectItem();
                try row_json.boolField("header", row.header);
                var cells = try row_json.arrayField("cells");
                for (row.cells.items) |cell| {
                    var cell_json = try cells.objectItem();
                    try cell_json.enumTagField("align", cell.alignment);
                    try writeInlineLines(&cell_json, "lines", cell.lines.items);
                    try cell_json.end();
                }
                try cells.end();
                try row_json.end();
            }
            try rows.end();
        },
    }
    try item.end();
}

fn writeRender(object: *json.Object, render: core.render_paint.ResolvedRender) !void {
    var render_object = try object.objectField("render");
    try render_object.enumTagField("kind", render.kind());
    try writeOptionalTextPaint(&render_object, if (render.content == .text) &render.content.text else null);
    try writeOptionalLatexPaint(&render_object, if (render.content == .latex) render.content.latex else null);
    try writeOptionalCodePaint(&render_object, if (render.content == .code) &render.content.code else null);
    try writeChromePaint(&render_object, render.chrome);
    try writeRulePaint(&render_object, "underline", render.chrome.bottom_rule);
    try render_object.end();
}

fn writeOptionalTextPaint(object: *json.Object, maybe_text: ?*const core.render_paint.TextPaint) !void {
    const text_spec = maybe_text orelse {
        try object.nullField("text");
        return;
    };

    var text = try object.objectField("text");
    try writeInlineTextPaint(&text, text_spec.*);
    try writeMarkdownQuotePaint(&text, text_spec.markdown.quote);
    var headings = try text.objectField("markdown_headings");
    const names = [_][]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };
    for (names, text_spec.headings) |name, heading| {
        try writeOptionalMarkdownHeadingPaint(&headings, name, text_spec.*, heading);
    }
    try headings.end();
    try text.floatField("markdown_block_gap", text_spec.markdown.block_gap, "{d:.4}");
    try text.floatField("markdown_list_inset", text_spec.markdown.list.inset, "{d:.4}");
    try text.floatField("markdown_list_indent", text_spec.markdown.list.indent, "{d:.4}");
    try text.floatField("markdown_code_font_size", text_spec.code.style.font_size, "{d:.1}");
    try text.floatField("markdown_code_line_height", text_spec.code.style.line_height, "{d:.1}");
    try text.floatField("markdown_code_pad_x", text_spec.code.chrome.pad_x, "{d:.1}");
    try text.floatField("markdown_code_pad_y", text_spec.code.chrome.pad_y, "{d:.1}");
    try writeRulePaint(&text, "markdown_code_bottom_rule", text_spec.code.chrome.bottom_rule);
    try writeFillPaint(&text, "markdown_code_highlight_fill", text_spec.code.style.line_highlight_fill);
    try writeFillPaint(&text, "markdown_code_fill", text_spec.code.chrome.fill);
    try writeStrokePaint(&text, "markdown_code_stroke", text_spec.code.chrome.stroke);
    try text.floatField("markdown_code_radius", text_spec.code.chrome.radius, "{d:.1}");
    inline for (comptime std.meta.tags(core.render_paint.CodeRole)) |role| try writeColor(&text, "markdown_code_" ++ @tagName(role) ++ "_color", text_spec.code.style.colors.get(role));
    inline for (.{ .addition, .deletion, .change }) |role| try writeOptionalColor(&text, "markdown_code_" ++ @tagName(role) ++ "_fill", text_spec.code.style.backgrounds.get(role));
    try text.floatField("markdown_table_cell_pad_x", text_spec.markdown.table.cell_pad_x, "{d:.1}");
    try text.floatField("markdown_table_cell_pad_y", text_spec.markdown.table.cell_pad_y, "{d:.1}");
    try writeStrokePaint(&text, "markdown_table_grid", text_spec.markdown.table.grid);
    try writeFillPaint(&text, "markdown_table_header_fill", text_spec.markdown.table.header_fill);
    try writeFillPaint(&text, "markdown_table_alt_row_fill", text_spec.markdown.table.alt_row_fill);
    try text.boolField("wrap", text_spec.wrap);
    try text.end();
}

fn writeMarkdownQuotePaint(object: *json.Object, quote: core.render_paint.MarkdownQuotePaint) !void {
    var value = try object.objectField("markdown_quote");
    try writeOptionalColor(&value, "color", quote.color);
    try value.floatField("inset", quote.inset, "{d:.1}");
    try value.floatField("pad_x", quote.pad_x, "{d:.1}");
    try value.floatField("pad_y", quote.pad_y, "{d:.1}");
    try writeFillPaint(&value, "fill", quote.fill);
    try writeStrokePaint(&value, "stroke", quote.stroke);
    try value.floatField("radius", quote.radius, "{d:.1}");
    try writeStrokePaint(&value, "bar", quote.bar);
    try value.end();
}

fn writeInlineTextPaint(object: *json.Object, spec: core.render_paint.TextPaint) !void {
    try writeFontFace(object, "font", spec.typography.font);
    try writeFontFace(object, "bold_font", spec.boldFont());
    try writeFontFace(object, "italic_font", spec.italicFont());
    try writeFontFace(object, "code_font", spec.code.style.font);
    try object.floatField("font_size", spec.typography.font_size, "{d:.1}");
    try object.floatField("line_height", spec.typography.line_height, "{d:.1}");
    try object.enumTagField("align", spec.typography.horizontal_align);
    try writeColor(object, "color", spec.typography.color);
    try writeColor(object, "link_color", spec.markdown.emphasis.link_color);
    try writeOptionalColor(object, "markdown_bold_color", spec.markdown.emphasis.bold_color);
    try writeOptionalColor(object, "markdown_inline_code_color", spec.markdown.emphasis.code_color);
    try writeFillPaint(object, "markdown_inline_code_fill", spec.markdown.emphasis.code_fill);
    try writeFillPaint(object, "markdown_highlight_fill", spec.markdown.emphasis.highlight_fill);
    try writeMarkdownUnderlinePaint(object, spec.markdown.emphasis.underline);
    try object.floatField("math_scale", spec.math.scale, "{d:.4}");
    try object.floatField("inline_math_spacing", spec.math.inline_spacing, "{d:.4}");
    try object.floatField("display_math_gap", spec.math.display_gap, "{d:.4}");
    try object.enumTagField("display_math_fit", spec.math.display_fit);
    try object.enumTagField("math_align", spec.math.horizontal_align);
    try object.floatField("emoji_spacing", spec.typography.emoji_spacing, "{d:.4}");
}

fn writeMarkdownUnderlinePaint(object: *json.Object, spec: core.render_paint.MarkdownUnderlinePaint) !void {
    var underline = try object.objectField("markdown_underline");
    try writeOptionalColor(&underline, "color", spec.color);
    try underline.floatField("opacity", spec.opacity, "{d:.4}");
    try underline.optionalFloatField("width", spec.width, "{d:.4}");
    try underline.floatField("offset", spec.offset, "{d:.4}");
    if (spec.dash) |dash| {
        var dash_array = try underline.arrayField("dash");
        try dash_array.floatItem(dash.on, "{d:.4}");
        try dash_array.floatItem(dash.off, "{d:.4}");
        try dash_array.end();
    } else {
        try underline.nullField("dash");
    }
    try underline.end();
}

fn writeOptionalMarkdownHeadingPaint(
    object: *json.Object,
    key: []const u8,
    base: core.render_paint.TextPaint,
    maybe_heading: ?core.render_paint.Typography,
) !void {
    const heading_spec = maybe_heading orelse {
        try object.nullField(key);
        return;
    };

    var heading = try object.objectField(key);
    var effective = base;
    effective.typography = heading_spec;
    try writeInlineTextPaint(&heading, effective);
    try heading.end();
}

fn writeFontFace(object: *json.Object, key: []const u8, face: core.font.Face) !void {
    var font = try object.objectField(key);
    try font.stringField("family", face.family);
    try font.intField("weight", face.weight);
    try font.stringField("style", core.font.styleName(face.style));
    try font.stringField("stretch", core.font.stretchName(face.stretch));
    try font.end();
}

fn writeOptionalLatexPaint(object: *json.Object, maybe_latex: ?core.render_paint.LatexPaint) !void {
    const latex_spec = maybe_latex orelse {
        try object.nullField("latex");
        return;
    };

    var latex = try object.objectField("latex");
    try latex.floatField("min_height", latex_spec.min_height, "{d:.1}");
    try latex.floatField("scale", latex_spec.scale, "{d:.4}");
    try latex.enumTagField("align", latex_spec.horizontal_align);
    try latex.end();
}

fn writeOptionalCodePaint(object: *json.Object, maybe_code: ?*const core.render_paint.CodeBlockPaint) !void {
    const spec = maybe_code orelse return object.nullField("code");
    var code = try object.objectField("code");
    try code.optionalStringField("language", spec.language);
    try code.stringField("highlight_lines", spec.highlight_lines);
    try writeFontFace(&code, "font", spec.style.font);
    try code.floatField("font_size", spec.style.font_size, "{d:.1}");
    try code.floatField("line_height", spec.style.line_height, "{d:.1}");
    try code.boolField("wrap", spec.wrap);
    inline for (comptime std.meta.tags(core.render_paint.CodeRole)) |role| try writeColor(&code, @tagName(role) ++ "_color", spec.style.colors.get(role));
    inline for (.{ .addition, .deletion, .change }) |role| try writeOptionalColor(&code, @tagName(role) ++ "_fill", spec.style.backgrounds.get(role));
    try code.end();
}

fn writeChromePaint(object: *json.Object, chrome_spec: core.render_paint.ChromePaint) !void {
    var chrome = try object.objectField("chrome");
    try writeFillPaint(&chrome, "fill", chrome_spec.fill);
    try writeStrokePaint(&chrome, "stroke", chrome_spec.stroke);
    try chrome.floatField("radius", chrome_spec.radius, "{d:.1}");
    try chrome.floatField("pad_x", chrome_spec.pad_x, "{d:.1}");
    try chrome.floatField("pad_y", chrome_spec.pad_y, "{d:.1}");
    try chrome.end();
}

fn writeRulePaint(object: *json.Object, name: []const u8, rule_spec: core.render_paint.RulePaint) !void {
    var rule = try object.objectField(name);
    try writeStrokePaint(&rule, "stroke", rule_spec.stroke);
    try rule.floatField("offset", rule_spec.offset, "{d:.1}");
    try rule.end();
}

/// A fill that paints nothing is null.
fn writeFillPaint(object: *json.Object, key: []const u8, fill_spec: core.render_paint.VectorFillPaint) !void {
    if (!fill_spec.isVisible()) return object.nullField(key);
    var fill = try object.objectField(key);
    try fill.enumTagField("kind", fill_spec.base);
    switch (fill_spec.base) {
        .none => {
            try fill.nullField("color");
            try fill.nullField("end_color");
        },
        .solid => |color| {
            try writeColor(&fill, "color", color);
            try fill.nullField("end_color");
        },
        .linear => |gradient| {
            try writeColor(&fill, "color", gradient.colors[0]);
            try writeColor(&fill, "end_color", gradient.colors[1]);
        },
        .radial => |radial| {
            try writeColor(&fill, "color", radial.gradient.colors[0]);
            try writeColor(&fill, "end_color", radial.gradient.colors[1]);
        },
    }
    try fill.floatField("opacity", fill_spec.opacity, "{d:.4}");
    try fill.boolField("pattern", fill_spec.pattern != null);
    try fill.end();
}

/// A stroke that draws nothing is null.
fn writeStrokePaint(object: *json.Object, key: []const u8, maybe_stroke: ?core.render_paint.VectorStrokePaint) !void {
    const stroke_spec = maybe_stroke orelse return object.nullField(key);
    var stroke = try object.objectField(key);
    try writeColor(&stroke, "color", stroke_spec.color);
    try stroke.floatField("width", stroke_spec.width, "{d:.4}");
    try stroke.floatField("opacity", stroke_spec.opacity, "{d:.4}");
    try stroke.enumTagField("cap", stroke_spec.cap);
    try stroke.enumTagField("join", stroke_spec.join);
    if (stroke_spec.dash.count > 0) {
        var dash = try stroke.arrayField("dash");
        for (stroke_spec.dash.slice()) |length| try dash.floatItem(length, "{d:.4}");
        try dash.end();
    } else {
        try stroke.nullField("dash");
    }
    try stroke.end();
}

fn writeColor(object: *json.Object, key: []const u8, color: core.render_paint.Color) !void {
    var array = try object.arrayField(key);
    try array.floatItem(color.r, "{d:.4}");
    try array.floatItem(color.g, "{d:.4}");
    try array.floatItem(color.b, "{d:.4}");
    try array.end();
}

fn writeOptionalColor(object: *json.Object, key: []const u8, color: ?core.render_paint.Color) !void {
    if (color) |value| {
        try writeColor(object, key, value);
    } else {
        try object.nullField(key);
    }
}
