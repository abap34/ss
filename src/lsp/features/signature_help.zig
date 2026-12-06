const std = @import("std");

const analysis_snapshot = @import("../snapshot.zig");
const lsp_state = @import("../state.zig");
const protocol = @import("../protocol.zig");
const query_budget = @import("../query_budget.zig");

pub const Context = struct {
    allocator: std.mem.Allocator,
    provider: *lsp_state.AnalysisProvider,
    documents: *lsp_state.DocumentStore,
};

pub fn result(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    ctx.provider.beginQuery(query_budget.signature_help_ms);
    var position = try lsp_state.requestPosition(ctx.allocator, ctx.documents, params) orelse return nullJson(ctx.allocator);
    defer position.deinit(ctx.allocator);
    const snapshot = try ctx.provider.forDocument(position.doc_path) orelse return nullJson(ctx.allocator);
    if (!lsp_state.featureEnabledForAnalysis(snapshot)) return nullJson(ctx.allocator);
    var help = try analysis_snapshot.signatureHelpAt(ctx.allocator, snapshot, .{
        .path = position.doc_path,
        .source = position.source,
        .line_index = ctx.documents.indexForPath(position.doc_path),
        .offset = position.offset,
    }, ctx.provider.query_options.?) orelse return nullJson(ctx.allocator);
    defer help.deinit(ctx.allocator);
    return json(ctx.allocator, help);
}

pub fn nullJson(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.dupe(u8, "null");
}

pub fn json(allocator: std.mem.Allocator, help: analysis_snapshot.SignatureHelp) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"signatures\":[{\"label\":");
    try protocol.appendJsonString(allocator, &out, help.label);
    if (help.documentation.len != 0) {
        try out.appendSlice(allocator, ",\"documentation\":");
        try protocol.appendJsonString(allocator, &out, help.documentation);
    }
    try out.appendSlice(allocator, ",\"parameters\":[");
    for (help.parameters, 0..) |range, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.print(allocator, "{{\"label\":[{d},{d}]}}", .{ range[0], range[1] });
    }
    try out.appendSlice(allocator, "]");
    if (help.active_parameter) |active| try out.print(allocator, ",\"activeParameter\":{d}", .{active});
    try out.appendSlice(allocator, "}],\"activeSignature\":0");
    if (help.active_parameter) |active| try out.print(allocator, ",\"activeParameter\":{d}", .{active});
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}
