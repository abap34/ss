const std = @import("std");
const inputs = @import("inputs.zig");

pub const installed_stdlib_subdir = "share/ss/stdlib";

pub const Created = struct {
    /// Version, commit and tool details reported by the CLI.
    build: *std.Build.Step.Options,
    /// The version and the standard library's source locations, imported as
    /// `stdlib_build` by every module that maps standard-library files to
    /// their `std:` modules.
    stdlib: *std.Build.Step.Options,
};

pub fn create(b: *std.Build) Created {
    // Git metadata is an external configure input that cannot be tracked as one file.
    b.graph.poisonCache();
    const release_version = readReleaseVersion(b) catch @panic("release/VERSION must contain the release version.");
    const default_version = b.fmt("{s}-dev", .{release_version});
    const version = b.option([]const u8, "version", "Version string reported by `ss --version`") orelse default_version;
    const commit = b.option([]const u8, "commit", "Source commit reported by `ss --version`") orelse detectGitCommit(b) orelse "unknown";
    const uncommitted_changes = detectUncommittedChanges(b);
    const source_stdlib_dir = inputs.pathFromRoot(b, "stdlib");
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption([]const u8, "commit", commit);
    build_options.addOption([]const u8, "uncommitted_changes", uncommitted_changes);
    const stdlib_options = b.addOptions();
    stdlib_options.addOption([]const u8, "version", version);
    stdlib_options.addOption([]const u8, "source_dir", source_stdlib_dir);
    stdlib_options.addOption([]const u8, "installed_subdir", installed_stdlib_subdir);
    return .{ .build = build_options, .stdlib = stdlib_options };
}

fn detectGitCommit(b: *std.Build) ?[]const u8 {
    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "git", "rev-parse", "--short", "HEAD" },
        .cwd = .{ .path = inputs.pathFromRoot(b, ".") },
        .stdout_limit = .limited(128),
        .stderr_limit = .limited(1024),
    }) catch return null;
    defer b.allocator.free(result.stdout);
    defer b.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return b.allocator.dupe(u8, trimmed) catch null;
}

fn detectUncommittedChanges(b: *std.Build) []const u8 {
    const has_changes = detectGitUncommittedChanges(b) orelse return "unknown";
    return if (has_changes) "yes" else "no";
}

fn detectGitUncommittedChanges(b: *std.Build) ?bool {
    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "git", "status", "--porcelain" },
        .cwd = .{ .path = inputs.pathFromRoot(b, ".") },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
    }) catch return null;
    defer b.allocator.free(result.stdout);
    defer b.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return std.mem.trim(u8, result.stdout, " \t\r\n").len != 0;
}

fn readReleaseVersion(b: *std.Build) ![]const u8 {
    const raw = try inputs.readFile(b, "release/VERSION", .limited(64));
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyVersion;
    return trimmed;
}

/// Keep the labels used by the profiling scripts and benchmark baselines.
pub fn optimizeName(optimize: std.lang.Optimize) []const u8 {
    return switch (optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}
