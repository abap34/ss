//! Vector path geometry: the path commands, the commands for segments and
//! rounded rectangles, and the bounds of the ink a filled or stroked path
//! covers. Every drawn shape of the render IR is a path, so PDF and HTML
//! outline it from the same commands.
const std = @import("std");
const core = @import("core");
const geometry = @import("geometry.zig");

const Point = geometry.Point;
const Rect = geometry.Rect;
const LineCap = core.render_paint.LineCap;
const LineJoin = core.render_paint.LineJoin;

pub const Command = union(enum) {
    move_to: Point,
    line_to: Point,
    cubic_to: struct {
        control1: Point,
        control2: Point,
        end: Point,
    },
    close: void,
};

/// The control point distance, as a fraction of the radius, of the cubic
/// Bézier that approximates a quarter circle.
const quarter_circle_handle = 0.5522847498;

/// The straight segment from `start` to `end`.
pub fn segment(start: Point, end: Point) [2]Command {
    return .{ .{ .move_to = start }, .{ .line_to = end } };
}

/// A closed rectangle in `storage`, with quarter-circle corners of `radius`
/// clamped to half the shorter side. Without a radius the rectangle is four
/// mitered corners.
pub fn roundedRect(storage: *[10]Command, rect: Rect, radius: f64) []const Command {
    const left = rect.x;
    const top = rect.y;
    const right = rect.x + rect.width;
    const bottom = rect.y + rect.height;
    const r = @min(@max(radius, 0), @min(rect.width, rect.height) / 2);
    if (!(r > 0)) {
        storage[0..5].* = .{
            .{ .move_to = .{ .x = left, .y = top } },
            .{ .line_to = .{ .x = right, .y = top } },
            .{ .line_to = .{ .x = right, .y = bottom } },
            .{ .line_to = .{ .x = left, .y = bottom } },
            .{ .close = {} },
        };
        return storage[0..5];
    }
    const k = r * quarter_circle_handle;
    storage.* = .{
        .{ .move_to = .{ .x = left + r, .y = top } },
        .{ .line_to = .{ .x = right - r, .y = top } },
        .{ .cubic_to = .{ .control1 = .{ .x = right - r + k, .y = top }, .control2 = .{ .x = right, .y = top + r - k }, .end = .{ .x = right, .y = top + r } } },
        .{ .line_to = .{ .x = right, .y = bottom - r } },
        .{ .cubic_to = .{ .control1 = .{ .x = right, .y = bottom - r + k }, .control2 = .{ .x = right - r + k, .y = bottom }, .end = .{ .x = right - r, .y = bottom } } },
        .{ .line_to = .{ .x = left + r, .y = bottom } },
        .{ .cubic_to = .{ .control1 = .{ .x = left + r - k, .y = bottom }, .control2 = .{ .x = left, .y = bottom - r + k }, .end = .{ .x = left, .y = bottom - r } } },
        .{ .line_to = .{ .x = left, .y = top + r } },
        .{ .cubic_to = .{ .control1 = .{ .x = left, .y = top + r - k }, .control2 = .{ .x = left + r - k, .y = top }, .end = .{ .x = left + r, .y = top } } },
        .{ .close = {} },
    };
    return storage[0..];
}

/// The shape of a stroke, as far as it decides where the stroke's ink lies.
pub const Outline = struct {
    width: f64,
    cap: LineCap = .butt,
    join: LineJoin = .miter,
    miter_limit: f64 = 10,
    dashed: bool = false,
};

/// The bounds of the path's points and curves; null without commands.
pub fn bounds(commands: []const Command) ?Rect {
    var box = Box{};
    var current: ?Point = null;
    var subpath_start: ?Point = null;
    for (commands) |command| switch (command) {
        .move_to => |point| {
            box.include(point);
            current = point;
            subpath_start = point;
        },
        .line_to => |point| {
            box.include(point);
            if (current) |value| box.include(value);
            current = point;
        },
        .cubic_to => |cubic| {
            if (current) |start| box.includeCubic(start, cubic.control1, cubic.control2, cubic.end);
            current = cubic.end;
        },
        .close => {
            if (subpath_start) |point| box.include(point);
            current = subpath_start;
        },
    };
    return box.rect();
}

/// The bounds of the ink a path paints: its own bounds, which a fill stays
/// inside, and with `outline` the stroke's sides, joins and caps. Straight
/// sides, joins and caps are bounded exactly; a curve is bounded by its
/// bounds grown by half the stroke width; a dash may end anywhere, so a
/// dashed stroke's caps are bounded along every segment.
pub fn inkBounds(commands: []const Command, outline: ?Outline) ?Rect {
    var box = Box{};
    box.includeRect(bounds(commands) orelse return null);
    const stroke = outline orelse return box.rect();
    const half_width = @max(stroke.width / 2, 0);
    if (!(half_width > 0)) return box.rect();
    var tracer = StrokeTracer{ .box = &box, .stroke = stroke, .half_width = half_width };
    for (commands) |command| switch (command) {
        .move_to => |point| {
            tracer.endOpenSubpath();
            tracer.start(point);
        },
        .line_to => |point| tracer.line(point),
        .cubic_to => |cubic| tracer.cubic(cubic.control1, cubic.control2, cubic.end),
        .close => tracer.close(),
    };
    tracer.endOpenSubpath();
    return box.rect();
}

/// The miter length ratio `1 / sin(angle / 2)` may round either way around
/// the limit; a tip within this much of it counts as mitered so the bounds
/// cover it.
const miter_limit_tolerance = 1e-9;

const StrokeTracer = struct {
    box: *Box,
    stroke: Outline,
    half_width: f64,
    current: ?Point = null,
    subpath_start: Point = .{ .x = 0, .y = 0 },
    /// Whether the subpath has a drawing command, even a degenerate one.
    drawn: bool = false,
    first_tangent: ?Point = null,
    last_tangent: ?Point = null,

    fn start(self: *StrokeTracer, point: Point) void {
        self.current = point;
        self.subpath_start = point;
        self.drawn = false;
        self.first_tangent = null;
        self.last_tangent = null;
    }

    fn line(self: *StrokeTracer, end: Point) void {
        const begin = self.current orelse return self.start(end);
        self.drawn = true;
        self.current = end;
        const tangent = direction(begin, end) orelse return;
        const normal = leftNormal(tangent);
        for ([_]Point{ begin, end }) |point| {
            self.box.include(offset(point, normal, self.half_width));
            self.box.include(offset(point, normal, -self.half_width));
            // A dash may end at any point; the caps at the segment's ends
            // reach furthest.
            if (self.stroke.dashed) self.capAnyDirection(point, tangent);
        }
        self.enter(begin, tangent, tangent);
    }

    fn cubic(self: *StrokeTracer, control1: Point, control2: Point, end: Point) void {
        const begin = self.current orelse return self.start(end);
        self.drawn = true;
        self.current = end;
        const start_tangent = direction(begin, control1) orelse direction(begin, control2) orelse direction(begin, end) orelse return;
        const end_tangent = direction(control2, end) orelse direction(control1, end) orelse direction(begin, end) orelse return;
        var curve = Box{};
        curve.includeCubic(begin, control1, control2, end);
        const reach = if (self.stroke.dashed and self.stroke.cap == .square) self.half_width * std.math.sqrt2 else self.half_width;
        if (curve.rect()) |extent| self.box.includeRect(.{
            .x = extent.x - reach,
            .y = extent.y - reach,
            .width = extent.width + reach * 2,
            .height = extent.height + reach * 2,
        });
        self.enter(begin, start_tangent, end_tangent);
    }

    /// Records a drawn segment that starts at `vertex`: the join with the
    /// previous segment, or the subpath's first direction.
    fn enter(self: *StrokeTracer, vertex: Point, start_tangent: Point, end_tangent: Point) void {
        if (self.last_tangent) |previous| self.join(vertex, previous, start_tangent) else self.first_tangent = start_tangent;
        self.last_tangent = end_tangent;
    }

    fn close(self: *StrokeTracer) void {
        const current = self.current orelse return;
        self.drawn = true;
        if (current.x != self.subpath_start.x or current.y != self.subpath_start.y) self.line(self.subpath_start);
        if (self.last_tangent) |last| {
            self.join(self.subpath_start, last, self.first_tangent.?);
        } else if (self.stroke.cap != .butt) {
            self.includeSquare(self.subpath_start, self.half_width);
        }
        // A segment after `close` starts a new subpath at the same point.
        self.start(self.subpath_start);
    }

    fn endOpenSubpath(self: *StrokeTracer) void {
        const end = self.current orelse return;
        if (self.first_tangent) |first| {
            self.cap(self.subpath_start, .{ .x = -first.x, .y = -first.y });
            self.cap(end, self.last_tangent.?);
        } else if (self.drawn and self.stroke.cap != .butt) {
            // A degenerate subpath paints a dot with round or square caps.
            self.includeSquare(end, self.half_width);
        }
        self.current = null;
    }

    /// The cap at `point`, where the stroke leaves in `outward`.
    fn cap(self: *StrokeTracer, point: Point, outward: Point) void {
        switch (self.stroke.cap) {
            .butt => {},
            .round => self.includeSquare(point, self.half_width),
            .square => {
                const tip = offset(point, outward, self.half_width);
                const normal = leftNormal(outward);
                self.box.include(offset(tip, normal, self.half_width));
                self.box.include(offset(tip, normal, -self.half_width));
            },
        }
    }

    /// A cap at `point` facing either way along `tangent`.
    fn capAnyDirection(self: *StrokeTracer, point: Point, tangent: Point) void {
        switch (self.stroke.cap) {
            .butt => {},
            .round => self.includeSquare(point, self.half_width),
            .square => self.includeSquare(point, self.half_width * (@abs(tangent.x) + @abs(tangent.y))),
        }
    }

    fn join(self: *StrokeTracer, vertex: Point, incoming: Point, outgoing: Point) void {
        const dot = incoming.x * outgoing.x + incoming.y * outgoing.y;
        const cross = incoming.x * outgoing.y - incoming.y * outgoing.x;
        if (cross == 0 and dot > 0) return;
        switch (self.stroke.join) {
            .bevel => {},
            .round => self.includeSquare(vertex, self.half_width),
            .miter => {
                if (!(dot > -1)) return;
                const ratio = 1 / @sqrt((1 + dot) / 2);
                if (ratio > self.stroke.miter_limit + miter_limit_tolerance) return;
                // The tip lies on the outer side of the turn, where the
                // offset sides meet.
                const side: f64 = if (cross > 0) -1 else 1;
                const incoming_normal = leftNormal(incoming);
                const outgoing_normal = leftNormal(outgoing);
                const scale = side * self.half_width / (1 + dot);
                self.box.include(.{
                    .x = vertex.x + (incoming_normal.x + outgoing_normal.x) * scale,
                    .y = vertex.y + (incoming_normal.y + outgoing_normal.y) * scale,
                });
            },
        }
    }

    fn includeSquare(self: *StrokeTracer, center: Point, reach: f64) void {
        self.box.include(.{ .x = center.x - reach, .y = center.y - reach });
        self.box.include(.{ .x = center.x + reach, .y = center.y + reach });
    }
};

fn direction(from: Point, to: Point) ?Point {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const length = std.math.hypot(dx, dy);
    if (!(length > 0)) return null;
    return .{ .x = dx / length, .y = dy / length };
}

fn leftNormal(tangent: Point) Point {
    return .{ .x = -tangent.y, .y = tangent.x };
}

fn offset(point: Point, unit: Point, distance: f64) Point {
    return .{ .x = point.x + unit.x * distance, .y = point.y + unit.y * distance };
}

const Box = struct {
    min_x: f64 = std.math.inf(f64),
    min_y: f64 = std.math.inf(f64),
    max_x: f64 = -std.math.inf(f64),
    max_y: f64 = -std.math.inf(f64),

    fn include(self: *Box, point: Point) void {
        self.min_x = @min(self.min_x, point.x);
        self.min_y = @min(self.min_y, point.y);
        self.max_x = @max(self.max_x, point.x);
        self.max_y = @max(self.max_y, point.y);
    }

    fn includeRect(self: *Box, value: Rect) void {
        self.include(.{ .x = value.x, .y = value.y });
        self.include(.{ .x = value.x + value.width, .y = value.y + value.height });
    }

    fn rect(self: Box) ?Rect {
        if (!std.math.isFinite(self.min_x)) return null;
        return .{ .x = self.min_x, .y = self.min_y, .width = self.max_x - self.min_x, .height = self.max_y - self.min_y };
    }

    fn includeCubic(self: *Box, p0: Point, p1: Point, p2: Point, p3: Point) void {
        self.include(p0);
        self.include(p3);
        self.includeCubicAxis(p0.x, p1.x, p2.x, p3.x, p0, p1, p2, p3);
        self.includeCubicAxis(p0.y, p1.y, p2.y, p3.y, p0, p1, p2, p3);
    }

    /// Includes the curve's points where the derivative along one axis is
    /// zero.
    fn includeCubicAxis(self: *Box, a0: f64, a1: f64, a2: f64, a3: f64, p0: Point, p1: Point, p2: Point, p3: Point) void {
        const qa = -a0 + 3 * a1 - 3 * a2 + a3;
        const qb = 2 * (a0 - 2 * a1 + a2);
        const qc = a1 - a0;
        if (@abs(qa) < 1e-12) {
            if (@abs(qb) >= 1e-12) self.includeCubicAt(-qc / qb, p0, p1, p2, p3);
            return;
        }
        const discriminant = qb * qb - 4 * qa * qc;
        if (discriminant < 0) return;
        const root = @sqrt(discriminant);
        self.includeCubicAt((-qb + root) / (2 * qa), p0, p1, p2, p3);
        self.includeCubicAt((-qb - root) / (2 * qa), p0, p1, p2, p3);
    }

    fn includeCubicAt(self: *Box, t: f64, p0: Point, p1: Point, p2: Point, p3: Point) void {
        if (t <= 0 or t >= 1 or !std.math.isFinite(t)) return;
        const u = 1 - t;
        self.include(.{
            .x = u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
            .y = u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y,
        });
    }
};
