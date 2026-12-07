//! The user cache directory that every cache ss writes at run time lives
//! in: `$XDG_CACHE_HOME/ss` when XDG_CACHE_HOME is an absolute path,
//! otherwise `$HOME/.cache/ss`, on every platform. A project's caches (render
//! artifacts, `ss present` pages and fetched packages) live in its own
//! partition, `projects/<directory name>-<hash>/`, so projects never share
//! or prune each other's entries. Builds prepare the shared tree-sitter
//! sources in `tree-sitter/` (`tree_sitter_cache.zig`).
const std = @import("std");
const fs = @import("fs.zig");

pub const Environment = struct {
    xdg_cache_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

/// The environment of this process.
pub fn environment() Environment {
    return .{ .xdg_cache_home = variable("XDG_CACHE_HOME"), .home = variable("HOME") };
}

fn variable(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

/// The cache root for `env`. XDG_CACHE_HOME counts only when it is an
/// absolute path, as the XDG base directory specification requires. The
/// root is normalized (`.` and `..` segments and repeated separators
/// removed), so paths built from it compare equal to normalized paths of
/// the same files.
pub fn rootFrom(allocator: std.mem.Allocator, env: Environment) ![]u8 {
    if (env.xdg_cache_home) |value| {
        if (value.len != 0 and std.fs.path.isAbsolute(value)) return std.fs.path.resolve(allocator, &.{ value, "ss" });
    }
    const home = env.home orelse return error.UserCacheUnavailable;
    if (home.len == 0 or !std.fs.path.isAbsolute(home)) return error.UserCacheUnavailable;
    return std.fs.path.resolve(allocator, &.{ home, ".cache", "ss" });
}

/// The cache root of this process.
pub fn root(allocator: std.mem.Allocator) ![]u8 {
    return rootFrom(allocator, environment());
}

/// The directory holding every project partition under `cache_root`.
pub fn projectsDir(allocator: std.mem.Allocator, cache_root: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ cache_root, "projects" });
}

const max_name_bytes = 48;
const hash_hex_bytes = 16;
pub const max_partition_name_bytes = max_name_bytes + 1 + hash_hex_bytes;

/// The partition name of a project directory given by its canonical
/// absolute path: the directory name restricted to `[A-Za-z0-9._-]` and 48
/// bytes, then the first 16 hexadecimal digits of the SHA-256 of the path.
pub fn partitionName(buffer: *[max_partition_name_bytes]u8, project_root: []const u8) []const u8 {
    var length: usize = 0;
    for (std.fs.path.basename(project_root)) |byte| {
        if (length == max_name_bytes) break;
        buffer[length] = if (std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-') byte else '_';
        length += 1;
    }
    const name = buffer[0..length];
    if (length == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        @memcpy(buffer[0.."project".len], "project");
        length = "project".len;
    }
    buffer[length] = '-';
    length += 1;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(project_root, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0 .. hash_hex_bytes / 2], .lower);
    @memcpy(buffer[length..][0..hash_hex_bytes], &hex);
    return buffer[0 .. length + hash_hex_bytes];
}

/// The partition of the project in `project_root` under `cache_root`.
/// Symbolic links are resolved first, so every spelling of a directory
/// shares one partition; a directory that cannot be resolved keeps its
/// absolute spelling.
pub fn projectDirIn(allocator: std.mem.Allocator, io: std.Io, cache_root: []const u8, project_root: []const u8) ![]u8 {
    const canonical = try canonicalPath(allocator, io, project_root);
    defer allocator.free(canonical);
    var buffer: [max_partition_name_bytes]u8 = undefined;
    return std.fs.path.join(allocator, &.{ cache_root, "projects", partitionName(&buffer, canonical) });
}

/// The partition of the project in `project_root` under this process's
/// cache root.
pub fn projectDir(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8) ![]u8 {
    const cache_root = try root(allocator);
    defer allocator.free(cache_root);
    return projectDirIn(allocator, io, cache_root, project_root);
}

pub fn canonicalPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const absolute = try fs.absolutePath(io, allocator, path);
    errdefer allocator.free(absolute);
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, absolute, allocator) catch return absolute;
    defer allocator.free(resolved);
    allocator.free(absolute);
    return allocator.dupe(u8, resolved);
}

/// The file in a partition that names the project directory it belongs to.
pub const project_root_file = "root";

/// Creates `partition` and records `project_root` in it, so a path inside
/// the partition leads back to its project.
pub fn claimProjectDir(allocator: std.mem.Allocator, io: std.Io, partition: []const u8, project_root: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ partition, project_root_file });
    defer allocator.free(path);
    const canonical = try canonicalPath(allocator, io, project_root);
    defer allocator.free(canonical);
    if (try recordedRoot(allocator, io, path)) |recorded| {
        defer allocator.free(recorded);
        if (std.mem.eql(u8, recorded, canonical)) return;
    }
    try std.Io.Dir.cwd().createDirPath(io, partition);
    try fs.writeFile(io, path, canonical);
}

/// The project directory whose partition contains `path`, when `path` is
/// inside a partition under `cache_root` that recorded its project.
/// Returns the partition and the project directory.
pub fn owningProject(allocator: std.mem.Allocator, io: std.Io, cache_root: []const u8, path: []const u8) !?struct { partition: []u8, project_root: []u8 } {
    const projects = try projectsDir(allocator, cache_root);
    defer allocator.free(projects);
    if (!std.mem.startsWith(u8, path, projects) or path.len <= projects.len or !std.fs.path.isSep(path[projects.len])) return null;
    const rest = path[projects.len + 1 ..];
    const name = rest[0 .. std.mem.indexOfAny(u8, rest, "/\\") orelse rest.len];
    if (name.len == 0) return null;
    const partition = try std.fs.path.join(allocator, &.{ projects, name });
    errdefer allocator.free(partition);
    const record = try std.fs.path.join(allocator, &.{ partition, project_root_file });
    defer allocator.free(record);
    const project_root = try recordedRoot(allocator, io, record) orelse {
        allocator.free(partition);
        return null;
    };
    return .{ .partition = partition, .project_root = project_root };
}

fn recordedRoot(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const bytes = fs.readFileAllocLimited(io, allocator, path, .limited(std.fs.max_path_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.StreamTooLong => return null,
        else => return err,
    };
    if (bytes.len == 0 or !std.fs.path.isAbsolute(bytes)) {
        allocator.free(bytes);
        return null;
    }
    return bytes;
}
