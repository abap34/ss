//! The one worker pool for the page-parallel phases: layout, artifact
//! preload, page compilation and PDF page rendering. A task is an index into
//! the caller's work, and workers claim indices from a shared counter. Once a
//! task fails no further task starts; when every worker has stopped, `run`
//! returns the error of the lowest failed index.
const std = @import("std");
const profile = @import("profile.zig");

/// The most workers a phase starts when no job count is given. The phases
/// share caches and the allocator, and their speedup flattens beyond this.
/// An explicit job count (`--jobs` or the project's `jobs`) replaces it.
pub const automatic_worker_limit: usize = 8;

/// Workers for `task_count` tasks: the requested job count, else the CPU
/// count up to `automatic_worker_limit`, and never more than the tasks.
pub fn workerCount(task_count: usize, requested_jobs: ?usize) usize {
    if (task_count == 0) return 0;
    const wanted = requested_jobs orelse @min(std.Thread.getCpuCount() catch 1, automatic_worker_limit);
    return std.math.clamp(wanted, 1, task_count);
}

pub const Progress = struct {
    context: *anyopaque,
    completed: *const fn (context: *anyopaque, completed: usize, total: usize) void,
    /// Tasks finished before the pool started; they count as completed.
    already_completed: usize = 0,
    /// The total reported to `completed`; `already_completed` plus the
    /// pool's tasks when null.
    total: ?usize = null,
};

pub const Options = struct {
    worker_count: usize,
    /// Called after every finished task, one call at a time.
    progress: ?Progress = null,
    /// Receives the index of the task whose error `run` returns.
    failed_index: ?*usize = null,
};

/// Calls `context.runTask(index)` for every index below `task_count`.
/// `context` is a pointer whose `runTask(index: usize) anyerror!void` may run
/// on several threads at once. The calling thread works too; with a
/// `worker_count` of one or less it is the only worker.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    task_count: usize,
    context: anytype,
    options: Options,
) anyerror!void {
    var pool = Pool(@TypeOf(context)){
        .io = io,
        .context = context,
        .task_count = task_count,
        .progress = options.progress,
    };
    const helper_count = @min(options.worker_count, task_count) -| 1;
    if (helper_count == 0) {
        pool.work();
        return pool.result(options.failed_index);
    }
    const helpers = try allocator.alloc(std.Thread, helper_count);
    defer allocator.free(helpers);
    var started: usize = 0;
    defer for (helpers[0..started]) |thread| thread.join();
    while (started < helper_count) : (started += 1) {
        helpers[started] = profile.spawn(.{}, Pool(@TypeOf(context)).work, .{&pool}) catch |err| {
            pool.stopped.store(true, .release);
            return err;
        };
    }
    pool.work();
    for (helpers[0..started]) |thread| thread.join();
    started = 0;
    return pool.result(options.failed_index);
}

const Failure = struct {
    index: usize,
    err: anyerror,
};

fn Pool(comptime Context: type) type {
    return struct {
        const Self = @This();

        io: std.Io,
        context: Context,
        task_count: usize,
        progress: ?Progress,
        next: std.atomic.Value(usize) = .init(0),
        stopped: std.atomic.Value(bool) = .init(false),
        lock: std.Io.Mutex = .init,
        completed: usize = 0,
        failure: ?Failure = null,

        fn work(self: *Self) void {
            while (!self.stopped.load(.acquire)) {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= self.task_count) return;
                self.context.runTask(index) catch |err| {
                    self.fail(index, err);
                    return;
                };
                self.finish();
            }
        }

        fn finish(self: *Self) void {
            const progress = self.progress orelse return;
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            self.completed += 1;
            const total = progress.total orelse progress.already_completed + self.task_count;
            progress.completed(progress.context, progress.already_completed + self.completed, total);
        }

        fn fail(self: *Self, index: usize, err: anyerror) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            self.stopped.store(true, .release);
            if (self.failure == null or index < self.failure.?.index) self.failure = .{ .index = index, .err = err };
        }

        fn result(self: *const Self, failed_index: ?*usize) anyerror!void {
            const failure = self.failure orelse return;
            if (failed_index) |out| out.* = failure.index;
            return failure.err;
        }
    };
}
