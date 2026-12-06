const std = @import("std");
const core = @import("core");

const app = @import("../../app.zig");
const analysis_snapshot = @import("../snapshot.zig");
const module_loader = @import("../../modules/loader.zig");
const protocol = @import("../protocol.zig");
const lsp_state = @import("../state.zig");

const ProjectFacts = analysis_snapshot.ProjectFacts;
const LayoutOutput = analysis_snapshot.LayoutOutput;

pub const Context = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    documents: *lsp_state.DocumentStore,
    provider: *lsp_state.AnalysisProvider,
    responses: *lsp_state.ResponseStore,
};

pub fn result(ctx: *Context, params: ?protocol.JsonValue) ![]const u8 {
    const doc_path = try protocol.docPathFromParams(ctx.allocator, params);
    defer if (doc_path) |path| ctx.allocator.free(path);

    const snapshot = blk: {
        if (doc_path) |path| break :blk try ctx.provider.forDocument(path);
        break :blk ctx.provider.current;
    } orelse return try emptyJson(ctx.allocator);

    if (snapshot.generation == ctx.documents.generation) {
        if (snapshot.layout_output) |*layout| {
            const report = try conflictsJsonFromOutput(ctx.allocator, layout);
            errdefer ctx.allocator.free(report);
            try ctx.responses.store(ctx.allocator, snapshot, report);
            return report;
        }
    }

    var overlay = module_loader.SourceOverlay.init(ctx.allocator);
    defer overlay.deinit();
    try ctx.documents.fillOverlay(&overlay);

    const report = conflictsJson(
        ctx.io,
        ctx.allocator,
        &snapshot.project,
        &overlay,
    ) catch {
        if (try ctx.responses.cloneForEntry(ctx.allocator, snapshot.project.entry_path)) |cached| return cached;
        return try emptyJson(ctx.allocator);
    };
    errdefer ctx.allocator.free(report);
    try ctx.responses.store(ctx.allocator, snapshot, report);
    return report;
}

pub fn conflictsJson(
    io: std.Io,
    allocator: std.mem.Allocator,
    project: *const ProjectFacts,
    overlay: *module_loader.SourceOverlay,
) ![]const u8 {
    if (project.render_cache_dir == null) return try emptyJson(allocator);
    var request = app.SourceRequest.forProject(project, null);
    request.overlay = overlay;
    return try app.layoutConflictReportJson(io, allocator, request, null);
}

pub fn conflictsJsonFromOutput(allocator: std.mem.Allocator, layout: *const LayoutOutput) ![]const u8 {
    return try allocator.dupe(u8, layout.conflicts_json);
}

pub const emptyJson = core.layout.conflicts.emptyJson;
