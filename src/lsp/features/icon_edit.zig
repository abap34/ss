const std = @import("std");
const core = @import("core");

const editor_edit = @import("../../editor/edit.zig");
const icon_catalog = @import("../../editor/icons.zig");
const edit_request = @import("edit/request.zig");
const edit_response = @import("edit/response.zig");
const edit_validation = @import("edit/validation.zig");
const protocol = @import("../protocol.zig");

pub fn catalogResult(allocator: std.mem.Allocator, params: ?protocol.JsonValue) ![]const u8 {
    const request = params orelse return try icon_catalog.catalogJson(allocator, "", .all, "all", 0);
    if (request != .object) return try icon_catalog.catalogJson(allocator, "", .all, "all", 0);
    const query = protocol.stringField(&request.object, "query") orelse "";
    const style_text = protocol.stringField(&request.object, "style") orelse "all";
    const category = protocol.stringField(&request.object, "category") orelse "all";
    const filter = icon_catalog.parseFilter(style_text) orelse .all;
    const raw_offset = protocol.intField(&request.object, "offset") orelse 0;
    const offset = std.math.cast(usize, raw_offset) orelse 0;
    return icon_catalog.catalogJson(allocator, query, filter, category, offset) catch |err| switch (err) {
        error.QueryTooLong => edit_response.statusJson(allocator, .rejected, "The icon query is too long."),
        error.InvalidCategory => edit_response.statusJson(allocator, .rejected, "The icon category is invalid."),
        else => return err,
    };
}

pub fn insertResult(ctx: *edit_request.Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the icon was inserted.", insert);
}

fn insert(request: *edit_request.Request) ![]const u8 {
    const target = try request.insertionPage();
    const requested_source = protocol.stringField(request.fields, "source") orelse
        return request.refuse(.rejected, "Missing icon identifier.");
    const spec = core.fontawesome.parseSource(requested_source) orelse
        return request.refuse(.rejected, "Invalid icon identifier.");
    if (!core.fontawesome.contains(spec)) {
        return request.refuse(.rejected, "The icon is not present in the bundled collection.");
    }
    const canonical_source = try core.fontawesome.canonicalSource(request.allocator, spec);
    defer request.allocator.free(canonical_source);
    const bounds = try request.boundsField(target.page);
    const color = protocol.stringField(request.fields, "color") orelse
        return request.refuse(.rejected, "Missing icon color.");
    if (!edit_validation.validHexColor(color)) return request.refuse(.rejected, "Invalid icon color.");

    const page = target.editing;
    const source = try request.source(page.path);
    var result = (try editor_edit.icon.insert(
        request.allocator,
        source,
        page.page,
        page.first_constraint_start,
        page.icon_binding,
        canonical_source,
        bounds,
        color,
    )) orelse return request.missingInsertionPoint();
    defer result.deinit(request.allocator);
    return request.respond(page.path, source, result.edits, .{
        .path = page.path,
        .page_id = page.page_id,
        .binding = page.icon_binding,
    });
}
