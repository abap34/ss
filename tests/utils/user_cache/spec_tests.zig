const std = @import("std");
const utils = @import("utils");
const user_cache = utils.user_cache;
const testing = std.testing;

fn expectRoot(expected: []const u8, env: user_cache.Environment) !void {
    const actual = try user_cache.rootFrom(testing.allocator, env);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "user cache root: an absolute XDG_CACHE_HOME wins, otherwise ~/.cache" {
    try expectRoot("/xdg/ss", .{ .xdg_cache_home = "/xdg", .home = "/home/user" });
    try expectRoot("/xdg/ss", .{ .xdg_cache_home = "/xdg" });
    // The XDG specification ignores empty and relative values.
    try expectRoot("/home/user/.cache/ss", .{ .home = "/home/user" });
    try expectRoot("/home/user/.cache/ss", .{ .xdg_cache_home = "", .home = "/home/user" });
    try expectRoot("/home/user/.cache/ss", .{ .xdg_cache_home = "relative/cache", .home = "/home/user" });
    try testing.expectError(error.UserCacheUnavailable, user_cache.rootFrom(testing.allocator, .{}));
    try testing.expectError(error.UserCacheUnavailable, user_cache.rootFrom(testing.allocator, .{ .xdg_cache_home = "relative", .home = "" }));
    try testing.expectError(error.UserCacheUnavailable, user_cache.rootFrom(testing.allocator, .{ .home = "relative/home" }));
}

test "user cache root: the root is normalized" {
    try expectRoot("/cache/xdg/ss", .{ .xdg_cache_home = "/cache/sub/../xdg/" });
    try expectRoot("/cache/xdg/ss", .{ .xdg_cache_home = "/cache/./xdg//" });
    try expectRoot("/home/user/.cache/ss", .{ .home = "/home/other/../user" });
}

test "user cache partitions: a readable directory name and a hash of the full path" {
    var buffer: [user_cache.max_partition_name_bytes]u8 = undefined;
    const name = user_cache.partitionName(&buffer, "/work/My Deck");
    try testing.expectEqualStrings("My_Deck-", name[0 .. name.len - 16]);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("/work/My Deck", &digest, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(digest[0..8], .lower), name[name.len - 16 ..]);

    var other_buffer: [user_cache.max_partition_name_bytes]u8 = undefined;
    const other = user_cache.partitionName(&other_buffer, "/other/My Deck");
    try testing.expect(!std.mem.eql(u8, name, other));
    try testing.expectEqualStrings("My_Deck-", other[0 .. other.len - 16]);

    var root_buffer: [user_cache.max_partition_name_bytes]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, user_cache.partitionName(&root_buffer, "/"), "project-"));
    var long_buffer: [user_cache.max_partition_name_bytes]u8 = undefined;
    const long_name: [100]u8 = @splat('a');
    const long = user_cache.partitionName(&long_buffer, "/" ++ long_name);
    try testing.expectEqualStrings(long_name[0..48] ++ "-", long[0 .. long.len - 16]);
}

test "user cache partitions: every spelling of a directory shares one partition" {
    const io = testing.io;
    const allocator = testing.allocator;
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, "spelling");
    defer cwd.deleteTree(io, "spelling") catch {};
    try cwd.createDirPath(io, "spelling/project");
    try cwd.symLink(io, "project", "spelling/link", .{ .is_directory = true });

    const direct = try user_cache.projectDirIn(allocator, io, "/cache/ss", "spelling/project");
    defer allocator.free(direct);
    const linked = try user_cache.projectDirIn(allocator, io, "/cache/ss", "spelling/link");
    defer allocator.free(linked);
    const dotted = try user_cache.projectDirIn(allocator, io, "/cache/ss", "spelling/project/../project");
    defer allocator.free(dotted);
    try testing.expectEqualStrings(direct, linked);
    try testing.expectEqualStrings(direct, dotted);
    try testing.expect(std.mem.startsWith(u8, direct, "/cache/ss/projects/project-"));
}

test "user cache partitions: a claimed partition leads back to its project" {
    const io = testing.io;
    const allocator = testing.allocator;
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, "claims");
    defer cwd.deleteTree(io, "claims") catch {};
    try cwd.createDirPath(io, "claims/deck");
    const cache_root = try utils.fs.absolutePath(io, allocator, "claims/cache");
    defer allocator.free(cache_root);
    const project = try user_cache.canonicalPath(allocator, io, "claims/deck");
    defer allocator.free(project);

    const partition = try user_cache.projectDirIn(allocator, io, cache_root, project);
    defer allocator.free(partition);
    const inside = try std.fs.path.join(allocator, &.{ partition, "packages", "sources", "id", "lib.ss" });
    defer allocator.free(inside);
    // An unclaimed partition, and paths outside the cache, have no project.
    try testing.expect(try user_cache.owningProject(allocator, io, cache_root, inside) == null);
    try user_cache.claimProjectDir(allocator, io, partition, "claims/deck");
    try user_cache.claimProjectDir(allocator, io, partition, project);
    const owner = (try user_cache.owningProject(allocator, io, cache_root, inside)).?;
    defer allocator.free(owner.partition);
    defer allocator.free(owner.project_root);
    try testing.expectEqualStrings(partition, owner.partition);
    try testing.expectEqualStrings(project, owner.project_root);
    try testing.expect(try user_cache.owningProject(allocator, io, cache_root, project) == null);
    try testing.expect(try user_cache.owningProject(allocator, io, cache_root, cache_root) == null);
}
