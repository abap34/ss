const std = @import("std");
const builtin = @import("builtin");

var requested = std.atomic.Value(u8).init(0);

/// The first SIGINT or SIGTERM cancels the command, whose deferred cleanup
/// stops child processes and removes temporary files. Another one while that
/// cleanup runs ends the process at once, as interactive tools do when the
/// user insists.
fn handle(signal: std.posix.SIG) callconv(.c) void {
    const number: u8 = @intCast(@backingInt(signal));
    if (requested.swap(number, .acq_rel) != 0) std.c._exit(128 + @as(c_int, number));
}

fn wait(io: std.Io) !u8 {
    while (true) {
        const signal = requested.load(.acquire);
        if (signal != 0) return signal;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

/// Cancel the command's I/O task before exiting so child processes and temporary
/// files are released by their existing deferred cleanup paths.
pub fn run(init: std.process.Init, comptime command: fn (std.process.Init) anyerror!void) !u8 {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        try command(init);
        return 0;
    }
    requested.store(0, .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var old_int: std.posix.Sigaction = undefined;
    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &old_int);
    std.posix.sigaction(.TERM, &action, &old_term);
    defer std.posix.sigaction(.INT, &old_int, null);
    defer std.posix.sigaction(.TERM, &old_term, null);

    const Result = union(enum) { finished: anyerror!void, interrupted: anyerror!u8 };
    var buffer: [2]Result = undefined;
    var tasks = std.Io.Select(Result).init(init.io, &buffer);
    defer while (tasks.cancel()) |_| {};
    try tasks.concurrent(.finished, command, .{init});
    try tasks.concurrent(.interrupted, wait, .{init.io});
    switch (try tasks.await()) {
        .finished => |result| {
            const signal = requested.load(.acquire);
            if (signal != 0) return 128 + signal;
            try result;
            return 0;
        },
        .interrupted => |signal| return 128 + try signal,
    }
}
