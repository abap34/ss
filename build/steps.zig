const std = @import("std");
const Step = std.Build.Step;
const inputs = @import("inputs.zig");

pub fn focused(b: *std.Build, name: []const u8, description: []const u8, dependency: *Step) void {
    b.step(name, description).dependOn(dependency);
}

/// Points the run's user cache (`$XDG_CACHE_HOME/ss`) at a directory of its
/// own under .test-tmp, so tests never read or write the user's cache.
/// `tests/runtime/process.mjs` derives the same directory for a spec.
/// Other tools that keep their caches under XDG_CACHE_HOME keep the
/// user's: Zig, which tests run to build projects, and Playwright's
/// browsers on Linux.
pub fn isolateUserCache(b: *std.Build, run: *Step.Run, name: []const u8) void {
    const env = &b.graph.environ_map;
    if (env.get("ZIG_GLOBAL_CACHE_DIR") == null) {
        if (std.zig.resolveGlobalCacheDir(b.allocator, env)) |dir| run.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", dir) else |_| {}
    }
    if (b.graph.host.result.os.tag == .linux and env.get("PLAYWRIGHT_BROWSERS_PATH") == null) {
        if (userCacheBase(b)) |base| run.setEnvironmentVariable("PLAYWRIGHT_BROWSERS_PATH", b.pathJoin(&.{ base, "ms-playwright" }));
    }
    run.setEnvironmentVariable("XDG_CACHE_HOME", inputs.pathFromRoot(b, b.fmt(".test-tmp/xdg-cache/{s}", .{name})));
}

fn userCacheBase(b: *std.Build) ?[]const u8 {
    const env = &b.graph.environ_map;
    if (env.get("XDG_CACHE_HOME")) |value| if (value.len != 0) return value;
    const home = env.get("HOME") orelse return null;
    return if (home.len != 0) b.pathJoin(&.{ home, ".cache" }) else null;
}

pub fn node(b: *std.Build, check: *Step, path: []const u8, executable: ?std.Build.LazyPath) *Step.Run {
    const run = b.addSystemCommand(&.{"node"});
    run.step.dependOn(check);
    run.setName(b.fmt("node {s}", .{path}));
    isolateUserCache(b, run, path);
    run.addFileArg(b.path(path));
    if (executable) |file| run.addFileArg(file);
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    return run;
}

pub fn runExecutable(b: *std.Build, file: std.Build.LazyPath) *Step.Run {
    const run = Step.Run.create(b, "run ss");
    run.addFileArg(file);
    return run;
}
