const std = @import("std");
const project_config = @import("project");
const catalog = @import("model").catalog;
const utils = @import("utils");

const analysis_snapshot = @import("../snapshot.zig");
const protocol = @import("../protocol.zig");
const lsp_state = @import("../state.zig");

const ProjectFacts = analysis_snapshot.ProjectFacts;

pub const Context = struct {
    allocator: std.mem.Allocator,
    provider: *lsp_state.AnalysisProvider,
};

pub fn result(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    if (try protocol.docPathFromParams(ctx.allocator, params)) |doc_path| {
        defer ctx.allocator.free(doc_path);
        const snapshot = try ctx.provider.forDocument(doc_path) orelse return try json(ctx.allocator, null);
        return try json(ctx.allocator, &snapshot.project);
    }
    return try json(ctx.allocator, if (ctx.provider.current) |snapshot| &snapshot.project else null);
}

/// The schema of `ss-project-info`, the result of `ss/projectInfo`: the
/// project the language server analyzes for a document, or only the header
/// when there is none.
pub const info_schema_version = 1;

/// The schema of `ss-project-settings`, the result of `ss/projectSettings`.
pub const settings_schema_version = 2;

pub fn json(allocator: std.mem.Allocator, project: ?*const ProjectFacts) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":");
    try protocol.appendInt(allocator, &out, info_schema_version);
    try out.appendSlice(allocator, ",\"kind\":\"ss-project-info\"");
    if (project) |facts| {
        try out.appendSlice(allocator, ",\"entry_path\":");
        try protocol.appendJsonString(allocator, &out, facts.entry_path);
        try out.appendSlice(allocator, ",\"asset_base_dir\":");
        try protocol.appendJsonString(allocator, &out, facts.asset_base_dir);
        try out.appendSlice(allocator, ",\"local_modules\":[");
        for (facts.module_paths, 0..) |path, i| {
            if (i != 0) try out.append(allocator, ',');
            try protocol.appendJsonString(allocator, &out, path);
        }
        try out.append(allocator, ']');
        try out.appendSlice(allocator, ",\"settings\":");
        try appendSettings(allocator, &out, facts.lsp, facts.wysiwyg, facts.page_guide, facts.paste_image);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

pub fn settingsResult(allocator: std.mem.Allocator, io: std.Io, params: ?protocol.JsonValue) ![]const u8 {
    var project_file: ?[]const u8 = null;
    if (params) |value| {
        if (value != .object) return error.InvalidParams;
        if (value.object.get("project_file")) |field| {
            if (field != .null) {
                if (field != .string or !std.fs.path.isAbsolute(field.string) or
                    std.mem.indexOfScalar(u8, field.string, 0) != null) return error.InvalidParams;
                project_file = field.string;
            }
        }
    }
    var config: ?project_config.Config = null;
    defer if (config) |*value| value.deinit(allocator);
    var failure: ?anyerror = null;
    if (project_file) |path| {
        config = project_config.loadFile(allocator, io, path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => blk: {
                failure = err;
                break :blk null;
            },
        };
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":");
    try protocol.appendInt(allocator, &out, settings_schema_version);
    try out.appendSlice(allocator, ",\"kind\":\"ss-project-settings\",\"entry_path\":");
    if (config) |value| try protocol.appendJsonString(allocator, &out, value.entry) else try out.appendSlice(allocator, "null");
    try out.appendSlice(allocator, ",\"settings\":");
    try appendSettings(
        allocator,
        &out,
        if (config) |value| value.lsp else .{},
        if (config) |value| value.wysiwyg else .{},
        if (config) |value| value.page_guide else .{},
        if (config) |value| value.paste_image else .{},
    );
    if (failure) |err| {
        var reason: [256]u8 = undefined;
        var message_buf: [512]u8 = undefined;
        const config_failure = catalog.projectFileError(&message_buf, err, project_file.?, utils.err.formatErrorReason(&reason, err));
        try out.appendSlice(allocator, ",\"error\":{\"code\":");
        try protocol.appendJsonString(allocator, &out, @tagName(config_failure.code));
        try out.appendSlice(allocator, ",\"message\":");
        try protocol.appendJsonString(allocator, &out, config_failure.message);
        try out.append(allocator, '}');
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn appendSettings(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    lsp: project_config.LspConfig,
    wysiwyg: project_config.WysiwygConfig,
    page_guide: project_config.PageGuideConfig,
    paste_image: project_config.PasteImageConfig,
) !void {
    try out.appendSlice(allocator, "{\"lsp\":");
    try appendSettingsGroup(allocator, out, lsp);
    try out.appendSlice(allocator, ",\"wysiwyg\":");
    try appendSettingsGroup(allocator, out, wysiwyg);
    try out.appendSlice(allocator, ",\"page_guide\":");
    try appendSettingsGroup(allocator, out, page_guide);
    try out.appendSlice(allocator, ",\"paste_image\":{\"path\":");
    try protocol.appendJsonString(allocator, out, paste_image.path);
    try out.appendSlice(allocator, "}}");
}

fn appendSettingsGroup(allocator: std.mem.Allocator, out: *std.ArrayList(u8), settings: anytype) !void {
    try out.append(allocator, '{');
    inline for (comptime std.meta.fieldNames(@TypeOf(settings)), 0..) |field_name, i| {
        if (i != 0) try out.append(allocator, ',');
        try protocol.appendJsonString(allocator, out, field_name);
        try out.append(allocator, ':');
        try protocol.appendBool(allocator, out, @field(settings, field_name));
    }
    try out.append(allocator, '}');
}
