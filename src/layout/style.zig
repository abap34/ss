const model = @import("model");
const fields = @import("../core/fields.zig");
const render_policy = @import("../core/render_policy.zig");
const render_paint = @import("../core/render_paint.zig");

const Node = model.Node;
const TextStyle = model.TextStyle;

const DEFAULT_TEXT_STYLE = TextStyle{
    .font_size = 20,
    .line_height = 28,
    .spacing_after = 24,
};

pub const TextMetrics = render_paint.TextMetrics;

pub fn styleForNode(state: anytype, node: *const Node) TextStyle {
    return overrideTextStyleFromProperties(state, node, DEFAULT_TEXT_STYLE);
}

pub fn shouldWrapNode(state: anytype, node: *const Node) bool {
    return render_policy.shouldWrapText(state, node);
}

pub fn parseNodeFloatProperty(state: anytype, node: *const Node, key: []const u8) ?f32 {
    return fields.read(state.allocator, state, node, key, &.{}, .number);
}

fn overrideTextStyleFromProperties(state: anytype, node: *const Node, base: TextStyle) TextStyle {
    var style = base;
    const text_metrics = textMetricsForNode(state, node);
    style.font_size = text_metrics.font_size;
    style.line_height = text_metrics.line_height;
    const spacing_after = if (model.nodeTextContentKind(node) == .code)
        fields.nonNegativePathFloatProperty(state, node, "code", &.{"spacing_after"})
    else
        fields.nonNegativePathFloatProperty(state, node, "spacing_after", &.{});
    if (spacing_after) |value| style.spacing_after = value;
    return style;
}

pub fn textMetricsForNode(state: anytype, node: *const Node) TextMetrics {
    return render_policy.resolveTextMetrics(state, node);
}
