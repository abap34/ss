//! The tree-sitter source cache, where builds prepare the pinned runtime and
//! parser sources: `tree-sitter/` in the user cache directory, so
//! `$XDG_CACHE_HOME/ss/tree-sitter` when XDG_CACHE_HOME is an absolute path
//! and `$HOME/.cache/ss/tree-sitter` otherwise (see `user_cache.zig`).
//! `build/tree_sitter.zig` resolves the same directory for builds.
const std = @import("std");
const fs = @import("fs.zig");
const user_cache = @import("user_cache.zig");

/// The cache's directory name in the user cache directory.
pub const subdir = "tree-sitter";

/// The file builders lease the cache through and that clearing and pruning
/// lock exclusively. It stays in the cache directory when the cache is
/// cleared, so every process locks the same file.
pub const lease_file = "lease.lock";

/// The tree-sitter cache of this process's environment.
pub fn defaultRoot(allocator: std.mem.Allocator) ![]u8 {
    const cache_root = try user_cache.root(allocator);
    defer allocator.free(cache_root);
    return std.fs.path.join(allocator, &.{ cache_root, subdir });
}

pub fn bundlePath(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    manifest_hash: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ root_path, "bundles", manifest_hash });
}

pub const Stats = fs.DirectoryStats;

pub const PruneResult = struct {
    removed_bundles: usize = 0,
    removed_build_dirs: usize = 0,
    removed_source_dirs: usize = 0,
};

pub const Lease = struct {
    io: std.Io,
    guard: std.Io.File,

    pub fn acquire(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !Lease {
        return .{ .io = io, .guard = try openGuard(io, allocator, root_path, .shared, false) };
    }

    pub fn deinit(self: *Lease) void {
        self.guard.close(self.io);
    }
};

fn openGuard(
    io: std.Io,
    allocator: std.mem.Allocator,
    root_path: []const u8,
    lock: std.Io.File.Lock,
    nonblocking: bool,
) !std.Io.File {
    const normalized_root = try std.fs.path.resolve(allocator, &.{root_path});
    defer allocator.free(normalized_root);
    const guard_path = try std.fs.path.join(allocator, &.{ normalized_root, lease_file });
    defer allocator.free(guard_path);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, normalized_root);
    return cwd.createFile(io, guard_path, .{
        .read = true,
        .truncate = false,
        .lock = lock,
        .lock_nonblocking = nonblocking,
    });
}

fn deletionGuard(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !std.Io.File {
    return openGuard(io, allocator, root_path, .exclusive, true) catch |err| switch (err) {
        error.WouldBlock => error.ActiveTreeSitterCacheLease,
        else => err,
    };
}

pub fn stats(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !Stats {
    return fs.directoryStats(io, allocator, root_path);
}

pub fn bundleCount(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !usize {
    const bundles_path = try std.fs.path.join(allocator, &.{ root_path, "bundles" });
    defer allocator.free(bundles_path);

    var dir = fs.openDir(io, bundles_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return 0;
        return err;
    };
    defer dir.close(io);

    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory and !std.mem.startsWith(u8, entry.name, ".building-")) {
            count += 1;
        }
    }
    return count;
}

pub fn pathExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const zpath = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(zpath);
    return std.c.access(zpath.ptr, std.c.F_OK) == 0;
}

/// Removes everything in the cache but its lease file.
pub fn clear(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !void {
    const guard = try deletionGuard(io, allocator, root_path);
    defer guard.close(io);
    // Collect the entries first: deleting while iterating may skip some.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var entries: std.ArrayList([]const u8) = .empty;
    {
        var dir = try fs.openDir(io, root_path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, lease_file)) continue;
            try entries.append(arena.allocator(), try std.fs.path.join(arena.allocator(), &.{ root_path, entry.name }));
        }
    }
    for (entries.items) |entry_path| try deleteTreeIfExists(io, entry_path);
}

pub fn prune(
    io: std.Io,
    allocator: std.mem.Allocator,
    root_path: []const u8,
    current_manifest_hash: []const u8,
) !PruneResult {
    const guard = try deletionGuard(io, allocator, root_path);
    defer guard.close(io);
    const bundles_path = try std.fs.path.join(allocator, &.{ root_path, "bundles" });
    defer allocator.free(bundles_path);

    var dir = fs.openDir(io, bundles_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return .{};
        return err;
    };
    defer dir.close(io);

    var result = PruneResult{};
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const entry_path = try std.fs.path.join(allocator, &.{ bundles_path, entry.name });
        defer allocator.free(entry_path);

        if (std.mem.startsWith(u8, entry.name, ".building-")) {
            try deleteTreeIfExists(io, entry_path);
            result.removed_build_dirs += 1;
            continue;
        }

        if (!std.mem.eql(u8, entry.name, current_manifest_hash)) {
            try deleteTreeIfExists(io, entry_path);
            result.removed_bundles += 1;
            continue;
        }

        const sources_path = try std.fs.path.join(allocator, &.{ entry_path, "sources" });
        defer allocator.free(sources_path);
        if (pathExists(allocator, sources_path)) {
            try deleteTreeIfExists(io, sources_path);
            result.removed_source_dirs += 1;
        }
    }
    return result;
}

fn deleteTreeIfExists(io: std.Io, path: []const u8) !void {
    std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
}
