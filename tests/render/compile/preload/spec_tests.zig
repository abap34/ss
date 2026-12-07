const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const render_compile = @import("render_compile");
const allocation_testing = @import("allocation_testing");
const testing = std.testing;

fn preloadAssets(
    allocator: std.mem.Allocator,
    io: std.Io,
    state: *core.DocumentState,
    first: []core.prepared.AssetDependency,
    second: []core.prepared.AssetDependency,
) !void {
    return preloadAssetsWithJobs(allocator, io, state, first, second, 1);
}

fn preloadAssetsWithJobs(
    allocator: std.mem.Allocator,
    io: std.Io,
    state: *core.DocumentState,
    first: []core.prepared.AssetDependency,
    second: []core.prepared.AssetDependency,
    jobs: usize,
) !void {
    var objects: [2]core.prepared.PreparedObject = @splat(.{
        .node_id = 1,
        .content = "",
        .content_provenance = &.{},
        .link_id = null,
        .render = .{ .content = .chrome_only, .chrome = .{} },
        .parse_mode = .block,
        .asset_deps = first,
        .latex_preamble = "\\usepackage{amsmath}",
        .latex_engine = .pdflatex,
        .origin = null,
        .attached = true,
    });
    objects[1].node_id = 2;
    objects[1].asset_deps = second;
    var prepared = [_]core.prepared.PreparedPage{.{ .page_id = 1, .index = 0, .background = .{}, .objects = &objects }};
    const pages = core.prepared.PreparedPages{ .pages = &prepared };
    try render_compile.preload(allocator, io, state, &pages, .{
        .cache_dir = ".test-tmp/preload-ownership",
        .jobs = jobs,
    }, null);
}

fn documentState() !core.DocumentState {
    const base = try testing.allocator.dupe(u8, ".");
    errdefer testing.allocator.free(base);
    const path = try testing.allocator.dupe(u8, "preload-ownership.ss");
    errdefer testing.allocator.free(path);
    const source = try testing.allocator.dupe(u8, "");
    errdefer testing.allocator.free(source);
    return core.DocumentState.init(testing.allocator, base, path, source, ast.Module.init());
}

fn preloadIcons(allocator: std.mem.Allocator, state: *core.DocumentState) !void {
    var first = [_]core.prepared.AssetDependency{.{ .kind = .icon, .source = "fa-solid:star" }};
    var second = [_]core.prepared.AssetDependency{
        .{ .kind = .icon, .source = "fa-solid:heart" },
        .{ .kind = .icon, .source = "fa-solid:circle" },
        .{ .kind = .icon, .source = "fa-solid:square" },
        .{ .kind = .icon, .source = "fa-solid:plus" },
        .{ .kind = .icon, .source = "fa-solid:minus" },
        .{ .kind = .icon, .source = "fa-solid:user" },
        .{ .kind = .icon, .source = "fa-solid:check" },
        .{ .kind = .icon, .source = "fa-solid:xmark" },
        // A duplicate can still grow this object's dependency list.
        .{ .kind = .icon, .source = "fa-solid:star" },
        .{ .kind = .icon, .source = "fa-solid:star" },
    };
    try preloadAssets(allocator, testing.io, state, &first, &second);
}

test "preload registration has one owner at every allocation failure" {
    var state = try documentState();
    defer state.deinit();
    // Warm assets before enumerating failures so every attempt uses the same path.
    try preloadIcons(testing.allocator, &state);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, preloadIcons, .{&state});
}

const CanceledSpawn = struct {
    var calls: usize = 0;

    fn spawn(_: ?*anyopaque, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
        calls += 1;
        return error.Canceled;
    }
};

fn preloadCanceledLatex(allocator: std.mem.Allocator, state: *core.DocumentState, kind: core.prepared.AssetDependency.Kind) !void {
    var vtable = testing.io.vtable.*;
    // Exercise collection and cleanup without executing a TeX subprocess.
    vtable.processSpawn = CanceledSpawn.spawn;
    const io = std.Io{ .userdata = testing.io.userdata, .vtable = &vtable };
    var dependencies: [2]core.prepared.AssetDependency = @splat(.{ .kind = kind, .source = "x + y" });
    CanceledSpawn.calls = 0;
    preloadAssets(allocator, io, state, &dependencies, &dependencies) catch |err| switch (err) {
        error.Canceled => {
            try testing.expectEqual(@as(usize, 1), CanceledSpawn.calls);
            return;
        },
        else => return err,
    };
    return error.ExpectedCanceledSpawn;
}

test "LaTeX preloads release cloned text on cancellation and every allocation failure" {
    var state = try documentState();
    defer state.deinit();
    for ([_]core.prepared.AssetDependency.Kind{ .inline_math, .display_math, .latex_body }) |kind| {
        try allocation_testing.checkAllAllocationFailures(testing.allocator, preloadCanceledLatex, .{ &state, kind });
    }
}

test "failing preloads report every broken artifact and return the first error" {
    const root = ".test-tmp/preload-failure";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = root ++ "/first.pdf", .data = "not a PDF" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = root ++ "/second.pdf", .data = "not a PDF either" });

    for ([_]usize{ 1, 4 }) |jobs| {
        var state = try documentState();
        defer state.deinit();
        var first = [_]core.prepared.AssetDependency{.{ .kind = .vector_pdf, .source = root ++ "/first.pdf" }};
        var second = [_]core.prepared.AssetDependency{
            .{ .kind = .icon, .source = "fa-solid:star" },
            .{ .kind = .vector_pdf, .source = root ++ "/second.pdf" },
        };
        try testing.expectError(
            error.InvalidPdfResource,
            preloadAssetsWithJobs(testing.allocator, testing.io, &state, &first, &second, jobs),
        );
        // One diagnostic per broken asset, attached to the object that uses it.
        var reported_nodes: [2]bool = @splat(false);
        for (state.diagnostics.entries.items) |diagnostic| {
            try testing.expect(diagnostic.data == .render_failed);
            try testing.expectEqual(core.catalog.Code.InvalidPdfResource, diagnostic.data.render_failed.cause_code.?);
            try testing.expectEqual(@as(?[]const u8, null), diagnostic.data.render_failed.cause);
            reported_nodes[diagnostic.node_id.? - 1] = true;
        }
        try testing.expectEqual(@as(usize, 2), state.diagnostics.entries.items.len);
        try testing.expect(reported_nodes[0] and reported_nodes[1]);
    }
}

test "a preload failure without a catalog code names its error as the cause" {
    var state = try documentState();
    defer state.deinit();
    var missing = [_]core.prepared.AssetDependency{.{ .kind = .vector_pdf, .source = ".test-tmp/preload-missing/absent.pdf" }};
    var none = [_]core.prepared.AssetDependency{};
    if (preloadAssetsWithJobs(testing.allocator, testing.io, &state, &missing, &none, 1)) |_| {
        return error.ExpectedPreloadFailure;
    } else |_| {}
    try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
    const failure = state.diagnostics.entries.items[0].data.render_failed;
    try testing.expectEqual(@as(?core.catalog.Code, null), failure.cause_code);
    try testing.expectEqualStrings("FileNotFound", failure.cause.?);
    try testing.expectEqualStrings("RenderFailed", state.diagnostics.entries.items[0].code());
}
