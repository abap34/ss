const std = @import("std");
const utils = @import("utils");
pub const manifest = @import("packages/manifest.zig");
pub const edit = @import("packages/edit.zig");
pub const lock = @import("packages/lock.zig");
pub const git = @import("packages/git.zig");
pub const fetch = @import("packages/fetch.zig");
pub const resolve = @import("packages/resolve.zig");

/// The package cache of a project partition: fetched repositories under
/// `repos/` and checked-out snapshots under `sources/`.
pub const cache_directory = "packages";

/// The package cache of the project in `root`, in its partition of the
/// user cache (`utils.user_cache`).
pub fn cacheDir(a: std.mem.Allocator, io: std.Io, root: []const u8) ![]u8 {
    const partition = try utils.user_cache.projectDir(a, io, root);
    defer a.free(partition);
    return std.fs.path.join(a, &.{ partition, cache_directory });
}
