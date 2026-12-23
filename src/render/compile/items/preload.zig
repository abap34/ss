//! Artifacts that render items need before drawing (LaTeX, raster, icon and
//! PDF conversions): collecting them from prepared pages, batching LaTeX, and
//! producing them in parallel.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const render_resources = @import("render_resources");
const fingerprint = @import("../fingerprint.zig");
const latex_document = @import("../latex.zig");
const latex_references = @import("../latex_references.zig");
const artifacts = @import("../artifacts.zig");
const hashString = fingerprint.hashString;
const cache_versions = @import("../cache_versions.zig");
const Allocator = std.mem.Allocator;
const LatexEngine = core.latex_config.LatexEngine;
const native_artifact_cache_version = cache_versions.native_artifacts;
const items = @import("../items.zig");
const diagnostics = @import("diagnostics.zig");
const assets = @import("assets.zig");
const DrawContext = items.DrawContext;
const artifactContext = items.artifactContext;
const CommandFailure = items.CommandFailure;
const Options = items.Options;
const ObjectCommand = items.ObjectCommand;
const Progress = items.Progress;
const RenderDiagnosticTarget = diagnostics.RenderDiagnosticTarget;
const preparedObjectDiagnosticTarget = diagnostics.preparedObjectDiagnosticTarget;
const objectDiagnosticTarget = diagnostics.objectDiagnosticTarget;
const targetWithContentSpan = diagnostics.targetWithContentSpan;
const addPreloadRenderDiagnostic = diagnostics.addPreloadRenderDiagnostic;
const isPdfAssetOp = assets.isPdfAssetOp;

pub const LatexFragmentKind = latex_document.FragmentKind;

pub const PreloadTask = union(enum) {
    latex: LatexPreload,
    icon: IconPreload,
    vector_pdf: VectorPdfPreload,
    raster: RasterPreload,
};

const LatexPreload = struct {
    source: []const u8,
    preamble: []const u8,
    engine: LatexEngine,
    kind: LatexFragmentKind,
    target: RenderDiagnosticTarget = .{},

    fn clone(self: LatexPreload, allocator: Allocator) !LatexPreload {
        var result = self;
        result.source = try allocator.dupe(u8, self.source);
        errdefer allocator.free(result.source);
        result.preamble = try allocator.dupe(u8, self.preamble);
        return result;
    }
};

const RasterPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

const IconPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

const VectorPdfPreload = struct {
    source: []const u8,
    target: RenderDiagnosticTarget = .{},
};

pub fn commandUsesLatex(command: ObjectCommand) bool {
    if (command.render.kind() == .latex) return true;
    for (command.asset_deps) |dependency| switch (dependency.kind) {
        .inline_math, .display_math, .latex_body => return true,
        else => {},
    };
    return false;
}

const LatexBatchEntry = struct {
    task_index: usize,
    source: []const u8,
    preamble: []const u8,
    engine: LatexEngine,
    kind: LatexFragmentKind,
    out: []u8,
};

const LatexBatchGroup = struct {
    key: []u8,
    entries: std.ArrayList(LatexBatchEntry) = .empty,

    fn deinit(self: *LatexBatchGroup, allocator: Allocator) void {
        allocator.free(self.key);
        for (self.entries.items) |entry| allocator.free(entry.out);
        self.entries.deinit(allocator);
    }
};

pub fn buildPreparedObjectLookup(
    allocator: Allocator,
    pages: *const core.prepared.PreparedPages,
) !std.AutoHashMap(core.NodeId, *const core.prepared.PreparedObject) {
    var lookup = std.AutoHashMap(core.NodeId, *const core.prepared.PreparedObject).init(allocator);
    errdefer lookup.deinit();

    for (pages.pages) |*page| {
        for (page.objects) |*object| {
            try lookup.put(object.node_id, object);
        }
    }
    return lookup;
}

pub fn preloadPreparedPageArtifacts(
    allocator: Allocator,
    io: std.Io,
    state: *core.DocumentState,
    pages: *const core.prepared.PreparedPages,
    options: Options,
    references: ?*latex_references.Cache,
    progress: ?Progress,
) !void {
    try createRenderCacheDirectory(io, state, options.cache_dir);
    const asset_cache_dir = try utils.render_cache.nativePath(allocator, options.cache_dir);
    defer allocator.free(asset_cache_dir);
    try createRenderCacheDirectory(io, state, asset_cache_dir);

    var local_resource_cache = render_resources.SourceCache.init(allocator, io);
    defer local_resource_cache.deinit();
    var local_references = latex_references.Cache.init(allocator);
    defer local_references.deinit();
    var ctx = DrawContext{
        .allocator = allocator,
        .io = io,
        .asset_base_dir = if (state.asset_base_dir.len == 0) "." else state.asset_base_dir,
        .cache_dir = asset_cache_dir,
        .highlight_languages = options.highlight_languages,
        .resource_cache = options.resource_cache orelse &local_resource_cache,
        .latex_references = references orelse &local_references,
        .file_inputs = state.file_inputs,
    };

    const tasks = try collectPreparedPagePreloadTasks(&ctx, pages);
    defer {
        freePreloadTasks(allocator, tasks);
        allocator.free(tasks);
    }
    const cached = try allocator.alloc(bool, tasks.len);
    defer allocator.free(cached);

    var miss_count: usize = 0;
    for (tasks, 0..) |task, index| {
        const profile_scan = utils.profile.start();
        var failure = CommandFailure{ .allocator = state.allocator };
        defer failure.deinit();
        var diagnostic_ctx = ctx;
        diagnostic_ctx.command_failure = &failure;
        cached[index] = preloadTaskPresent(&diagnostic_ctx, task) catch |err| {
            utils.profile.recordArtifactScan(profilePreloadKind(task), false, profile_scan);
            if (err != error.Canceled) try addPreloadRenderDiagnostic(state, task, err, &failure);
            return err;
        };
        utils.profile.recordArtifactScan(profilePreloadKind(task), cached[index], profile_scan);
        if (!cached[index]) miss_count += 1;
    }

    const initial_done = tasks.len - miss_count;
    if (progress) |p| p.artifactCompleted(p.context, initial_done, tasks.len);
    if (miss_count == 0) return;

    const profile_build_wall = utils.profile.start();
    defer utils.profile.recordArtifactBuildWall(miss_count, profile_build_wall);
    try executePreloadTaskList(&ctx, state, tasks, cached, miss_count, options, progress);
}

pub fn createRenderCacheDirectory(io: std.Io, state: *core.DocumentState, path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| {
        var reason_buf: [256]u8 = undefined;
        const message = try std.fmt.allocPrint(
            state.allocator,
            "could not create render cache directory '{s}': {s}; remove a conflicting file or fix its permissions",
            .{ path, utils.err.formatErrorReason(&reason_buf, err) },
        );
        try state.addRenderDiagnostic(.@"error", null, null, null, .{
            .report = .{ .code = .RenderCacheAccessFailed, .message = message },
        });
        return err;
    };
}

fn collectPreparedPagePreloadTasks(ctx: *DrawContext, pages: *const core.prepared.PreparedPages) ![]PreloadTask {
    var tasks = std.ArrayList(PreloadTask).empty;
    errdefer {
        freePreloadTasks(ctx.allocator, tasks.items);
        tasks.deinit(ctx.allocator);
    }

    var seen = std.StringHashMap(usize).init(ctx.allocator);
    defer {
        var key_it = seen.keyIterator();
        while (key_it.next()) |key| ctx.allocator.free(key.*);
        seen.deinit();
    }

    var deps = std.ArrayList(usize).empty;
    defer deps.deinit(ctx.allocator);

    for (pages.pages) |*page| {
        for (page.objects) |*object| {
            if (!object.attached or object.asset_deps.len == 0) continue;
            deps.clearRetainingCapacity();
            const target = preparedObjectDiagnosticTarget(page.page_id, object);
            try collectPreparedObjectPreloads(ctx, object, target, &tasks, &seen, &deps);
        }
    }

    return try tasks.toOwnedSlice(ctx.allocator);
}

fn collectPreparedObjectPreloads(
    ctx: *DrawContext,
    object: *const core.prepared.PreparedObject,
    target: RenderDiagnosticTarget,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    deps: *std.ArrayList(usize),
) !void {
    for (object.asset_deps) |dep| {
        const dep_target = targetWithContentSpan(target, dep.content_start, dep.content_end);
        switch (dep.kind) {
            .inline_math, .display_math => {
                const kind: LatexFragmentKind = if (dep.kind == .display_math) .display_math else .inline_math;
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = object.latex_preamble,
                    .engine = object.latex_engine,
                    .kind = kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .latex_body => {
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = object.latex_preamble,
                    .engine = object.latex_engine,
                    .kind = .body,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .icon => try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .icon = .{
                .source = try ctx.allocator.dupe(u8, dep.source),
                .target = dep_target,
            } }),
            .vector_pdf => {
                const source = try artifacts.resolveAssetPath(artifactContext(ctx), dep.source);
                try registerPlanPreloadTask(ctx, tasks, seen, deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = dep_target,
                } });
            },
            .raster_asset => {},
        }
    }
}

pub fn collectObjectPreloads(
    ctx: *DrawContext,
    command: *const ObjectCommand,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
) !void {
    const target = objectDiagnosticTarget(command);
    if (command.asset_deps.len != 0) {
        try collectAssetDepsForPlan(ctx, command, target, tasks, seen, page_deps);
        if (command.render.kind() == .text or command.render.kind() == .latex or command.render.kind() == .vector_asset) return;
    } else if (command.render.kind() == .text) {
        return;
    }
    switch (command.render.kind()) {
        .text => {},
        .latex => {
            if (command.latex_kind == .body) try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                .source = command.content,
                .preamble = command.latex_preamble,
                .engine = command.latex_engine,
                .kind = command.latex_kind,
                .target = targetWithContentSpan(target, 0, command.content.len),
            }).clone(ctx.allocator) });
        },
        .vector_asset => {
            const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
            if (isPdfAssetOp(command)) {
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = targetWithContentSpan(target, 0, command.content.len),
                } });
            } else {
                ctx.allocator.free(source);
            }
        },
        .raster_asset => {
            const source = try artifacts.resolveAssetPath(artifactContext(ctx), command.content);
            if (std.ascii.eqlIgnoreCase(std.fs.path.extension(source), ".svg")) {
                ctx.allocator.free(source);
            } else {
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .raster = .{
                    .source = source,
                    .target = targetWithContentSpan(target, 0, command.content.len),
                } });
            }
        },
        .code, .vector_path, .chrome_only => {},
    }
}

fn collectAssetDepsForPlan(
    ctx: *DrawContext,
    command: *const ObjectCommand,
    target: RenderDiagnosticTarget,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
) !void {
    for (command.asset_deps) |dep| {
        const dep_target = targetWithContentSpan(target, dep.content_start, dep.content_end);
        switch (dep.kind) {
            .inline_math, .display_math => {
                const kind: LatexFragmentKind = if (dep.kind == .display_math) .display_math else .inline_math;
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = command.latex_preamble,
                    .engine = command.latex_engine,
                    .kind = kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .latex_body => {
                if (command.latex_kind == .body) try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .latex = try (LatexPreload{
                    .source = dep.source,
                    .preamble = command.latex_preamble,
                    .engine = command.latex_engine,
                    .kind = command.latex_kind,
                    .target = dep_target,
                }).clone(ctx.allocator) });
            },
            .icon => try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .icon = .{
                .source = try ctx.allocator.dupe(u8, dep.source),
                .target = dep_target,
            } }),
            .vector_pdf => {
                const source = try artifacts.resolveAssetPath(artifactContext(ctx), dep.source);
                try registerPlanPreloadTask(ctx, tasks, seen, page_deps, .{ .vector_pdf = .{
                    .source = source,
                    .target = dep_target,
                } });
            },
            .raster_asset => {},
        }
    }
}

// Consumes task on success and failure. Reserve all containers before transfer.
fn registerPlanPreloadTask(
    ctx: *DrawContext,
    tasks: *std.ArrayList(PreloadTask),
    seen: *std.StringHashMap(usize),
    page_deps: *std.ArrayList(usize),
    task: PreloadTask,
) !void {
    var transferred = false;
    defer if (!transferred) freePreloadTask(ctx.allocator, task);
    const key = try preloadTaskKey(ctx, task);
    defer if (!transferred) ctx.allocator.free(key);
    if (seen.get(key)) |existing_index| {
        try appendUniqueIndex(ctx.allocator, page_deps, existing_index);
        return;
    }
    try seen.ensureUnusedCapacity(1);
    try tasks.ensureUnusedCapacity(ctx.allocator, 1);
    try page_deps.ensureUnusedCapacity(ctx.allocator, 1);

    const index = tasks.items.len;
    seen.putAssumeCapacityNoClobber(key, index);
    tasks.appendAssumeCapacity(task);
    page_deps.appendAssumeCapacity(index);
    transferred = true;
}

fn appendUniqueIndex(allocator: Allocator, values: *std.ArrayList(usize), value: usize) !void {
    for (values.items) |existing| {
        if (existing == value) return;
    }
    try values.append(allocator, value);
}

pub fn preloadTaskTarget(task: PreloadTask) RenderDiagnosticTarget {
    return switch (task) {
        .latex => |latex| latex.target,
        .icon => |icon| icon.target,
        .vector_pdf => |asset| asset.target,
        .raster => |raster| raster.target,
    };
}

pub fn preloadTaskLabel(task: PreloadTask) []const u8 {
    return switch (task) {
        .latex => "LaTeX fragment",
        .icon => "icon",
        .vector_pdf => "PDF asset",
        .raster => "raster asset",
    };
}

fn profilePreloadKind(task: PreloadTask) utils.profile.ArtifactKind {
    return switch (task) {
        .latex => .latex,
        .icon => .icon,
        .vector_pdf => .vector_pdf,
        .raster => .raster,
    };
}

fn preloadLatexTaskBatches(
    ctx: *DrawContext,
    tasks: []const PreloadTask,
    cached: []bool,
    progress: ?Progress,
    completed: *usize,
) !void {
    var groups = std.ArrayList(LatexBatchGroup).empty;
    var group_indices = std.StringHashMap(usize).init(ctx.allocator);
    defer group_indices.deinit();
    defer {
        for (groups.items) |*group| group.deinit(ctx.allocator);
        groups.deinit(ctx.allocator);
    }

    for (tasks, 0..) |task, index| {
        if (cached[index]) continue;
        const latex = switch (task) {
            .latex => |value| value,
            else => continue,
        };

        const out = try artifacts.cachedLatexPath(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind, "ref");
        var out_owned = true;
        errdefer if (out_owned) ctx.allocator.free(out);
        const key = try latexBatchGroupKey(ctx, latex.preamble, latex.engine);
        var key_owned = true;
        errdefer if (key_owned) ctx.allocator.free(key);

        if (group_indices.get(key)) |candidate_index| {
            ctx.allocator.free(key);
            key_owned = false;
            try groups.items[candidate_index].entries.append(ctx.allocator, .{
                .task_index = index,
                .source = latex.source,
                .preamble = latex.preamble,
                .engine = latex.engine,
                .kind = latex.kind,
                .out = out,
            });
            out_owned = false;
        } else {
            try groups.append(ctx.allocator, .{ .key = key });
            key_owned = false;
            const candidate_index = groups.items.len - 1;
            try group_indices.put(groups.items[candidate_index].key, candidate_index);
            try groups.items[candidate_index].entries.append(ctx.allocator, .{
                .task_index = index,
                .source = latex.source,
                .preamble = latex.preamble,
                .engine = latex.engine,
                .kind = latex.kind,
                .out = out,
            });
            out_owned = false;
        }
    }

    for (groups.items) |group| {
        if (group.entries.items.len == 0) continue;
        const document_entries = try latexDocumentEntries(ctx.allocator, group.entries.items);
        defer ctx.allocator.free(document_entries);
        var start: usize = 0;
        while (start < group.entries.items.len) {
            const end = latex_document.batchChunkEnd(document_entries, start);
            const chunk = group.entries.items[start..end];
            const profile_build = utils.profile.start();
            try preloadLatexBatchGroup(ctx, chunk, progress, completed, tasks.len);
            utils.profile.recordArtifactBuildMany(.latex, chunk.len, profile_build);
            for (chunk) |entry| cached[entry.task_index] = true;
            start = end;
        }
    }
}

fn latexBatchGroupKey(ctx: *DrawContext, preamble: []const u8, engine: LatexEngine) ![]u8 {
    var hasher = std.hash.Wyhash.init(0);
    hashString(&hasher, native_artifact_cache_version);
    hashString(&hasher, "latex-batch");
    hashString(&hasher, @tagName(engine));
    hashString(&hasher, preamble);
    return std.fmt.allocPrint(ctx.allocator, "{x}", .{hasher.final()});
}

fn preloadLatexBatchGroup(
    ctx: *DrawContext,
    entries: []const LatexBatchEntry,
    progress: ?Progress,
    completed: *usize,
    total: usize,
) !void {
    if (entries.len == 0) return;
    const batch = try ctx.allocator.alloc(artifacts.BatchEntry, entries.len);
    defer ctx.allocator.free(batch);
    for (entries, batch) |entry, *target| target.* = .{ .source = entry.source, .kind = entry.kind, .out = entry.out };
    try artifacts.renderLatexBatch(artifactContext(ctx), batch, entries[0].preamble, entries[0].engine);
    completed.* += entries.len;
    if (progress) |p| p.artifactCompleted(p.context, completed.*, total);
}

fn executePreloadTaskList(
    ctx: *DrawContext,
    state: *core.DocumentState,
    tasks: []const PreloadTask,
    cached: []bool,
    miss_count: usize,
    options: Options,
    progress: ?Progress,
) !void {
    if (tasks.len == 0 or miss_count == 0) return;
    var completed = tasks.len - miss_count;
    preloadLatexTaskBatches(ctx, tasks, cached, progress, &completed) catch |err| {
        if (err == error.Canceled) return err;
        // A failed batch does not name the fragment that broke it; building
        // each remaining artifact alone does.
        try collectPreloadTaskDiagnostics(ctx, state, tasks, cached);
        return err;
    };

    var missing = std.ArrayList(usize).empty;
    defer missing.deinit(ctx.allocator);
    for (cached, 0..) |is_cached, index| {
        if (!is_cached) try missing.append(ctx.allocator, index);
    }
    if (missing.items.len == 0) return;

    const failures = try ctx.allocator.alloc(?PreloadFailure, missing.items.len);
    defer ctx.allocator.free(failures);
    @memset(failures, null);
    defer for (failures) |*failure| {
        if (failure.*) |*value| value.detail.deinit();
    };

    const worker_count = utils.work_pool.workerCount(missing.items.len, options.jobs);
    var preload_tasks = PreloadTasks{
        .plan = tasks,
        .missing = missing.items,
        .failures = failures,
        .parent = ctx,
        .shared_context = worker_count <= 1,
    };
    try utils.work_pool.run(ctx.allocator, ctx.io, missing.items.len, &preload_tasks, .{
        .worker_count = worker_count,
        .progress = if (progress) |p| .{
            .context = p.context,
            .completed = p.artifactCompleted,
            .already_completed = tasks.len - missing.items.len,
            .total = tasks.len,
        } else null,
    });

    var first_error: ?anyerror = null;
    for (failures, missing.items) |*failure, task_index| {
        const value = if (failure.*) |*recorded| recorded else continue;
        try addPreloadRenderDiagnostic(state, tasks[task_index], value.err, &value.detail);
        if (first_error == null) first_error = value.err;
    }
    if (first_error) |err| return err;
}

const PreloadFailure = struct {
    err: anyerror,
    detail: CommandFailure,
};

/// Builds the artifacts the scan found missing. A failed artifact is recorded
/// for its diagnostic and the other artifacts still build; only cancellation
/// and allocation failure stop the pool.
const PreloadTasks = struct {
    plan: []const PreloadTask,
    missing: []const usize,
    failures: []?PreloadFailure,
    parent: *DrawContext,
    /// With one worker, tasks run in the caller's context and allocator;
    /// parallel tasks each get an isolated context over the thread-safe
    /// allocator.
    shared_context: bool,

    pub fn runTask(self: *PreloadTasks, index: usize) anyerror!void {
        const task = self.plan[self.missing[index]];
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        var failure = CommandFailure{ .allocator = if (self.shared_context) self.parent.allocator else std.heap.smp_allocator };
        var failure_owned = true;
        defer if (failure_owned) failure.deinit();
        var ctx = if (self.shared_context) self.parent.* else DrawContext{
            .allocator = arena.allocator(),
            .io = self.parent.io,
            .asset_base_dir = self.parent.asset_base_dir,
            .cache_dir = self.parent.cache_dir,
            .highlight_languages = self.parent.highlight_languages,
        };
        ctx.command_failure = &failure;
        const profile_build = utils.profile.start();
        defer utils.profile.recordArtifactBuild(profilePreloadKind(task), profile_build);
        preloadOne(&ctx, task) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {
                self.failures[index] = .{ .err = err, .detail = failure };
                failure_owned = false;
            },
        };
    }
};

fn collectPreloadTaskDiagnostics(
    ctx: *DrawContext,
    state: *core.DocumentState,
    tasks: []const PreloadTask,
    cached: []const bool,
) !void {
    for (tasks, 0..) |task, index| {
        if (cached[index]) continue;
        if (preloadTaskCached(ctx, task) catch false) continue;
        var target = CommandFailure{ .allocator = state.allocator };
        defer target.deinit();
        var diagnostic_ctx = ctx.*;
        diagnostic_ctx.command_failure = &target;
        preloadOne(&diagnostic_ctx, task) catch |err| {
            try addPreloadRenderDiagnostic(state, task, err, &target);
        };
    }
}

pub fn freePreloadTasks(allocator: Allocator, tasks: []const PreloadTask) void {
    for (tasks) |task| freePreloadTask(allocator, task);
}

fn freePreloadTask(allocator: Allocator, task: PreloadTask) void {
    switch (task) {
        .latex => |latex| {
            allocator.free(latex.source);
            allocator.free(latex.preamble);
        },
        .icon => |icon| allocator.free(icon.source),
        .vector_pdf => |asset| allocator.free(asset.source),
        .raster => |raster| allocator.free(raster.source),
    }
}

fn preloadTaskKey(ctx: *DrawContext, task: PreloadTask) ![]u8 {
    return switch (task) {
        .latex => |latex| latexPreloadTaskKey(ctx, latex),
        .icon => |icon| artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg"),
        .vector_pdf => |asset| ctx.allocator.dupe(u8, asset.source),
        .raster => |raster| ctx.allocator.dupe(u8, raster.source),
    };
}

fn latexPreloadTaskKey(ctx: *DrawContext, latex: LatexPreload) ![]u8 {
    var hasher = std.hash.Wyhash.init(0);
    hashString(&hasher, native_artifact_cache_version);
    hashString(&hasher, "latex-preload");
    hashString(&hasher, latex.source);
    hashString(&hasher, @tagName(latex.engine));
    hashString(&hasher, @tagName(latex.kind));
    hashString(&hasher, latex.preamble);
    return std.fmt.allocPrint(ctx.allocator, "latex-{x}", .{hasher.final()});
}

fn preloadTaskPresent(ctx: *DrawContext, task: PreloadTask) !bool {
    switch (task) {
        .latex => |latex| return cachedLatexAvailable(ctx, latex),
        .icon => |icon| {
            const out = try artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg");
            defer ctx.allocator.free(out);
            return artifacts.fileExists(out);
        },
        .vector_pdf => return false,
        .raster => return false,
    }
}

fn preloadTaskCached(ctx: *DrawContext, task: PreloadTask) !bool {
    switch (task) {
        .latex => |latex| return cachedLatexAvailable(ctx, latex),
        .icon => |icon| {
            const out = try artifacts.cachedIconPath(artifactContext(ctx), icon.source, "svg");
            defer ctx.allocator.free(out);
            return (try artifacts.cachedSvgAsset(artifactContext(ctx), out)) != null;
        },
        .vector_pdf => return false,
        .raster => return false,
    }
}

fn cachedLatexAvailable(ctx: *DrawContext, latex: LatexPreload) !bool {
    const out = try artifacts.cachedLatexPath(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind, "ref");
    defer ctx.allocator.free(out);
    const asset = try artifacts.cachedLatexReference(artifactContext(ctx), out) orelse return false;
    ctx.allocator.free(asset.path);
    return true;
}

pub fn preloadOne(ctx: *DrawContext, task: PreloadTask) !void {
    switch (task) {
        .latex => |latex| {
            const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), latex.source, latex.preamble, latex.engine, latex.kind);
            ctx.allocator.free(asset.path);
        },
        .icon => |icon| {
            const svg = try artifacts.renderIconToSvg(artifactContext(ctx), icon.source);
            ctx.allocator.free(svg.path);
        },
        .vector_pdf => |asset| _ = try artifacts.pdfAssetSize(artifactContext(ctx), asset.source, null, .pdf),
        .raster => |raster| _ = try artifacts.rasterAssetSize(artifactContext(ctx), raster.source),
    }
}

fn latexDocumentEntries(allocator: Allocator, entries: []const LatexBatchEntry) ![]latex_document.Entry {
    const document_entries = try allocator.alloc(latex_document.Entry, entries.len);
    for (entries, document_entries) |entry, *document_entry| {
        document_entry.* = .{ .source = entry.source, .kind = entry.kind };
    }
    return document_entries;
}
