const std = @import("std");

/// Opens the lock file beside the render cache `dir`. It stays outside the
/// removable tree so every process locks the same file.
pub fn open(io: std.Io, dir: []const u8, lock: std.Io.File.Lock, nonblocking: bool) !std.Io.File {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}.lock", .{dir}) catch return error.NameTooLong;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(dir)) |parent| try cwd.createDirPath(io, parent);
    return cwd.createFile(io, path, .{
        .read = true,
        .truncate = false,
        .lock = lock,
        .lock_nonblocking = nonblocking,
    });
}
