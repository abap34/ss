const std = @import("std");

const base = @import("base.zig");
const relation = @import("../relation.zig");

const default_line_marker_size: f64 = 10;

pub const Kind = enum {
    rectangle,
    circle,
    arrow,
    speech_bubble,
    line,
    elbow_line,
};

pub const Bounds = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const Point = struct {
    x: f64,
    y: f64,
};

pub const Fill = struct {
    enabled: bool,
    color: []const u8,
    opacity: f64,
};

pub const StrokeStyle = enum {
    solid,
    dashed,
    dotted,
    dash_dot,
};

pub const Stroke = struct {
    enabled: bool,
    color: []const u8,
    width: f64,
    style: StrokeStyle,
};

/// A new closed shape. A null paint is the page theme's, which the shape's
/// style leaves out.
pub const ClosedShape = struct {
    bounds: Bounds,
    fill: ?Fill,
    stroke: ?Stroke,
};

pub const LineShape = struct {
    bounds: Bounds,
    start: Point,
    end: Point,
    /// The stroke the line draws, which its arrows follow.
    stroke: Stroke,
    /// Whether the stroke is the page theme's, which the line's style then
    /// leaves out.
    theme_stroke: bool = false,
    arrow_start: bool = false,
    arrow_end: bool = false,
};

/// Whether two fills paint alike. Disabled fills do, whatever color they offer.
pub fn sameFill(a: Fill, b: Fill) bool {
    if (a.enabled != b.enabled) return false;
    if (!a.enabled) return true;
    return std.ascii.eqlIgnoreCase(a.color, b.color) and a.opacity == b.opacity;
}

/// Whether two strokes draw alike. Disabled strokes do.
pub fn sameStroke(a: Stroke, b: Stroke) bool {
    if (a.enabled != b.enabled) return false;
    if (!a.enabled) return true;
    return std.ascii.eqlIgnoreCase(a.color, b.color) and a.width == b.width and a.style == b.style;
}

pub const LineGeometry = struct {
    bounds: Bounds,
    start: Point,
    end: Point,
};

/// Where the editor writes one value of a shape: over the expression the
/// source gives, or, for a value the source leaves to its default, as new
/// text at an insertion point, such as a named argument or a patch entry.
pub const Slot = union(enum) {
    expression: base.ByteSpan,
    insertion: Insertion,

    pub const Insertion = struct {
        /// An empty span where the text goes.
        at: base.ByteSpan,
        /// The text before the value, such as `, start_x = `.
        prefix: []const u8,
        suffix: []const u8 = "",
        /// Text around every insertion at this point with an equal group,
        /// written once, such as the new style argument whose entries they
        /// are. Each insertion of a group then stands alone.
        group: ?Group = null,
        /// Whether the point is in an empty argument list, where the text
        /// drops the `, ` that would separate it from an earlier argument.
        empty_list: bool = false,
    };

    pub const Group = struct {
        opening: []const u8,
        closing: []const u8,
        /// Text between two insertions of the group, such as the comma
        /// between the entries of a patch.
        separator: []const u8 = "",

        fn eql(self: Group, other: Group) bool {
            return std.mem.eql(u8, self.opening, other.opening) and std.mem.eql(u8, self.closing, other.closing);
        }
    };
};

pub const LineGeometryExpressions = struct {
    width: Slot,
    height: Slot,
    start_x: Slot,
    start_y: Slot,
    end_x: Slot,
    end_y: Slot,
};

pub const ClosedGeometryExpressions = struct {
    width: Slot,
    height: Slot,
};

/// The fill and stroke of a closed shape's style.
pub const ClosedStyleExpressions = struct {
    fill: Slot,
    stroke: Slot,
};

/// The edits that write `values` into `slots`. Insertions at one point
/// become one edit, in slot order, so their order in the source is fixed.
/// The edits own copies of the texts.
pub fn slotEdits(
    allocator: std.mem.Allocator,
    slots: []const Slot,
    values: []const []const u8,
) !base.Result {
    std.debug.assert(slots.len == values.len);
    var edits = std.ArrayList(base.TextEdit).empty;
    errdefer {
        for (edits.items) |*edit| edit.deinit(allocator);
        edits.deinit(allocator);
    }
    // For each edit, the group its text ends inside, if any, and whether
    // it starts an empty argument list.
    const Open = struct { group: ?Slot.Group, empty_list: bool };
    var open = std.ArrayList(Open).empty;
    defer open.deinit(allocator);
    for (slots, values) |slot, value| switch (slot) {
        .expression => |span| {
            const text = try allocator.dupe(u8, value);
            errdefer allocator.free(text);
            try edits.append(allocator, .{ .start = span.start, .end = span.end, .text = text });
            try open.append(allocator, .{ .group = null, .empty_list = false });
        },
        .insertion => |insertion| {
            const opening = if (insertion.group) |group| group.opening else "";
            const closing = if (insertion.group) |group| group.closing else "";
            const pieces = [_][]const u8{ insertion.prefix, value, insertion.suffix };
            for (edits.items, open.items) |*edit, *state| {
                if (edit.start != insertion.at.start or edit.end != insertion.at.start) continue;
                const shared = if (insertion.group) |group| if (state.group) |current| group.eql(current) else false else false;
                const group_separator = if (insertion.group) |group| group.separator else "";
                const merged = if (shared)
                    try std.mem.concat(allocator, u8, &.{ edit.text[0 .. edit.text.len - closing.len], group_separator, pieces[0], pieces[1], pieces[2], closing })
                else
                    try std.mem.concat(allocator, u8, &.{ edit.text, opening, pieces[0], pieces[1], pieces[2], closing });
                allocator.free(edit.text);
                edit.text = merged;
                state.group = insertion.group;
                break;
            } else {
                const text = try std.mem.concat(allocator, u8, &.{ opening, pieces[0], pieces[1], pieces[2], closing });
                errdefer allocator.free(text);
                try edits.append(allocator, .{ .start = insertion.at.start, .end = insertion.at.start, .text = text });
                try open.append(allocator, .{ .group = insertion.group, .empty_list = insertion.empty_list });
            }
        },
    };
    const separator = ", ";
    for (edits.items, open.items) |*edit, state| {
        if (!state.empty_list or !std.mem.startsWith(u8, edit.text, separator)) continue;
        const text = try allocator.dupe(u8, edit.text[separator.len..]);
        allocator.free(edit.text);
        edit.text = text;
    }
    std.mem.sort(base.TextEdit, edits.items, {}, editStartsBefore);
    return .{ .edits = try edits.toOwnedSlice(allocator) };
}

/// Rewrites the paints of a closed shape's style that are given; a null
/// one keeps its source.
pub fn closedStyleEdits(
    allocator: std.mem.Allocator,
    expressions: ClosedStyleExpressions,
    fill: ?Fill,
    stroke: ?Stroke,
) !base.Result {
    var slots: [2]Slot = undefined;
    var values: [2][]u8 = undefined;
    var count: usize = 0;
    defer for (values[0..count]) |value| allocator.free(value);
    if (fill) |value| {
        values[count] = try fillExpression(allocator, value);
        slots[count] = expressions.fill;
        count += 1;
    }
    if (stroke) |value| {
        values[count] = try strokeExpression(allocator, value);
        slots[count] = expressions.stroke;
        count += 1;
    }
    var views: [2][]const u8 = undefined;
    for (values[0..count], 0..) |value, index| views[index] = value;
    return slotEdits(allocator, slots[0..count], views[0..count]);
}

pub const Shape = union(Kind) {
    rectangle: ClosedShape,
    circle: ClosedShape,
    arrow: ClosedShape,
    speech_bubble: ClosedShape,
    line: LineShape,
    elbow_line: LineShape,
};

pub fn insert(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_span: base.ByteSpan,
    first_constraint_start: ?usize,
    binding: []const u8,
    shape: Shape,
) !?base.Result {
    const bounds = shapeBounds(shape);
    const insertion = if (first_constraint_start) |start|
        if (start >= page_span.start and start <= page_span.end and start <= source.len)
            base.lineStartAt(source, start, page_span.start)
        else
            return null
    else
        base.pageEndLineStart(source, page_span) orelse return null;
    const indent = base.pageBodyIndent(source, page_span, insertion);

    var text = std.ArrayList(u8).empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, indent);
    try text.appendSlice(allocator, "let ");
    try text.appendSlice(allocator, binding);
    try text.appendSlice(allocator, " = ");
    try appendConstructor(allocator, &text, shape);
    try text.append(allocator, '\n');

    try relation.appendNumeric(allocator, &text, true, indent, binding, "left", "page", "left", bounds.x);
    try text.append(allocator, '\n');
    try relation.appendNumeric(allocator, &text, true, indent, binding, "top", "page", "top", -bounds.y);
    try text.append(allocator, '\n');

    const edits = try allocator.alloc(base.TextEdit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{
        .start = insertion,
        .end = insertion,
        .text = try text.toOwnedSlice(allocator),
    };
    return .{ .edits = edits };
}

pub fn fillExpression(allocator: std.mem.Allocator, fill: Fill) ![]u8 {
    if (!fill.enabled) return allocator.dupe(u8, "no_fill()");
    const opacity = try relation.numericLiteral(allocator, fill.opacity);
    defer allocator.free(opacity);
    return std.fmt.allocPrint(allocator, "solid_fill(c\"{s}\", {s})", .{ fill.color, opacity });
}

pub fn strokeExpression(allocator: std.mem.Allocator, stroke: Stroke) ![]u8 {
    if (!stroke.enabled) return allocator.dupe(u8, "no_stroke()");
    const width = try relation.numericLiteral(allocator, stroke.width);
    defer allocator.free(width);
    const constructor = switch (stroke.style) {
        .solid => "solid_stroke",
        .dashed => "dashed_stroke",
        .dotted => "dotted_stroke",
        .dash_dot => "dash_dot_stroke",
    };
    return std.fmt.allocPrint(allocator, "{s}(c\"{s}\", {s})", .{ constructor, stroke.color, width });
}

/// The open arrow the editor draws at a line end, in the line's stroke.
pub fn markerExpression(allocator: std.mem.Allocator, stroke: Stroke) ![]u8 {
    const size = try relation.numericLiteral(allocator, default_line_marker_size);
    defer allocator.free(size);
    const width = try relation.numericLiteral(allocator, stroke.width);
    defer allocator.free(width);
    return std.fmt.allocPrint(allocator, "open_arrow_marker({s}, c\"{s}\", {s})", .{ size, stroke.color, width });
}

/// The source of a line's style: the value of the `stroke` entry of its
/// style patch and its marker arguments.
pub const LineStyleExpressions = struct {
    stroke: Slot,
    start_marker: ?base.ByteSpan,
    end_marker: ?base.ByteSpan,
    /// An empty span after the last argument of the call.
    insertion: base.ByteSpan,
    /// Whether the call has no arguments.
    empty_arguments: bool = false,
};

/// A line's style as an edit leaves it, and what it was.
pub const LineStyleChange = struct {
    /// The stroke the line draws, which its arrows follow.
    stroke: Stroke,
    /// Whether the stroke differs from the line's, so the edit writes it.
    stroke_changed: bool,
    arrow_start: bool,
    arrow_end: bool,
    had_arrow_start: bool,
    had_arrow_end: bool,
};

/// Rewrites what an edit changes of a line's stroke and markers, in place.
/// A marker argument that is no longer wanted becomes `none`; a missing one
/// is added as a named argument after the others. An arrow follows the
/// stroke, so a changed stroke rewrites the arrows the line keeps.
pub fn lineStyleEdits(
    allocator: std.mem.Allocator,
    expressions: LineStyleExpressions,
    change: LineStyleChange,
) !base.Result {
    var slots = std.ArrayList(Slot).empty;
    defer slots.deinit(allocator);
    var values = std.ArrayList([]const u8).empty;
    defer {
        for (values.items) |value| allocator.free(value);
        values.deinit(allocator);
    }
    try slots.ensureTotalCapacity(allocator, 3);
    try values.ensureTotalCapacity(allocator, 3);

    // The stroke comes first, so a style argument the edit adds precedes
    // the marker arguments it adds at the same point.
    if (change.stroke_changed) {
        values.appendAssumeCapacity(try strokeExpression(allocator, change.stroke));
        slots.appendAssumeCapacity(expressions.stroke);
    }

    const markers = [_]struct { prefix: []const u8, span: ?base.ByteSpan, wanted: bool, had: bool }{
        .{ .prefix = ", start_marker = ", .span = expressions.start_marker, .wanted = change.arrow_start, .had = change.had_arrow_start },
        .{ .prefix = ", end_marker = ", .span = expressions.end_marker, .wanted = change.arrow_end, .had = change.had_arrow_end },
    };
    for (markers) |marker| {
        const rewrite = marker.wanted != marker.had or (marker.wanted and change.stroke_changed);
        if (!rewrite or (marker.span == null and !marker.wanted)) continue;
        const text = if (marker.wanted) try markerExpression(allocator, change.stroke) else try allocator.dupe(u8, "none");
        values.appendAssumeCapacity(text);
        slots.appendAssumeCapacity(if (marker.span) |span| .{ .expression = span } else .{ .insertion = .{
            .at = expressions.insertion,
            .prefix = marker.prefix,
            .empty_list = expressions.empty_arguments,
        } });
    }
    return slotEdits(allocator, slots.items, values.items);
}

fn editStartsBefore(_: void, left: base.TextEdit, right: base.TextEdit) bool {
    return left.start < right.start or (left.start == right.start and left.end < right.end);
}

pub fn normalizeLine(start: Point, end: Point, page_width: f64, page_height: f64) ?LineGeometry {
    if (!validPoint(start, page_width, page_height) or !validPoint(end, page_width, page_height)) return null;
    if (start.x == end.x and start.y == end.y) return null;
    const horizontal = normalizeAxis(start.x, end.x, page_width) orelse return null;
    const vertical = normalizeAxis(start.y, end.y, page_height) orelse return null;
    return .{
        .bounds = .{
            .x = horizontal.origin,
            .y = vertical.origin,
            .width = horizontal.size,
            .height = vertical.size,
        },
        .start = .{ .x = horizontal.start, .y = vertical.start },
        .end = .{ .x = horizontal.end, .y = vertical.end },
    };
}

pub fn lineGeometryEdits(
    allocator: std.mem.Allocator,
    expressions: LineGeometryExpressions,
    geometry: LineGeometry,
) !base.Result {
    const slots = [_]Slot{
        expressions.width,
        expressions.height,
        expressions.start_x,
        expressions.start_y,
        expressions.end_x,
        expressions.end_y,
    };
    const values = [_]f64{
        geometry.bounds.width,
        geometry.bounds.height,
        geometry.start.x,
        geometry.start.y,
        geometry.end.x,
        geometry.end.y,
    };
    return numericSlotEdits(allocator, &slots, &values);
}

pub fn closedGeometryEdits(
    allocator: std.mem.Allocator,
    expressions: ClosedGeometryExpressions,
    bounds: Bounds,
) !base.Result {
    return numericSlotEdits(allocator, &.{ expressions.width, expressions.height }, &.{ bounds.width, bounds.height });
}

fn numericSlotEdits(allocator: std.mem.Allocator, slots: []const Slot, values: []const f64) !base.Result {
    var texts: [6][]u8 = undefined;
    std.debug.assert(values.len <= texts.len);
    var initialized: usize = 0;
    defer for (texts[0..initialized]) |text| allocator.free(text);
    for (values) |value| {
        texts[initialized] = try relation.numericLiteral(allocator, value);
        initialized += 1;
    }
    var views: [6][]const u8 = undefined;
    for (texts[0..initialized], 0..) |text, index| views[index] = text;
    return slotEdits(allocator, slots, views[0..initialized]);
}

fn appendConstructor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    shape: Shape,
) !void {
    switch (shape) {
        .rectangle => |value| try appendClosedConstructor(allocator, out, "rectangle!", value),
        .circle => |value| try appendClosedConstructor(allocator, out, "circle!", value),
        .arrow => |value| try appendClosedConstructor(allocator, out, "block_arrow!", value),
        .speech_bubble => |value| try appendClosedConstructor(allocator, out, "speech_bubble!", value),
        .line => |value| try appendLineConstructor(allocator, out, "line!", value),
        .elbow_line => |value| try appendLineConstructor(allocator, out, "elbow_line!", value),
    }
}

fn appendClosedConstructor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    constructor: []const u8,
    shape: ClosedShape,
) !void {
    const bounds = shape.bounds;
    const width = try relation.numericLiteral(allocator, bounds.width);
    defer allocator.free(width);
    const height = try relation.numericLiteral(allocator, bounds.height);
    defer allocator.free(height);
    try out.appendSlice(allocator, constructor);
    try out.appendSlice(allocator, "(width = ");
    try out.appendSlice(allocator, width);
    try out.appendSlice(allocator, ", height = ");
    try out.appendSlice(allocator, height);
    if (shape.fill != null or shape.stroke != null) {
        try out.appendSlice(allocator, ", style = with {");
        if (shape.fill) |fill| {
            const text = try fillExpression(allocator, fill);
            defer allocator.free(text);
            try out.appendSlice(allocator, " fill = ");
            try out.appendSlice(allocator, text);
        }
        if (shape.stroke) |stroke| {
            const text = try strokeExpression(allocator, stroke);
            defer allocator.free(text);
            try out.appendSlice(allocator, if (shape.fill != null) ", stroke = " else " stroke = ");
            try out.appendSlice(allocator, text);
        }
        try out.appendSlice(allocator, " }");
    }
    try out.append(allocator, ')');
}

fn appendLineConstructor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    constructor: []const u8,
    shape: LineShape,
) !void {
    const width = try relation.numericLiteral(allocator, shape.bounds.width);
    defer allocator.free(width);
    const height = try relation.numericLiteral(allocator, shape.bounds.height);
    defer allocator.free(height);
    try out.appendSlice(allocator, constructor);
    try out.appendSlice(allocator, "(width = ");
    try out.appendSlice(allocator, width);
    try out.appendSlice(allocator, ", height = ");
    try out.appendSlice(allocator, height);
    const coordinates = [_]struct { name: []const u8, value: f64 }{
        .{ .name = "start_x", .value = shape.start.x },
        .{ .name = "start_y", .value = shape.start.y },
        .{ .name = "end_x", .value = shape.end.x },
        .{ .name = "end_y", .value = shape.end.y },
    };
    for (coordinates) |coordinate| {
        const text = try relation.numericLiteral(allocator, coordinate.value);
        defer allocator.free(text);
        try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, coordinate.name);
        try out.appendSlice(allocator, " = ");
        try out.appendSlice(allocator, text);
    }
    if (!shape.theme_stroke) {
        const stroke_text = try strokeExpression(allocator, shape.stroke);
        defer allocator.free(stroke_text);
        try out.appendSlice(allocator, ", style = with { stroke = ");
        try out.appendSlice(allocator, stroke_text);
        try out.appendSlice(allocator, " }");
    }
    if (shape.arrow_start) try appendArrowMarker(allocator, out, "start_marker", shape.stroke);
    if (shape.arrow_end) try appendArrowMarker(allocator, out, "end_marker", shape.stroke);
    try out.append(allocator, ')');
}

fn appendArrowMarker(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    parameter: []const u8,
    stroke: Stroke,
) !void {
    const marker = try markerExpression(allocator, stroke);
    defer allocator.free(marker);
    try out.appendSlice(allocator, ", ");
    try out.appendSlice(allocator, parameter);
    try out.appendSlice(allocator, " = ");
    try out.appendSlice(allocator, marker);
}

fn shapeBounds(shape: Shape) Bounds {
    return switch (shape) {
        inline else => |value| value.bounds,
    };
}

const NormalizedAxis = struct {
    origin: f64,
    size: f64,
    start: f64,
    end: f64,
};

fn validPoint(point: Point, page_width: f64, page_height: f64) bool {
    return std.math.isFinite(point.x) and std.math.isFinite(point.y) and
        std.math.isFinite(page_width) and std.math.isFinite(page_height) and
        point.x >= 0 and point.y >= 0 and point.x <= page_width and point.y <= page_height;
}

fn normalizeAxis(start: f64, end: f64, page_extent: f64) ?NormalizedAxis {
    const minimum_extent = 1.0;
    if (!std.math.isFinite(page_extent) or page_extent < minimum_extent) return null;
    const natural_size = @abs(end - start);
    const size = @max(natural_size, minimum_extent);
    const centered_origin = (start + end - size) / 2;
    const origin = std.math.clamp(centered_origin, 0, page_extent - size);
    return .{
        .origin = origin,
        .size = size,
        .start = (start - origin) / size,
        .end = (end - origin) / size,
    };
}
