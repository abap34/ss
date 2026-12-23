const std = @import("std");
const core = @import("core");

const editor_edit = @import("../../editor/edit.zig");
const edit_relations = @import("edit/relations.zig");
const edit_request = @import("edit/request.zig");
const edit_width = @import("edit/width.zig");
const protocol = @import("../protocol.zig");
const utils = @import("utils");

pub const GeneratedEditMode = editor_edit.generated.Mode;
pub const GeneratedConstraintReplacement = editor_edit.generated.Replacement;
pub const GeneratedEdit = editor_edit.generated.Edit;

pub fn result(ctx: *edit_request.Context, params: ?protocol.JsonValue) ![]const u8 {
    const profile_start = utils.profile.start();
    defer utils.profile.recordGeneratedEdit(.request, profile_start);
    return edit_request.answer(ctx, params, "The document changed before the edit was applied.", editLayout);
}

fn editLayout(request: *edit_request.Request) ![]const u8 {
    const node_id = try protocol.requiredU32Field(request.fields, "node_id");
    const editing = request.model.editingTarget(node_id) orelse
        return request.refuse(.unsupported, "This placement has no binding on the page that the editor can edit.");
    try request.requirePage(editing.page_id);
    const path = editing.path;
    const binding = editing.binding;
    const binding_required = editing.binding_required;
    const page_span = editing.page;
    const source = try request.source(path);

    const from = editBounds(request.fields, "from_bounds") orelse
        return request.refuse(.unsupported, "Invalid initial bounds.");
    const to = editBounds(request.fields, "to_bounds") orelse
        return request.refuse(.unsupported, "Invalid target bounds.");
    const mode = std.meta.stringToEnum(GeneratedEditMode, protocol.stringField(request.fields, "mode") orelse "absolute") orelse
        return request.refuse(.unsupported, "Unknown layout edit mode.");
    const introduction: ?editor_edit.BindingIntroduction = if (binding_required) editing.binding_introduction else null;

    var edit_result = if (mode == .width) blk: {
        const page = try request.page(editing.page_id);
        const object = request.layout.report.objectById(node_id) orelse
            return request.refuse(.stale, "The placement no longer exists.");
        if (object.page_id != page.id) {
            return request.refuse(.stale, "The placement is no longer on this page.");
        }
        if (to.width < editing.minimum_width or
            object.x < 0 or @as(f64, object.x) + to.width > page.width)
        {
            return request.refuse(.rejected, edit_width.invalid_width_message);
        }
        const existing_update = try edit_width.existingUpdate(
            request.allocator,
            source,
            path,
            page_span,
            binding,
        );
        break :blk (try editor_edit.componentWidth(
            request.allocator,
            source,
            page_span,
            binding,
            to.width,
            existing_update,
            introduction,
        )) orelse
            return request.missingInsertionPoint();
    } else if (mode == .relative) blk: {
        if (binding_required) {
            return request.refuse(.unsupported, "Set an absolute position before keeping this placement's relations.");
        }
        const adjustments = try edit_relations.collect(request.allocator, &request.layout.report, request.model, path, node_id, binding, page_span, to.x - from.x, to.y - from.y);
        defer request.allocator.free(adjustments);
        break :blk (try editor_edit.relativePosition(request.allocator, source, page_span, adjustments)) orelse
            return request.missingInsertionPoint();
    } else blk: {
        const updates = try edit_relations.existingUpdates(request.allocator, &request.layout.report, node_id, path, page_span);
        defer request.allocator.free(updates);
        break :blk (try editor_edit.absolutePosition(
            request.allocator,
            source,
            page_span,
            binding,
            to.x,
            to.y,
            updates,
            introduction,
        )) orelse
            return request.missingInsertionPoint();
    };
    defer edit_result.deinit(request.allocator);
    if (mode != .width) {
        if (edit_width.heldByMove(&request.layout.report, node_id, to.x - from.x, to.y - from.y, mode == .relative)) |held| {
            if (!try editor_edit.holdWidth(request.allocator, source, page_span, binding, held, &edit_result))
                return request.missingInsertionPoint();
        }
    }

    // Applying the generated edit triggers the authoritative analysis and
    // layout pass. Running it here as a preflight would evaluate the document
    // twice for every pointer gesture.
    const edited_source = try editor_edit.applyEdits(request.allocator, source, edit_result.edits);
    defer request.allocator.free(edited_source);
    const dimensions_unchanged =
        @abs(to.width - from.width) <= @as(f64, core.layout.graph.ConstraintTolerance) and
        @abs(to.height - from.height) <= @as(f64, core.layout.graph.ConstraintTolerance);
    const replacements = if (!binding_required and mode != .width and dimensions_unchanged)
        try fastConstraintReplacements(
            request.allocator,
            &request.layout.report,
            source,
            path,
            page_span,
            node_id,
            edit_result.edits,
        )
    else
        try request.allocator.alloc(GeneratedConstraintReplacement, 0);
    defer request.allocator.free(replacements);
    const generated = GeneratedEdit{
        .path = path,
        .base_source = source,
        .source = edited_source,
        .base_generation = request.snapshot.generation,
        .base_snapshot_id = request.model.snapshot_id,
        .node_id = node_id,
        .page_id = editing.page_id,
        .mode = mode,
        .replacements = replacements,
    };
    try request.ctx.on_generated(request.ctx.generated_context, &generated);
    return request.respond(path, source, edit_result.edits, null);
}

/// Bounds before or after the edit; null when a number is missing or not
/// finite.
fn editBounds(fields: *const protocol.JsonObject, name: []const u8) ?editor_edit.Bounds {
    const object = protocol.objectFieldObject(fields, name) orelse return null;
    const bounds = edit_request.parseBounds(object) orelse return null;
    for ([_]f64{ bounds.x, bounds.y, bounds.width, bounds.height }) |value| if (!std.math.isFinite(value)) return null;
    return bounds;
}

fn fastConstraintReplacements(
    allocator: std.mem.Allocator,
    report: *const core.layout.conflicts.Report,
    source: []const u8,
    path: []const u8,
    page_span: utils.source.ByteSpan,
    node_id: core.NodeId,
    edits: []const editor_edit.TextEdit,
) ![]GeneratedConstraintReplacement {
    var replacements = std.ArrayList(GeneratedConstraintReplacement).empty;
    errdefer replacements.deinit(allocator);

    for (edits) |edit| {
        if (edit.end < edit.start or edit.end > source.len) return discardConstraintReplacements(allocator, &replacements);
        const previous_text = source[edit.start..edit.end];
        if (std.mem.eql(u8, previous_text, edit.text)) continue;
        const parsed_previous = editor_edit.generated.parseNumericOffset(previous_text) orelse
            return discardConstraintReplacements(allocator, &replacements);
        const parsed_replacement = editor_edit.generated.parseNumericOffset(edit.text) orelse
            return discardConstraintReplacements(allocator, &replacements);
        if (!std.math.isFinite(parsed_previous) or
            !std.math.isFinite(parsed_replacement) or
            @abs(parsed_replacement) > std.math.floatMax(f32))
        {
            return discardConstraintReplacements(allocator, &replacements);
        }

        var matched: ?core.layout.conflicts.Relation = null;
        for (report.relations) |relation| {
            if (relation.kind != .explicit or
                relation.constraint_index == null or
                relation.target_node != node_id or
                relation.role != .position)
            {
                continue;
            }
            const location = relation.location orelse continue;
            if (!std.mem.eql(u8, location.path, path) or
                location.start < page_span.start or
                location.end > page_span.end)
            {
                continue;
            }
            const syntax = relation.syntax orelse continue;
            const offset_span = syntax.offset orelse blk: {
                const anchor = syntax.source orelse continue;
                break :blk utils.source.ByteSpan{ .start = anchor.end, .end = anchor.end };
            };
            if (offset_span.start != edit.start or offset_span.end != edit.end) continue;
            if (matched != null) return discardConstraintReplacements(allocator, &replacements);
            matched = relation;
        }
        const relation = matched orelse return discardConstraintReplacements(allocator, &replacements);
        const constraint_index = relation.constraint_index.?;
        for (replacements.items) |replacement| {
            if (replacement.index == constraint_index) return discardConstraintReplacements(allocator, &replacements);
        }
        const literal_scale = numericLiteralScale(
            source,
            relation.syntax.?,
            .{ .start = edit.start, .end = edit.end },
            previous_text,
            parsed_previous,
            relation.offset,
        ) orelse return discardConstraintReplacements(allocator, &replacements);
        const semantic_offset = parsed_replacement * literal_scale;
        if (!std.math.isFinite(semantic_offset) or @abs(semantic_offset) > std.math.floatMax(f32)) {
            return discardConstraintReplacements(allocator, &replacements);
        }
        const new_offset: f32 = @floatCast(semantic_offset);
        if (!std.math.isFinite(new_offset)) return discardConstraintReplacements(allocator, &replacements);
        try replacements.append(allocator, .{
            .index = constraint_index,
            .expected = .{
                .page_id = relation.page_id,
                .target_node = relation.target_node,
                .target_anchor = relation.target_anchor,
                .source = relation.source,
                .offset = relation.offset,
                .origin = relation.origin,
                .role = relation.role,
                .scope_depth = relation.scope_depth,
                .from_update = relation.from_update,
            },
            .offset_span = .{ .start = edit.start, .end = edit.end },
            .new_length = edit.text.len,
            .literal_scale = @floatCast(literal_scale),
            .new_offset = new_offset,
        });
    }

    if (replacements.items.len == 0) {
        replacements.deinit(allocator);
        return try allocator.alloc(GeneratedConstraintReplacement, 0);
    }
    return try replacements.toOwnedSlice(allocator);
}

fn emptyConstraintReplacements(allocator: std.mem.Allocator) ![]GeneratedConstraintReplacement {
    return try allocator.alloc(GeneratedConstraintReplacement, 0);
}

fn discardConstraintReplacements(
    allocator: std.mem.Allocator,
    replacements: *std.ArrayList(GeneratedConstraintReplacement),
) ![]GeneratedConstraintReplacement {
    replacements.deinit(allocator);
    replacements.* = .empty;
    return try emptyConstraintReplacements(allocator);
}

fn numericLiteralScale(
    source: []const u8,
    syntax: core.layout.conflicts.ConstraintSyntax,
    offset_span: utils.source.ByteSpan,
    previous_text: []const u8,
    parsed_previous: f64,
    evaluated_offset: f32,
) ?f64 {
    const tolerance = @as(f64, core.layout.graph.ConstraintTolerance);
    const evaluated = @as(f64, evaluated_offset);
    if (@abs(parsed_previous) <= tolerance and @abs(evaluated) <= tolerance) {
        const trimmed = std.mem.trim(u8, previous_text, " \t\r\n");
        if (trimmed.len != 0 and (trimmed[0] == '-' or trimmed[0] == '+')) return 1;
        const source_span = syntax.source orelse return 1;
        if (source_span.end > offset_span.start or offset_span.start > source.len) return null;
        const operator = std.mem.trim(u8, source[source_span.end..offset_span.start], " \t\r\n");
        if (operator.len == 0) return 1;
        return switch (operator[operator.len - 1]) {
            '-' => -1,
            '+' => 1,
            else => null,
        };
    }
    if (@abs(parsed_previous - evaluated) <= tolerance) return 1;
    if (@abs(-parsed_previous - evaluated) <= tolerance) return -1;
    return null;
}
