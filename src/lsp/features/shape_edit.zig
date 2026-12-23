const std = @import("std");
const core = @import("core");

const editor_edit = @import("../../editor/edit.zig");
const editor_snapshot = @import("../../editor/snapshot.zig");
const shape_edit = editor_edit.shape;
const edit_relations = @import("edit/relations.zig");
const edit_request = @import("edit/request.zig");
const edit_validation = @import("edit/validation.zig");
const protocol = @import("../protocol.zig");
const lsp_state = @import("../state.zig");

const Context = edit_request.Context;
const Request = edit_request.Request;

pub fn insertResult(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the shape was inserted.", insert);
}

pub fn lineGeometryResult(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the line was edited.", editLineGeometry);
}

pub fn closedGeometryResult(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the shape was resized.", editClosedGeometry);
}

pub fn styleResult(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the shape style was edited.", editStyle);
}

fn insert(request: *Request) ![]const u8 {
    const insertion = try request.insertionPage();
    const target = insertion.editing;
    const page = insertion.page;
    const kind = std.meta.stringToEnum(shape_edit.Kind, protocol.stringField(request.fields, "kind") orelse "") orelse
        return request.refuse(.unsupported, "Unknown shape kind.");
    const stroke = parseStroke(request.fields) orelse
        return request.refuse(.rejected, "Invalid stroke style.");
    const shape: shape_edit.Shape = switch (kind) {
        .line, .elbow_line => blk: {
            if (!stroke.enabled) {
                return request.refuse(.rejected, "A line must have a visible stroke.");
            }
            const start = parsePoint(request.fields, "start") orelse
                return request.refuse(.rejected, "Invalid line start point.");
            const end = parsePoint(request.fields, "end") orelse
                return request.refuse(.rejected, "Invalid line end point.");
            const geometry = shape_edit.normalizeLine(start, end, page.width, page.height) orelse
                return request.refuse(.rejected, "Line endpoints must be distinct and inside the page.");
            const line = shape_edit.LineShape{
                .bounds = geometry.bounds,
                .start = geometry.start,
                .end = geometry.end,
                .stroke = stroke,
                .theme_stroke = if (target.shape_theme.stroke) |theme| shape_edit.sameStroke(stroke, editorStroke(theme)) else false,
                .arrow_start = protocol.boolField(request.fields, "arrow_start") orelse false,
                .arrow_end = protocol.boolField(request.fields, "arrow_end") orelse false,
            };
            break :blk switch (kind) {
                .line => .{ .line = line },
                .elbow_line => .{ .elbow_line = line },
                else => unreachable,
            };
        },
        .rectangle, .circle, .arrow, .speech_bubble => blk: {
            const bounds = try request.boundsField(page);
            const fill = parseFill(request.fields) orelse
                return request.refuse(.rejected, "Invalid fill style.");
            if (!fill.enabled and !stroke.enabled) {
                return request.refuse(.rejected, "A shape must have a fill or a stroke.");
            }
            // A paint the page theme gives already stays out of the style.
            // The request's fill is solid, so a theme gradient or pattern
            // is never the same paint.
            const closed = shape_edit.ClosedShape{
                .bounds = bounds,
                .fill = if (target.shape_theme.fill) |theme| if (theme.paint == .solid and shape_edit.sameFill(fill, editorFill(theme))) null else fill else fill,
                .stroke = if (target.shape_theme.stroke) |theme| if (shape_edit.sameStroke(stroke, editorStroke(theme))) null else stroke else stroke,
            };
            break :blk switch (kind) {
                .rectangle => .{ .rectangle = closed },
                .circle => .{ .circle = closed },
                .arrow => .{ .arrow = closed },
                .speech_bubble => .{ .speech_bubble = closed },
                .line, .elbow_line => unreachable,
            };
        },
    };

    const binding = switch (kind) {
        .rectangle => target.rectangle_binding,
        .circle => target.circle_binding,
        .arrow => target.arrow_binding,
        .speech_bubble => target.speech_bubble_binding,
        .line => target.line_binding,
        .elbow_line => target.line_binding,
    };
    const source = try request.source(target.path);
    var result = (try shape_edit.insert(
        request.allocator,
        source,
        target.page,
        target.first_constraint_start,
        binding,
        shape,
    )) orelse return request.missingInsertionPoint();
    defer result.deinit(request.allocator);
    return respondWithImports(request, target.path, source, &result, target.page_id, binding);
}

fn editLineGeometry(request: *Request) ![]const u8 {
    const target = try geometryTarget(request);
    const line = target.shape.line_source orelse return if (target.shape.kind == .line)
        request.refuse(.unsupported, "This line does not have editable canonical geometry.")
    else
        request.refuse(.rejected, "The selected placement is not a line.");
    const start = parsePoint(request.fields, "start") orelse
        return request.refuse(.rejected, "Invalid line start point.");
    const end = parsePoint(request.fields, "end") orelse
        return request.refuse(.rejected, "Invalid line end point.");
    const geometry = shape_edit.normalizeLine(start, end, target.page.width, target.page.height) orelse
        return request.refuse(.rejected, "Line endpoints must be distinct and inside the page.");
    var edits = try shape_edit.lineGeometryEdits(request.allocator, .{
        .width = line.width_expression,
        .height = line.height_expression,
        .start_x = line.start_x_expression,
        .start_y = line.start_y_expression,
        .end_x = line.end_x_expression,
        .end_y = line.end_y_expression,
    }, geometry);
    defer edits.deinit(request.allocator);
    return respondWithPosition(request, target, edits.edits, geometry.bounds);
}

fn editClosedGeometry(request: *Request) ![]const u8 {
    const target = try geometryTarget(request);
    const closed = target.shape.closed_source orelse return if (target.shape.kind == .line)
        request.refuse(.rejected, "The selected placement is a line.")
    else
        request.refuse(.unsupported, "This shape does not have editable canonical dimensions.");
    const bounds = try request.boundsField(target.page);
    var edits = try shape_edit.closedGeometryEdits(request.allocator, .{
        .width = closed.width_expression,
        .height = closed.height_expression,
    }, bounds);
    defer edits.deinit(request.allocator);
    return respondWithPosition(request, target, edits.edits, bounds);
}

const GeometryTarget = struct {
    shape: *const editor_snapshot.ShapeEditingTarget,
    /// The page binding that the position of the shape is written on.
    binding: *const editor_snapshot.EditingTarget,
    page: core.layout.conflicts.Page,
};

fn geometryTarget(request: *Request) !GeometryTarget {
    const node_id = request.idField("node_id") orelse return request.refuse(.rejected, "Missing target shape.");
    const shape = request.model.shapeEditingTarget(node_id) orelse
        return request.refuse(.unsupported, "This placement is not a shape that the editor can edit.");
    try request.requirePage(shape.page_id);
    const binding = request.model.editingTarget(node_id) orelse
        return request.refuse(.unsupported, "This shape has no editable binding in the page.");
    if (binding.page_id != shape.page_id or
        !std.mem.eql(u8, binding.path, shape.path) or
        !std.mem.eql(u8, binding.binding, shape.binding))
    {
        return request.refuse(.stale, "The selected shape source changed.");
    }
    return .{ .shape = shape, .binding = binding, .page = try request.page(shape.page_id) };
}

/// Writes the edits of a shape's own size together with its position.
fn respondWithPosition(
    request: *Request,
    target: GeometryTarget,
    size_edits: []const editor_edit.TextEdit,
    bounds: editor_edit.Bounds,
) ![]const u8 {
    const shape = target.shape;
    const source = try request.source(shape.path);
    const updates = try edit_relations.existingUpdates(
        request.allocator,
        &request.layout.report,
        shape.node_id,
        shape.path,
        target.binding.page,
    );
    defer request.allocator.free(updates);
    var position = (try editor_edit.absolutePosition(
        request.allocator,
        source,
        target.binding.page,
        shape.binding,
        bounds.x,
        bounds.y,
        updates,
        null,
    )) orelse return request.missingInsertionPoint();
    defer position.deinit(request.allocator);
    const edits = try std.mem.concat(request.allocator, editor_edit.TextEdit, &.{ size_edits, position.edits });
    defer request.allocator.free(edits);
    return request.respond(shape.path, source, edits, .{
        .path = shape.path,
        .page_id = shape.page_id,
        .binding = shape.binding,
    });
}

fn editStyle(request: *Request) ![]const u8 {
    const node_id = request.idField("node_id") orelse return request.refuse(.unsupported, "Missing target shape.");
    const target = request.model.shapeEditingTarget(node_id) orelse
        return request.refuse(.unsupported, "This shape does not have an editable standard style.");
    try request.requirePage(target.page_id);
    const stroke = parseStroke(request.fields) orelse
        return request.refuse(.rejected, "Invalid stroke style.");
    const fill: ?shape_edit.Fill = if (target.kind == .line)
        null
    else
        parseFill(request.fields) orelse
            return request.refuse(.rejected, "Invalid fill style.");
    if (target.kind == .line) {
        if (!stroke.enabled) {
            return request.refuse(.rejected, "A line must have a visible stroke.");
        }
    } else if (!fill.?.enabled and !stroke.enabled) {
        return request.refuse(.rejected, "A shape must have a fill or a stroke.");
    }
    // The edit writes only the paints that differ from what the shape
    // draws now, so a paint the style leaves to the theme stays so.
    const changed_fill: ?shape_edit.Fill = if (fill) |value|
        if (shape_edit.sameFill(value, editorFill(target.fill.?))) null else value
    else
        null;
    const stroke_changed = !shape_edit.sameStroke(stroke, editorStroke(target.stroke));
    const fill_span = if (changed_fill != null)
        target.fill_expression orelse
            return request.refuse(.unsupported, "This shape fill is not editable.")
    else
        target.fill_expression;
    const arrow_start = if (target.kind == .line)
        protocol.boolField(request.fields, "arrow_start") orelse target.arrow_start
    else
        false;
    const arrow_end = if (target.kind == .line)
        protocol.boolField(request.fields, "arrow_end") orelse target.arrow_end
    else
        false;

    const source = try request.source(target.path);
    if (target.kind == .line) {
        const markers = target.marker_source orelse
            return request.refuse(.unsupported, "This line's markers are not editable.");
        var result = try shape_edit.lineStyleEdits(request.allocator, .{
            .stroke = target.stroke_expression,
            .start_marker = markers.start_expression,
            .end_marker = markers.end_expression,
            .insertion = markers.insertion,
            .empty_arguments = markers.empty_arguments,
        }, .{
            .stroke = stroke,
            .stroke_changed = stroke_changed,
            .arrow_start = arrow_start,
            .arrow_end = arrow_end,
            .had_arrow_start = target.arrow_start,
            .had_arrow_end = target.arrow_end,
        });
        defer result.deinit(request.allocator);
        return respondWithImports(request, target.path, source, &result, target.page_id, target.binding);
    }

    var result = try shape_edit.closedStyleEdits(request.allocator, .{
        .fill = fill_span.?,
        .stroke = target.stroke_expression,
    }, changed_fill, if (stroke_changed) stroke else null);
    defer result.deinit(request.allocator);
    return respondWithImports(request, target.path, source, &result, target.page_id, target.binding);
}

fn respondWithImports(
    request: *Request,
    path: []const u8,
    source: []const u8,
    result: *editor_edit.Result,
    page_id: core.NodeId,
    binding: []const u8,
) ![]const u8 {
    try ensureShapeImports(request.allocator, request.snapshot, path, result);
    return request.respond(path, source, result.edits, .{ .path = path, .page_id = page_id, .binding = binding });
}

fn ensureShapeImports(
    allocator: std.mem.Allocator,
    snapshot: *const lsp_state.AnalysisSnapshot,
    path: []const u8,
    result: *editor_edit.Result,
) !void {
    const module = snapshot.moduleForPath(path) orelse return;
    // The prelude gives every other name the editor writes.
    const groups = [_]struct { spec: []const u8, names: []const []const u8 }{
        .{ .spec = "std:graphics", .names = &.{"dash_dot_stroke"} },
    };
    var text = std.ArrayList(u8).empty;
    defer text.deinit(allocator);
    for (groups) |group| {
        var count: usize = 0;
        for (group.names) |name| {
            const used = for (result.edits) |edit| {
                if (std.mem.indexOf(u8, edit.text, name) != null) break true;
            } else false;
            if (!used) continue;
            const imported = for (module.imports) |import_decl| {
                if (!std.mem.eql(u8, import_decl.spec, group.spec)) continue;
                if (import_decl.unqualified) break true;
                for (import_decl.selected) |selected| {
                    if (selected.alias == null and std.mem.eql(u8, selected.name, name)) break;
                } else continue;
                break true;
            } else false;
            if (imported) continue;
            if (count == 0) {
                try text.appendSlice(allocator, "import ");
                try text.appendSlice(allocator, group.spec);
                try text.appendSlice(allocator, " using { ");
            } else try text.appendSlice(allocator, ", ");
            try text.appendSlice(allocator, name);
            count += 1;
        }
        if (count != 0) try text.appendSlice(allocator, " }\n");
    }
    if (text.items.len == 0) return;
    const import_text = try text.toOwnedSlice(allocator);
    errdefer allocator.free(import_text);
    const edits = try allocator.alloc(editor_edit.TextEdit, result.edits.len + 1);
    edits[0] = .{ .start = 0, .end = 0, .text = import_text };
    @memcpy(edits[1..], result.edits);
    allocator.free(result.edits);
    result.edits = edits;
}

fn parsePoint(request: *const protocol.JsonObject, name: []const u8) ?shape_edit.Point {
    const object = protocol.objectFieldObject(request, name) orelse return null;
    return .{
        .x = protocol.numberField(object, "x") orelse return null,
        .y = protocol.numberField(object, "y") orelse return null,
    };
}

fn parseFill(request: *const protocol.JsonObject) ?shape_edit.Fill {
    const object = protocol.objectFieldObject(request, "fill") orelse return null;
    const enabled = protocol.boolField(object, "enabled") orelse return null;
    const color = protocol.stringField(object, "color") orelse return null;
    const opacity = protocol.numberField(object, "opacity") orelse return null;
    if (!edit_validation.validHexColor(color) or !std.math.isFinite(opacity) or opacity < 0 or opacity > 1) return null;
    return .{ .enabled = enabled, .color = color, .opacity = opacity };
}

fn parseStroke(request: *const protocol.JsonObject) ?shape_edit.Stroke {
    const object = protocol.objectFieldObject(request, "stroke") orelse return null;
    const enabled = protocol.boolField(object, "enabled") orelse return null;
    const color = protocol.stringField(object, "color") orelse return null;
    const width = protocol.numberField(object, "width") orelse return null;
    const style = std.meta.stringToEnum(shape_edit.StrokeStyle, protocol.stringField(object, "style") orelse return null) orelse return null;
    if (!edit_validation.validHexColor(color) or !std.math.isFinite(width) or width <= 0) return null;
    return .{ .enabled = enabled, .color = color, .width = width, .style = style };
}

/// A paint of the editor snapshot as an edit writes it.
fn editorFill(fill: anytype) shape_edit.Fill {
    return .{ .enabled = fill.enabled, .color = fill.color, .opacity = fill.opacity };
}

fn editorStroke(stroke: anytype) shape_edit.Stroke {
    return .{ .enabled = stroke.enabled, .color = stroke.color, .width = stroke.width, .style = stroke.style };
}
