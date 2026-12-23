const std = @import("std");
const core = @import("core");

const utils = @import("utils");
const json = utils.json;
const values = @import("values.zig");

pub fn writeNodesField(allocator: std.mem.Allocator, root: *json.Object, state: *core.DocumentState, layouts: *const core.layout.Document) !void {
    var frames = try layouts.objectFrames(allocator);
    defer frames.deinit(allocator);
    var nodes = try root.arrayField("nodes");
    for (state.graph.nodes.items) |node| {
        if (node.kind == .object and !node.attached) continue;
        const page = if (node.kind == .page) layouts.pageById(node.id) else null;
        const solved = frames.get(node.id) orelse &core.layout.ObjectFrame{ .node_id = node.id, .frame = if (page) |value| value.frame else .{} };
        try writeNode(allocator, &nodes, state, node, solved);
    }
    try nodes.end();
}

fn writeNode(allocator: std.mem.Allocator, nodes: *json.Array, state: *core.DocumentState, node: core.Node, solved: *const core.layout.ObjectFrame) !void {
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
    try core.SourceOrigin.writeJsonField(&item, "origin", node.origin);
    const frame = solved.frame;
    try item.floatField("x", frame.x);
    try item.floatField("y", frame.y);
    try item.floatField("width", frame.width);
    try item.floatField("height", frame.height);
    if (solved.measurement) |measured| {
        var measurement = try item.objectField("measurement");
        try writeMeasurementBounds(&measurement, "logical_bounds", measured.logicalBounds(), measured.height);
        if (measured.ink_bounds) |ink| {
            try writeMeasurementBounds(&measurement, "ink_bounds", ink, measured.height);
        } else {
            try measurement.nullField("ink_bounds");
        }
        // The measurement stores the distance below the top edge; the dump
        // gives the baseline's y above the bottom edge, like every other y.
        try measurement.optionalFloatField("first_baseline", if (measured.first_baseline) |baseline| measured.height - baseline else null);
        if (measured.measured_width) |width| {
            try measurement.floatField("measured_width", width);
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

/// Writes measured bounds relative to the bottom-left corner of the measured
/// box, with y increasing upwards. Measurements store them from the top-left
/// corner with y increasing downwards.
fn writeMeasurementBounds(parent: *json.Object, key: []const u8, bounds: core.LayoutBounds, box_height: f32) !void {
    var object = try parent.objectField(key);
    try object.floatField("x", bounds.x);
    try object.floatField("y", box_height - bounds.y - bounds.height);
    try object.floatField("width", bounds.width);
    try object.floatField("height", bounds.height);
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

/// The resolved paint of a placement. Its members mirror the language's
/// style records: `text` the `TextStyle` (with `code` the `CodeStyle` of
/// fenced code), `code` the `CodeStyle` of a code block, and `box` the
/// `BoxStyle` behind the content.
fn writeRender(object: *json.Object, render: core.render_paint.ResolvedRender) !void {
    var render_object = try object.objectField("render");
    const kind = render.kind();
    try render_object.stringField("kind", if (kind == .chrome_only) "box" else @tagName(kind));
    try writeOptionalTextPaint(&render_object, if (render.content == .text) &render.content.text else null);
    try writeOptionalLatexPaint(&render_object, if (render.content == .latex) render.content.latex else null);
    try writeOptionalCodePaint(&render_object, if (render.content == .code) &render.content.code else null);
    try writeBoxPaint(&render_object, "box", render.chrome, true);
    try render_object.end();
}

fn writeOptionalTextPaint(object: *json.Object, maybe_text: ?*const core.render_paint.TextPaint) !void {
    const text_spec = maybe_text orelse {
        try object.nullField("text");
        return;
    };

    var text = try object.objectField("text");
    try writeTypography(&text, text_spec.typography);
    try text.boolField("wrap", text_spec.wrap);
    var headings = try text.objectField("headings");
    const names = [_][]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };
    for (names, text_spec.headings) |name, heading| {
        if (heading) |typography| {
            var level = try headings.objectField(name);
            try writeTypography(&level, typography);
            try level.end();
        } else {
            try headings.nullField(name);
        }
    }
    try headings.end();
    try writeMarkdownPaint(&text, text_spec.markdown);
    try writeMathPaint(&text, text_spec.math);
    var code = try text.objectField("code");
    try writeCodeStyle(&code, text_spec.code.style);
    try writeFillPaint(&code, "line_highlight", text_spec.code.style.line_highlight_fill);
    try writeBoxPaint(&code, "box", text_spec.code.chrome, true);
    try code.end();
    try text.end();
}

/// The members of a `TextStyle` that a heading level may change.
fn writeTypography(object: *json.Object, typography: core.render_paint.Typography) !void {
    try writeFontFace(object, "font", typography.font);
    try object.floatField("size", typography.font_size);
    try object.floatField("line_height", typography.line_height);
    try writeColor(object, "color", typography.color);
    try object.enumTagField("align", typography.horizontal_align);
    try object.floatField("emoji_spacing", typography.emoji_spacing);
}

fn writeMarkdownPaint(object: *json.Object, markdown: core.render_paint.MarkdownPaint) !void {
    var value = try object.objectField("markdown");
    const emphasis = markdown.emphasis;
    var bold = try value.objectField("bold");
    try bold.intField("weight", emphasis.bold_weight);
    try writeOptionalColor(&bold, "color", emphasis.bold_color);
    try bold.end();
    var italic = try value.objectField("italic");
    try italic.stringField("style", core.font.styleName(emphasis.italic_style));
    try italic.end();
    var link = try value.objectField("link");
    try writeColor(&link, "color", emphasis.link_color);
    try link.end();
    var inline_code = try value.objectField("inline_code");
    try writeOptionalColor(&inline_code, "color", emphasis.code_color);
    try writeFillPaint(&inline_code, "fill", emphasis.code_fill);
    try inline_code.end();
    try writeFillPaint(&value, "highlight", emphasis.highlight_fill);
    try writeMarkdownUnderlinePaint(&value, emphasis.underline);
    try value.floatField("block_gap", markdown.block_gap);
    try writeMarkdownQuotePaint(&value, markdown.quote);
    var list = try value.objectField("list");
    try list.floatField("inset", markdown.list.inset);
    try list.floatField("indent", markdown.list.indent);
    try list.end();
    var table = try value.objectField("table");
    try table.floatField("cell_padding_x", markdown.table.cell_pad_x);
    try table.floatField("cell_padding_y", markdown.table.cell_pad_y);
    try writeStrokePaint(&table, "grid", markdown.table.grid);
    try writeFillPaint(&table, "header_fill", markdown.table.header_fill);
    try writeFillPaint(&table, "alternate_row_fill", markdown.table.alt_row_fill);
    try table.end();
    try value.end();
}

fn writeMarkdownQuotePaint(object: *json.Object, quote: core.render_paint.MarkdownQuotePaint) !void {
    var value = try object.objectField("quote");
    try writeOptionalColor(&value, "color", quote.color);
    try value.floatField("indent", quote.inset);
    try writeBoxPaint(&value, "box", .{
        .fill = quote.fill,
        .stroke = quote.stroke,
        .radius = quote.radius,
        .pad_x = quote.pad_x,
        .pad_y = quote.pad_y,
    }, false);
    try writeStrokePaint(&value, "bar", quote.bar);
    try value.end();
}

/// A `Rule` whose stroke may leave its color and width to the text.
fn writeMarkdownUnderlinePaint(object: *json.Object, spec: core.render_paint.MarkdownUnderlinePaint) !void {
    var underline = try object.objectField("underline");
    var stroke = try underline.objectField("stroke");
    try writeOptionalColor(&stroke, "color", spec.color);
    try stroke.optionalFloatField("width", spec.width);
    try stroke.floatField("opacity", spec.opacity);
    if (spec.dash.count > 0) {
        var dash_array = try stroke.arrayField("dash");
        for (spec.dash.slice()) |length| try dash_array.floatItem(length);
        try dash_array.end();
    } else {
        try stroke.nullField("dash");
    }
    try stroke.end();
    try underline.floatField("offset", spec.offset);
    try underline.end();
}

fn writeMathPaint(object: *json.Object, math: core.render_paint.MathPaint) !void {
    var value = try object.objectField("math");
    try value.floatField("scale", math.scale);
    try value.floatField("inline_spacing", math.inline_spacing);
    try value.floatField("display_gap", math.display_gap);
    try value.enumTagField("display_fit", math.display_fit);
    try value.enumTagField("align", math.horizontal_align);
    try value.end();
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
    try latex.floatField("min_height", latex_spec.min_height);
    try latex.floatField("scale", latex_spec.scale);
    try latex.enumTagField("align", latex_spec.horizontal_align);
    try latex.end();
}

fn writeOptionalCodePaint(object: *json.Object, maybe_code: ?*const core.render_paint.CodeBlockPaint) !void {
    const spec = maybe_code orelse return object.nullField("code");
    var code = try object.objectField("code");
    try code.optionalStringField("language", spec.language);
    try code.stringField("highlight_lines", spec.highlight_lines);
    try writeCodeStyle(&code, spec.style);
    try writeFillPaint(&code, "line_highlight", spec.style.line_highlight_fill);
    try code.boolField("wrap", spec.wrap);
    try code.end();
}

/// The font, size and `SyntaxColors` of a `CodeStyle`.
fn writeCodeStyle(object: *json.Object, style: core.render_paint.CodeStyle) !void {
    try writeFontFace(object, "font", style.font);
    try object.floatField("size", style.font_size);
    try object.floatField("line_height", style.line_height);
    var colors = try object.objectField("colors");
    inline for (comptime std.meta.tags(core.render_paint.CodeRole)) |role| try writeColor(&colors, syntaxColorName(role), style.colors.get(role));
    inline for (.{ .addition, .deletion, .change }) |role| try writeOptionalColor(&colors, @tagName(role) ++ "_fill", style.backgrounds.get(role));
    try colors.end();
}

/// The `SyntaxColors` member of a highlight role.
fn syntaxColorName(comptime role: core.render_paint.CodeRole) []const u8 {
    return if (role == .type) "type_name" else @tagName(role);
}

fn writeBoxPaint(object: *json.Object, key: []const u8, box_spec: core.render_paint.ChromePaint, bottom_rule: bool) !void {
    var box = try object.objectField(key);
    try writeFillPaint(&box, "fill", box_spec.fill);
    try writeStrokePaint(&box, "stroke", box_spec.stroke);
    try box.floatField("radius", box_spec.radius);
    try box.floatField("padding_x", box_spec.pad_x);
    try box.floatField("padding_y", box_spec.pad_y);
    if (bottom_rule) try writeRulePaint(&box, "bottom_rule", box_spec.bottom_rule);
    try box.end();
}

fn writeRulePaint(object: *json.Object, name: []const u8, rule_spec: core.render_paint.RulePaint) !void {
    var rule = try object.objectField(name);
    try writeStrokePaint(&rule, "stroke", rule_spec.stroke);
    try rule.floatField("offset", rule_spec.offset);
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
    try fill.floatField("opacity", fill_spec.opacity);
    try fill.boolField("pattern", fill_spec.pattern != null);
    try fill.end();
}

/// A stroke that draws nothing is null.
fn writeStrokePaint(object: *json.Object, key: []const u8, maybe_stroke: ?core.render_paint.VectorStrokePaint) !void {
    const stroke_spec = maybe_stroke orelse return object.nullField(key);
    var stroke = try object.objectField(key);
    try writeColor(&stroke, "color", stroke_spec.color);
    try stroke.floatField("width", stroke_spec.width);
    try stroke.floatField("opacity", stroke_spec.opacity);
    try stroke.enumTagField("cap", stroke_spec.cap);
    try stroke.enumTagField("join", stroke_spec.join);
    if (stroke_spec.dash.count > 0) {
        var dash = try stroke.arrayField("dash");
        for (stroke_spec.dash.slice()) |length| try dash.floatItem(length);
        try dash.end();
    } else {
        try stroke.nullField("dash");
    }
    try stroke.end();
}

fn writeColor(object: *json.Object, key: []const u8, color: core.render_paint.Color) !void {
    var array = try object.arrayField(key);
    try array.floatItem(color.r);
    try array.floatItem(color.g);
    try array.floatItem(color.b);
    try array.end();
}

fn writeOptionalColor(object: *json.Object, key: []const u8, color: ?core.render_paint.Color) !void {
    if (color) |value| {
        try writeColor(object, key, value);
    } else {
        try object.nullField(key);
    }
}
