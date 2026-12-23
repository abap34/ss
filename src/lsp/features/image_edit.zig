const editor_edit = @import("../../editor/edit.zig");
const edit_request = @import("edit/request.zig");
const protocol = @import("../protocol.zig");

/// Inserts `image!("<source>")` on a page. The client has already written the
/// asset; `source` is its path relative to the project's asset base directory.
pub fn insertResult(ctx: *edit_request.Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the image was inserted.", insert);
}

fn insert(request: *edit_request.Request) ![]const u8 {
    const target = try request.insertionPage();
    const image_source = protocol.stringField(request.fields, "source") orelse
        return request.refuse(.rejected, "Missing image path.");
    if (!editor_edit.image.validPathLiteral(image_source)) {
        return request.refuse(.rejected, "The image path must be relative and must not contain quotes, backslashes, or control characters.");
    }
    const bounds = try request.boundsField(target.page);

    const page = target.editing;
    const source = try request.source(page.path);
    var result = (try editor_edit.image.insert(
        request.allocator,
        source,
        page.page,
        page.first_constraint_start,
        page.image_binding,
        image_source,
        bounds,
    )) orelse return request.missingInsertionPoint();
    defer result.deinit(request.allocator);
    return request.respond(page.path, source, result.edits, .{
        .path = page.path,
        .page_id = page.page_id,
        .binding = page.image_binding,
    });
}
