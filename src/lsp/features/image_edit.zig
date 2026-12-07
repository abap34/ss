const std = @import("std");
const core = @import("core");
const editor_edit = @import("../../editor/edit.zig");
const edit_response = @import("edit/response.zig");
const edit_validation = @import("edit/validation.zig");
const protocol = @import("../protocol.zig");
const lsp_state = @import("../state.zig");
const utils = @import("utils");

pub const Context = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    documents: *lsp_state.DocumentStore,
    active_editor_paths: *const std.StringHashMap(void),
    provider: *lsp_state.AnalysisProvider,
};

/// Inserts `image!("<source>")` on a page. The client has already written the
/// asset; `source` is its path relative to the project's asset base directory.
pub fn insertResult(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    const request = params orelse return try edit_response.statusJson(ctx.allocator, .unsupported, "Missing image insertion request.");
    if (request != .object) return try edit_response.statusJson(ctx.allocator, .unsupported, "Invalid image insertion request.");
    const request_object = &request.object;
    const doc_path = try protocol.docPathFromParams(ctx.allocator, params) orelse
        return try edit_response.statusJson(ctx.allocator, .unsupported, "Missing source document.");
    defer ctx.allocator.free(doc_path);
    if (!ctx.active_editor_paths.contains(doc_path)) {
        return try edit_response.statusJson(ctx.allocator, .unsupported, "The WYSIWYG editor is not active for this document.");
    }
    const snapshot = try ctx.provider.forDocument(doc_path) orelse
        return try edit_response.statusJson(ctx.allocator, .unsupported, "No compiler snapshot is available.");
    const layout = if (snapshot.layout_output) |*value| value else return try edit_response.statusJson(ctx.allocator, .stale, edit_response.build_diagnostics_message);
    const editor = if (layout.editor) |*value| value else return try edit_response.statusJson(ctx.allocator, .unsupported, "The WYSIWYG editor is not active.");
    const requested_id = protocol.stringField(request_object, "snapshot_id") orelse "";
    if (requested_id.len == 0 or
        !std.mem.eql(u8, editor.model.snapshot_id, requested_id) or
        snapshot.generation != ctx.documents.generation)
    {
        return try edit_response.statusJson(ctx.allocator, .stale, "The document changed before the image was inserted.");
    }
    const requested_page_id = protocol.intField(request_object, "page_id") orelse -1;
    if (requested_page_id < 0 or requested_page_id > std.math.maxInt(core.NodeId)) {
        return try edit_response.statusJson(ctx.allocator, .unsupported, "Missing target page.");
    }
    const page_id: core.NodeId = @intCast(requested_page_id);
    const target = editor.model.pageEditingTarget(page_id) orelse
        return try edit_response.statusJson(ctx.allocator, .unsupported, "This page does not support image insertion.");
    const page = pageForId(layout.report.pages, page_id) orelse
        return try edit_response.statusJson(ctx.allocator, .stale, "The target page no longer exists.");
    const image_source = protocol.stringField(request_object, "source") orelse
        return try edit_response.statusJson(ctx.allocator, .rejected, "Missing image path.");
    if (!editor_edit.image.validPathLiteral(image_source)) {
        return try edit_response.statusJson(ctx.allocator, .rejected, "The image path must be relative and must not contain quotes, backslashes, or control characters.");
    }
    const bounds_object = protocol.objectFieldObject(request_object, "bounds") orelse
        return try edit_response.statusJson(ctx.allocator, .rejected, "Missing image bounds.");
    const bounds = parseBounds(bounds_object) orelse
        return try edit_response.statusJson(ctx.allocator, .rejected, "Invalid image bounds.");
    if (!validBounds(bounds, page.width, page.height)) {
        return try edit_response.statusJson(ctx.allocator, .rejected, "Image bounds must be finite, positive, and inside the page.");
    }
    var owned_source: ?[]u8 = null;
    defer if (owned_source) |source| ctx.allocator.free(source);
    const source = ctx.documents.sourceForPath(target.path) orelse blk: {
        owned_source = utils.fs.readFileAlloc(ctx.io, ctx.allocator, target.path) catch
            return try edit_response.statusJson(ctx.allocator, .unsupported, "The target source document is unavailable.");
        const module = snapshot.moduleForPath(target.path) orelse
            return try edit_response.statusJson(ctx.allocator, .stale, "The target source module changed.");
        if (!std.mem.eql(u8, owned_source.?, module.source)) {
            return try edit_response.statusJson(ctx.allocator, .stale, "The target source document changed on disk.");
        }
        break :blk owned_source.?;
    };
    var result = (try editor_edit.image.insert(
        ctx.allocator,
        source,
        target.page,
        target.first_constraint_start,
        target.image_binding,
        image_source,
        bounds,
    )) orelse return try edit_response.statusJson(ctx.allocator, .unsupported, "The page insertion point could not be located.");
    defer result.deinit(ctx.allocator);

    const uri = try protocol.uriFromPath(ctx.allocator, target.path);
    defer ctx.allocator.free(uri);
    return edit_response.workspaceEditJson(
        ctx.allocator,
        uri,
        source,
        result.edits,
        target.path,
        page_id,
        target.image_binding,
    );
}

fn parseBounds(object: *const protocol.JsonObject) ?editor_edit.image.Bounds {
    return .{
        .x = protocol.numberField(object, "x") orelse return null,
        .y = protocol.numberField(object, "y") orelse return null,
        .width = protocol.numberField(object, "width") orelse return null,
        .height = protocol.numberField(object, "height") orelse return null,
    };
}

const validBounds = edit_validation.validBounds;

const pageForId = edit_validation.pageForId;
