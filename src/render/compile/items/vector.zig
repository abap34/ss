//! Vector paths, markers, rules and the boxes drawn behind objects.
const std = @import("std");
const core = @import("core");
const render_ir = @import("render");
const Allocator = std.mem.Allocator;
const Color = core.render_paint.Color;
const Frame = core.Frame;
const ResolvedRender = core.render_paint.ResolvedRender;
const VectorPathPaint = core.render_paint.VectorPathPaint;
const MarkerPaint = core.render_paint.MarkerPaint;
const items = @import("../items.zig");
const DrawContext = items.DrawContext;
const activeEmitter = items.activeEmitter;
const topOf = items.topOf;
const toTopY = items.toTopY;

pub fn drawVectorPathOp(ctx: *DrawContext, frame: Frame, paint: VectorPathPaint) !void {
    const mapping = PathMapping{
        .xx = frame.width,
        .yx = 0,
        .xy = 0,
        .yy = frame.height,
        .x0 = frame.x,
        .y0 = toTopY(frame.y + frame.height),
        .radius_scale = @min(frame.width, frame.height),
    };
    try drawStyledPath(ctx, paint.path, mapping, paint.fill, paint.stroke);
    const tangents = vectorPathTangents(paint.path, mapping) orelse return;
    if (paint.marker_start) |marker| try drawMarker(ctx, marker, tangents.start, tangents.start_tangent);
    if (paint.marker_end) |marker| try drawMarker(ctx, marker, tangents.end, tangents.end_tangent);
}

const VectorPathTangents = struct {
    start: render_ir.Point,
    start_tangent: render_ir.Point,
    end: render_ir.Point,
    end_tangent: render_ir.Point,
};

fn vectorPathTangents(path: core.Path, mapping: PathMapping) ?VectorPathTangents {
    var current: ?render_ir.Point = null;
    var subpath_start: ?render_ir.Point = null;
    var result: ?VectorPathTangents = null;
    for (path.commands) |command| switch (command) {
        .move_to => |point| {
            current = mapping.point(point);
            subpath_start = current;
        },
        .line_to => |point| {
            const previous = current orelse continue;
            const next = mapping.point(point);
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = next,
                    .end = next,
                    .end_tangent = previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = previous;
                }
            }
            current = next;
        },
        .cubic_to => |cubic| {
            const previous = current orelse continue;
            const control1 = mapping.point(cubic.control1);
            const control2 = mapping.point(cubic.control2);
            const next = mapping.point(cubic.end);
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = if (pointsDiffer(previous, control1)) control1 else next,
                    .end = next,
                    .end_tangent = if (pointsDiffer(control2, next)) control2 else previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = if (pointsDiffer(control2, next)) control2 else previous;
                }
            }
            current = next;
        },
        .close => {
            const previous = current orelse continue;
            const next = subpath_start orelse continue;
            if (pointsDiffer(previous, next)) {
                if (result == null) result = .{
                    .start = previous,
                    .start_tangent = next,
                    .end = next,
                    .end_tangent = previous,
                } else if (result) |*value| {
                    value.end = next;
                    value.end_tangent = previous;
                }
            }
            current = next;
        },
    };
    return result;
}

const PathMapping = struct {
    xx: f64,
    yx: f64,
    xy: f64,
    yy: f64,
    x0: f64,
    y0: f64,
    radius_scale: f64,

    fn point(self: PathMapping, value: core.PathPoint) render_ir.Point {
        return .{
            .x = self.xx * value.x + self.xy * value.y + self.x0,
            .y = self.yx * value.x + self.yy * value.y + self.y0,
        };
    }
};

const identity_path_mapping = PathMapping{
    .xx = 1,
    .yx = 0,
    .xy = 0,
    .yy = 1,
    .x0 = 0,
    .y0 = 0,
    .radius_scale = 1,
};

fn drawStyledPath(
    ctx: *DrawContext,
    path: core.Path,
    mapping: PathMapping,
    fill: core.render_paint.VectorFillPaint,
    stroke_paint: ?core.render_paint.VectorStrokePaint,
) !void {
    var commands = try renderPathCommands(ctx.allocator, path, mapping);
    defer commands.deinit(ctx.allocator);
    if (commands.items.len == 0) return;
    try emitStyledCommands(ctx, commands.items, mapping, fill, stroke_paint);
}

/// Emits page-space path commands with a fill and a stroke. Local-space
/// paints are placed through `mapping`, the map from the unit square of the
/// painted box to the page.
fn emitStyledCommands(
    ctx: *DrawContext,
    commands: []const render_ir.PathCommand,
    mapping: PathMapping,
    fill: core.render_paint.VectorFillPaint,
    stroke_paint: ?core.render_paint.VectorStrokePaint,
) !void {
    var stops: [2]render_ir.GradientStop = undefined;
    const base: render_ir.BaseFillPaint = switch (fill.base) {
        .none => .{ .none = {} },
        .solid => |color| .{ .solid = color },
        inline .linear, .radial => |value, kind| blk: {
            const gradient = if (kind == .linear) value else value.gradient;
            stops = .{ .{ .offset = 0, .color = gradient.colors[0] }, .{ .offset = 1, .color = gradient.colors[1] } };
            const start = paintPoint(gradient.space, mapping, gradient.start);
            const end = paintPoint(gradient.space, mapping, gradient.end);
            break :blk if (kind == .linear)
                .{ .linear = .{ .start = start, .end = end, .stops = &stops, .spread = gradient.spread } }
            else
                .{ .radial = .{
                    .start_center = start,
                    .end_center = end,
                    .start_radius = paintRadius(gradient.space, mapping, value.start_radius),
                    .end_radius = paintRadius(gradient.space, mapping, value.end_radius),
                    .stops = &stops,
                    .spread = gradient.spread,
                } };
        },
    };

    var pattern_commands = std.ArrayList(render_ir.PathCommand).empty;
    defer pattern_commands.deinit(ctx.allocator);
    var pattern_dash_storage: [8]f64 = @splat(0);
    var overlay: ?render_ir.TilePatternPaint = null;
    if (fill.pattern) |pattern| {
        pattern_commands = try renderPathCommands(ctx.allocator, pattern.path, identity_path_mapping);
        overlay = .{
            .commands = pattern_commands.items,
            .cell_width = pattern.cell_width,
            .cell_height = pattern.cell_height,
            .transform = .{
                .xx = pattern.transform.xx,
                .yx = pattern.transform.yx,
                .xy = pattern.transform.xy,
                .yy = pattern.transform.yy,
                .x0 = pattern.transform.x0 + if (pattern.space == .local) mapping.x0 else 0,
                .y0 = pattern.transform.y0 + if (pattern.space == .local) mapping.y0 else 0,
            },
            .fill = pattern.fill,
            .stroke = if (pattern.stroke) |stroke| renderStroke(stroke, &pattern_dash_storage) else null,
        };
    }

    var dash_storage: [8]f64 = @splat(0);
    const stroke = if (stroke_paint) |value| renderStroke(value, &dash_storage) else null;
    try activeEmitter(ctx).vectorPath(ctx.allocator, commands, .{
        .base = base,
        .overlay = overlay,
        .rule = fill.rule,
        .opacity = fill.opacity,
    }, stroke);
}

fn paintPoint(space: core.render_paint.PaintSpace, mapping: PathMapping, point: core.PathPoint) render_ir.Point {
    return if (space == .page) .{ .x = point.x, .y = point.y } else mapping.point(point);
}

fn paintRadius(space: core.render_paint.PaintSpace, mapping: PathMapping, value: f32) f64 {
    return if (space == .page) value else mapping.radius_scale * value;
}

fn drawMarker(ctx: *DrawContext, marker: MarkerPaint, tip: render_ir.Point, tangent: render_ir.Point) !void {
    const dx = tip.x - tangent.x;
    const dy = tip.y - tangent.y;
    const length = std.math.hypot(dx, dy);
    const direction = if (length == 0)
        render_ir.Point{ .x = 1, .y = 0 }
    else
        render_ir.Point{ .x = dx / length, .y = dy / length };
    const perpendicular = render_ir.Point{ .x = -direction.y, .y = direction.x };
    const xx = direction.x * marker.width;
    const yx = direction.y * marker.width;
    const xy = perpendicular.x * marker.height;
    const yy = perpendicular.y * marker.height;
    try drawStyledPath(ctx, marker.path, .{
        .xx = xx,
        .yx = yx,
        .xy = xy,
        .yy = yy,
        .x0 = tip.x - xx - xy * 0.5,
        .y0 = tip.y - yx - yy * 0.5,
        .radius_scale = @min(marker.width, marker.height),
    }, marker.fill, marker.stroke);
}

fn pointsDiffer(left: render_ir.Point, right: render_ir.Point) bool {
    return left.x != right.x or left.y != right.y;
}

fn renderPathCommands(allocator: Allocator, path: core.Path, mapping: PathMapping) !std.ArrayList(render_ir.PathCommand) {
    var result = std.ArrayList(render_ir.PathCommand).empty;
    errdefer result.deinit(allocator);
    for (path.commands) |command| {
        const converted: render_ir.PathCommand = switch (command) {
            .move_to => |point| .{ .move_to = mapping.point(point) },
            .line_to => |point| .{ .line_to = mapping.point(point) },
            .cubic_to => |cubic| .{ .cubic_to = .{
                .control1 = mapping.point(cubic.control1),
                .control2 = mapping.point(cubic.control2),
                .end = mapping.point(cubic.end),
            } },
            .close => .{ .close = {} },
        };
        try result.append(allocator, converted);
    }
    return result;
}

fn renderStroke(paint: core.render_paint.VectorStrokePaint, storage: *[8]f64) render_ir.StrokePaint {
    for (paint.dash.slice(), 0..) |value, index| storage[index] = value;
    return .{
        .color = paint.color,
        .width = paint.width,
        .opacity = paint.opacity,
        .cap = paint.cap,
        .join = paint.join,
        .miter_limit = paint.miter_limit,
        .dash = storage[0..paint.dash.count],
        .dash_offset = paint.dash.offset,
    };
}

pub fn drawObjectChrome(ctx: *DrawContext, frame: Frame, render: ResolvedRender) !void {
    try drawBox(ctx, frame, render.chrome.radius, render.chrome.fill, render.chrome.stroke, .inside);
    try drawBottomRule(ctx, frame, render.chrome.bottom_rule);
}

pub fn drawBottomRule(ctx: *DrawContext, frame: Frame, rule: core.render_paint.RulePaint) !void {
    const stroke = rule.stroke orelse return;
    const y = toTopY(frame.y + rule.offset);
    try strokeSegment(ctx, frame.x, y, frame.x + frame.width, y, stroke);
}

/// Strokes a segment in top-down page coordinates.
pub fn strokeSegment(ctx: *DrawContext, x1: f32, y1: f32, x2: f32, y2: f32, stroke: core.render_paint.VectorStrokePaint) !void {
    const commands = render_ir.path.segment(.{ .x = x1, .y = y1 }, .{ .x = x2, .y = y2 });
    var dash_storage: [8]f64 = @splat(0);
    const paint = renderStroke(stroke, &dash_storage);
    if (ctx.measurement_bounds) |bounds| {
        if (render_ir.path.inkBounds(&commands, paint.outline())) |ink| bounds.include(ink);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).vectorPath(ctx.allocator, &commands, .{}, paint);
}

const BoxStrokePlacement = enum {
    /// The stroke lies inside the box, as for a `BoxStyle`.
    inside,
    /// The stroke is centered on the edges of the box, as for table grids.
    center,
};

/// Paints a box with the shared `Fill` and `Stroke` model as rounded
/// rectangle paths, with local paints spanning the box. An inside stroke is
/// a second path inset by half its width.
pub fn drawBox(
    ctx: *DrawContext,
    frame: Frame,
    radius: f32,
    fill: core.render_paint.VectorFillPaint,
    maybe_stroke: ?core.render_paint.VectorStrokePaint,
    placement: BoxStrokePlacement,
) !void {
    const fill_visible = fill.isVisible();
    const stroke = maybe_stroke orelse {
        if (fill_visible) try drawBoxPath(ctx, frame, radius, fill, null);
        return;
    };
    switch (placement) {
        .center => try drawBoxPath(ctx, frame, radius, if (fill_visible) fill else .{}, stroke),
        .inside => {
            if (fill_visible) try drawBoxPath(ctx, frame, radius, fill, null);
            try drawBoxPath(ctx, insetUniformFrame(frame, stroke.width / 2.0), @max(radius - stroke.width / 2.0, 0), .{}, stroke);
        },
    }
}

fn drawBoxPath(
    ctx: *DrawContext,
    frame: Frame,
    radius: f32,
    fill: core.render_paint.VectorFillPaint,
    stroke: ?core.render_paint.VectorStrokePaint,
) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    try paintRect(ctx, rect, radius, fill, stroke);
}

/// Paints a rounded rectangle in top-down page coordinates as a vector path.
pub fn paintRect(
    ctx: *DrawContext,
    rect: render_ir.Rect,
    radius: f64,
    fill: core.render_paint.VectorFillPaint,
    stroke: ?core.render_paint.VectorStrokePaint,
) !void {
    if (!(rect.width >= 0 and rect.height >= 0)) return;
    // Without an area a fill paints nothing, but a stroke still outlines the
    // degenerate rectangle.
    const has_area = rect.width > 0 and rect.height > 0;
    if (!has_area and stroke == null) return;
    var storage: [10]render_ir.PathCommand = undefined;
    const commands = render_ir.path.roundedRect(&storage, rect, radius);
    if (ctx.measurement_bounds) |bounds| {
        var dash_storage: [8]f64 = @splat(0);
        const outline = if (stroke) |value| renderStroke(value, &dash_storage).outline() else null;
        if (render_ir.path.inkBounds(commands, outline)) |ink| bounds.include(ink);
        if (!ctx.capture_measurement_content) return;
    }
    try emitStyledCommands(ctx, commands, .{
        .xx = rect.width,
        .yx = 0,
        .xy = 0,
        .yy = rect.height,
        .x0 = rect.x,
        .y0 = rect.y,
        .radius_scale = @min(rect.width, rect.height),
    }, if (has_area) fill else .{}, stroke);
}

fn insetUniformFrame(frame: Frame, inset: f32) Frame {
    const x_inset = @min(inset, frame.width / 2.0);
    const y_inset = @min(inset, frame.height / 2.0);
    return .{
        .x = frame.x + x_inset,
        .y = frame.y + y_inset,
        .width = @max(frame.width - x_inset * 2.0, 0),
        .height = @max(frame.height - y_inset * 2.0, 0),
    };
}

pub fn solidFill(color: ?Color) ?core.render_paint.VectorFillPaint {
    return if (color) |value| .solid(value) else null;
}
