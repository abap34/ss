//! Error reasons and the settings of command output: the diagnostic level
//! and color mode. Rendering diagnostics, which needs the document model,
//! lives in the `diagnostic` module (src/diagnostics/report.zig).
const std = @import("std");

pub const DiagnosticLevel = enum {
    warning,
    @"error",
    off,
};

pub const ColorMode = enum {
    auto,
    always,
    never,
};

var diagnostic_level: DiagnosticLevel = .warning;

var color_mode: ColorMode = .auto;

pub fn parseDiagnosticLevel(value: []const u8) ?DiagnosticLevel {
    return std.meta.stringToEnum(DiagnosticLevel, value);
}

pub fn setDiagnosticLevel(level: DiagnosticLevel) void {
    diagnostic_level = level;
}

pub fn diagnosticLevel() DiagnosticLevel {
    return diagnostic_level;
}

pub fn setColorMode(mode: ColorMode) void {
    color_mode = mode;
}

pub fn colorMode() ColorMode {
    return color_mode;
}

pub fn formatErrorReason(buf: []u8, err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied; check the file and parent-directory permissions",
        error.FileNotFound => "the path was not found",
        error.NotDir => "a path component is not a directory",
        error.IsDir => "a file was expected, but the path is a directory",
        error.PathAlreadyExists => "a file or directory already exists at the destination",
        error.DirNotEmpty => "the destination directory is not empty",
        error.FileBusy, error.DeviceBusy => "the path is busy; close programs using it and retry",
        error.PipeBusy => "the named pipe is busy; wait for the other process and retry",
        error.WouldBlock => "the file operation could not complete immediately; release any file lock and retry",
        error.LockViolation => "another process holds an incompatible file lock; close it and retry",
        error.FileLocksUnsupported => "the file system does not support the required file locks",
        error.SymLinkLoop => "the path contains a symbolic-link cycle",
        error.BadPathName => "the path contains a name that the operating system cannot represent",
        error.NameTooLong => "the path is longer than the operating system supports",
        error.LinkQuotaExceeded => "the file system cannot create another link at this path",
        error.CrossDevice => "the operation cannot move a file across file systems",
        error.FileTooBig, error.StreamTooLong => "the file exceeds the supported size limit",
        error.ReadOnlyFileSystem => "the destination is on a read-only file system",
        error.NoSpaceLeft => "the destination file system has no free space",
        error.DiskQuota => "the destination file system quota is exhausted",
        error.ProcessFdQuotaExceeded => "the process has too many open files; close unused files and retry",
        error.SystemFdQuotaExceeded => "the system has too many open files; close unused files and retry",
        error.InputOutput => "the operating system reported an input/output failure",
        error.FileSystem => "the file system rejected the operation",
        error.SystemResources => "the operating system does not have enough resources to complete the operation",
        error.OperationUnsupported => "the file system does not support this operation",
        error.NoDevice => "the requested device is unavailable",
        error.NetworkNotFound => "the network path was not found",
        error.NetworkDown => "the network required for this path is unavailable",
        error.UnrecognizedVolume => "the operating system does not recognize the destination file system",
        error.AntivirusInterference => "antivirus software blocked the file operation; retry or exclude this path from scanning",
        error.NotOpenForReading => "the file handle is not open for reading",
        error.NotOpenForWriting => "the file handle is not open for writing",
        error.Streaming => "the stream does not support the requested file operation",
        error.HardwareFailure => "the storage device reported a hardware failure",
        error.BrokenPipe => "the output stream was closed before the command finished",
        error.WriteFailed => "the output writer could not write to the destination",
        error.Canceled => "the operation was canceled",
        error.OutOfMemory => "the process ran out of memory",
        error.InvalidMarkdownCodeLineHighlight => "invalid Markdown code line highlight; use positive line numbers or ascending ranges, separated by commas, such as {2-4,7}",
        error.MarkdownCodeLineHighlightOutOfBounds => "Markdown code line highlight refers to a line outside the code block",
        error.InvalidMarkdownTableColumnWidth => "invalid Markdown table column width; use auto, a positive width in pt, or a positive weight in fr",
        error.CurrentWorkingDirectoryUnavailable, error.CurrentDirUnlinked => "the current working directory is no longer accessible",
        else => std.fmt.bufPrint(buf, "the operation failed ({s})", .{@errorName(err)}) catch "the operation failed",
    };
}

pub fn isFileSystemError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.PathAlreadyExists,
        error.DirNotEmpty,
        error.FileBusy,
        error.DeviceBusy,
        error.PipeBusy,
        error.WouldBlock,
        error.LockViolation,
        error.FileLocksUnsupported,
        error.SymLinkLoop,
        error.BadPathName,
        error.NameTooLong,
        error.LinkQuotaExceeded,
        error.CrossDevice,
        error.FileTooBig,
        error.StreamTooLong,
        error.ReadOnlyFileSystem,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.InputOutput,
        error.FileSystem,
        error.SystemResources,
        error.OperationUnsupported,
        error.NoDevice,
        error.NetworkNotFound,
        error.NetworkDown,
        error.UnrecognizedVolume,
        error.AntivirusInterference,
        error.NotOpenForReading,
        error.NotOpenForWriting,
        error.Streaming,
        error.HardwareFailure,
        error.BrokenPipe,
        error.WriteFailed,
        => true,
        else => false,
    };
}

/// The message of a failed file operation; the caller reports its code.
pub fn formatPathFailure(
    buf: []u8,
    operation: []const u8,
    path: []const u8,
    err: anyerror,
) []const u8 {
    var reason_buf: [256]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "could not {s} '{s}': {s}",
        .{ operation, path, formatErrorReason(&reason_buf, err) },
    ) catch "the file operation failed and its message was too long to print";
}

pub fn formatBuildFailure(buf: []u8, err: anyerror) []const u8 {
    var reason_buf: [256]u8 = undefined;
    return std.fmt.bufPrint(buf, "the document could not be built: {s}", .{formatErrorReason(&reason_buf, err)}) catch
        "the document could not be built";
}

/// Prints a command failure and returns the error that tells the CLI entry
/// point the failure has already been described.
pub fn failCommand(comptime fmt: []const u8, args: anytype) error{Reported} {
    std.debug.print(fmt ++ "\n", args);
    return error.Reported;
}

/// Whether a command already wrote the message for this failure.
pub fn isReported(err: anyerror) bool {
    return err == error.Reported or err == error.DiagnosticsFailed or err == error.InvalidOutputPath;
}

pub fn printCommandFailure(err: anyerror) void {
    var reason_buf: [256]u8 = undefined;
    std.debug.print("CommandFailed: {s}\n", .{formatErrorReason(&reason_buf, err)});
}

pub fn useColorFor(output: @import("io.zig").Output) bool {
    return switch (color_mode) {
        .auto => std.c.getenv("NO_COLOR") == null and !envEquals("CLICOLOR", "0") and @import("io.zig").isTerminal(output),
        .always => true,
        .never => false,
    };
}

fn envEquals(name: [:0]const u8, expected: []const u8) bool {
    const value = std.c.getenv(name) orelse return false;
    return std.mem.eql(u8, std.mem.span(value), expected);
}
