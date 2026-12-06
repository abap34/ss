const std = @import("std");
const utils = @import("utils");
const builtin = @import("builtin");

/// The directory of `ss present` pages in a project's cache partition.
pub const directory = "present";

/// The page `ss present` writes without --output: one per entry file in the
/// project's cache partition `cache_dir`.
pub fn defaultOutputPath(allocator: std.mem.Allocator, io: std.Io, cache_dir: []const u8, entry_path: []const u8) ![]const u8 {
    const pages = try std.fs.path.join(allocator, &.{ cache_dir, directory });
    defer allocator.free(pages);
    try std.Io.Dir.cwd().createDirPath(io, pages);
    return std.fmt.allocPrint(allocator, "{s}/{x}.html", .{ pages, std.hash.Wyhash.hash(0, entry_path) });
}

pub fn documentUrl(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const absolute = try utils.fs.absolutePath(io, allocator, path);
    defer allocator.free(absolute);
    const uri = std.Uri{
        .scheme = "file",
        .host = .{ .raw = "" },
        .path = .{ .raw = absolute },
    };
    return std.fmt.allocPrint(allocator, "{f}", .{uri.fmt(.all)});
}

pub fn openBrowser(io: std.Io, url: []const u8) !void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .linux => &.{ "xdg-open", url },
        else => return error.BrowserOpenUnsupported,
    };
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) return error.BrowserOpenFailed,
        else => return error.BrowserOpenFailed,
    }
}
