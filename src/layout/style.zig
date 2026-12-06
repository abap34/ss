const model = @import("model");
const fields = @import("../core/fields.zig");
const render_policy = @import("../core/render_policy.zig");
const render_paint = @import("../core/render_paint.zig");

const Node = model.Node;
const TextStyle = model.TextStyle;

/// The flow spacing after an object whose style declares no `spacing_after`,
/// such as a shape or a group. Text, code and images declare theirs in
/// `std:internal/style` (`TextStyle`, `CodeStyle` and `ImageStyle`).
pub const fallback_spacing_after: f32 = 24;

pub const TextMetrics = render_paint.TextMetrics;

pub fn styleForNode(state: anytype, node: *const Node) TextStyle {
    const text_metrics = textMetricsForNode(state, node);
    const spacing_after = if (model.nodeTextContentKind(node) == .code)
        fields.nonNegativePathFloatProperty(state, node, "code", &.{"spacing_after"})
    else
        fields.nonNegativePathFloatProperty(state, node, "spacing_after", &.{});
    return .{
        .font_size = text_metrics.font_size,
        .line_height = text_metrics.line_height,
        .spacing_after = spacing_after orelse fallback_spacing_after,
    };
}

pub fn shouldWrapNode(state: anytype, node: *const Node) bool {
    return render_policy.shouldWrapText(state, node);
}

pub fn parseNodeFloatProperty(state: anytype, node: *const Node, key: []const u8) ?f32 {
    return fields.read(state.allocator, state, node, key, &.{}, .number);
}

pub fn textMetricsForNode(state: anytype, node: *const Node) TextMetrics {
    return render_policy.resolveTextMetrics(state, node);
}
