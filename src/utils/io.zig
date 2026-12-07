const std = @import("std");

pub const Output = enum { stdout, stderr };

pub fn writeStdoutAll(io: std.Io, bytes: []const u8) !void {
    return writeAll(io, .stdout, bytes);
}

/// Fails with `error.StdoutClosed` when the reader of standard output has
/// closed it, so the command can end quietly with
/// `utils.err.stdout_closed_status`.
pub fn writeAll(io: std.Io, output: Output, bytes: []const u8) !void {
    const file = if (output == .stdout) std.Io.File.stdout() else std.Io.File.stderr();
    file.writeStreamingAll(io, bytes) catch |err| {
        if (output == .stdout and err == error.BrokenPipe) return error.StdoutClosed;
        return err;
    };
}

pub fn print(io: std.Io, output: Output, comptime format: []const u8, args: anytype) !void {
    var buffer: [16384]u8 = undefined;
    try writeAll(io, output, try std.fmt.bufPrint(&buffer, format, args));
}

pub fn isTerminal(output: Output) bool {
    return std.c.isatty(if (output == .stdout) @as(c_int, 1) else 2) == 1;
}
