const std = @import("std");
const protocol = @import("../../protocol.zig");
const utils = @import("utils");

pub const build_diagnostics_message = "The current source cannot be built. See the WYSIWYG build diagnostics.";

pub const schema_version = 2;

pub const Status = enum { ok, stale, unsupported, rejected };

fn appendHeader(allocator: std.mem.Allocator, out: *std.ArrayList(u8), status: Status) !void {
    try out.appendSlice(allocator, "{\"schema\":");
    try protocol.appendInt(allocator, out, schema_version);
    try out.appendSlice(allocator, ",\"kind\":\"ss-edit-result\",\"status\":");
    try protocol.appendJsonString(allocator, out, @tagName(status));
}

pub fn statusJson(allocator: std.mem.Allocator, status: Status, message: ?[]const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try appendHeader(allocator, &out, status);
    if (message) |text| {
        try out.appendSlice(allocator, ",\"message\":");
        try protocol.appendJsonString(allocator, &out, text);
    }
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

pub fn workspaceEditJson(
    allocator: std.mem.Allocator,
    uri: []const u8,
    source: []const u8,
    edits: anytype,
    path: []const u8,
    page_id: u32,
    binding: []const u8,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try appendWorkspaceEdit(allocator, &out, uri, source, edits);
    try out.appendSlice(allocator, ",\"selection\":{\"path\":");
    try protocol.appendJsonString(allocator, &out, path);
    try out.appendSlice(allocator, ",\"page_id\":");
    try protocol.appendInt(allocator, &out, page_id);
    try out.appendSlice(allocator, ",\"binding\":");
    try protocol.appendJsonString(allocator, &out, binding);
    try out.appendSlice(allocator, "}}");
    return try out.toOwnedSlice(allocator);
}

pub fn workspaceEditOnlyJson(
    allocator: std.mem.Allocator,
    uri: []const u8,
    source: []const u8,
    edits: anytype,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try appendWorkspaceEdit(allocator, &out, uri, source, edits);
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

fn appendWorkspaceEdit(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    uri: []const u8,
    source: []const u8,
    edits: anytype,
) !void {
    const source_index = try utils.source.LineIndex.init(allocator, source);
    defer source_index.deinit(allocator);
    try appendHeader(allocator, out, .ok);
    try out.appendSlice(allocator, ",\"workspace_edit\":{\"changes\":{");
    try protocol.appendJsonString(allocator, out, uri);
    try out.appendSlice(allocator, ":[");
    for (edits, 0..) |edit, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"range\":");
        try protocol.appendRange(allocator, out, protocol.rangeFromOffsets(source_index, edit.start, edit.end));
        try out.appendSlice(allocator, ",\"newText\":");
        try protocol.appendJsonString(allocator, out, edit.text);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}}");
}
