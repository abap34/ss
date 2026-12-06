const std = @import("std");
const utils = @import("utils");
const work_pool = utils.work_pool;
const testing = std.testing;

const Squares = struct {
    outputs: []usize,

    pub fn runTask(self: *Squares, index: usize) anyerror!void {
        self.outputs[index] = index * index;
    }
};

test "work pool runs every task once on several workers" {
    var outputs: [64]usize = @splat(0);
    var tasks = Squares{ .outputs = &outputs };
    try work_pool.run(testing.allocator, testing.io, outputs.len, &tasks, .{ .worker_count = 4 });
    for (outputs, 0..) |value, index| try testing.expectEqual(index * index, value);
}

const Failing = struct {
    failing: []const usize,
    ran: [32]std.atomic.Value(bool) = @splat(.init(false)),

    pub fn runTask(self: *Failing, index: usize) anyerror!void {
        self.ran[index].store(true, .release);
        for (self.failing) |failing| {
            if (failing == index) return if (index % 2 == 0) error.EvenTaskFailed else error.OddTaskFailed;
        }
    }
};

test "work pool returns the error of the lowest failed task" {
    for ([_]usize{ 1, 4 }) |worker_count| {
        var tasks = Failing{ .failing = &.{ 8, 3 } };
        var failed_index: usize = std.math.maxInt(usize);
        const result = work_pool.run(testing.allocator, testing.io, tasks.ran.len, &tasks, .{
            .worker_count = worker_count,
            .failed_index = &failed_index,
        });
        // Tasks are claimed in index order, so task 3 always runs; task 8 may
        // fail first on another worker, but the lower index decides.
        try testing.expectError(error.OddTaskFailed, result);
        try testing.expectEqual(@as(usize, 3), failed_index);
        if (worker_count == 1) {
            try testing.expect(!tasks.ran[4].load(.acquire));
        }
    }
}

const ProgressRecorder = struct {
    calls: usize = 0,
    last_completed: usize = 0,
    total: usize = 0,
    inside: bool = false,

    fn record(context: *anyopaque, completed: usize, total: usize) void {
        const self: *ProgressRecorder = @ptrCast(@alignCast(context));
        // Calls never overlap, so this field is never seen set.
        std.debug.assert(!self.inside);
        self.inside = true;
        defer self.inside = false;
        self.calls += 1;
        std.debug.assert(completed > self.last_completed);
        self.last_completed = completed;
        self.total = total;
    }
};

test "work pool reports progress one call at a time from the already completed count" {
    var outputs: [40]usize = @splat(0);
    var tasks = Squares{ .outputs = &outputs };
    var recorder = ProgressRecorder{};
    try work_pool.run(testing.allocator, testing.io, outputs.len, &tasks, .{
        .worker_count = 6,
        .progress = .{ .context = &recorder, .completed = ProgressRecorder.record, .already_completed = 10, .total = 50 },
    });
    try testing.expectEqual(@as(usize, 40), recorder.calls);
    try testing.expectEqual(@as(usize, 50), recorder.last_completed);
    try testing.expectEqual(@as(usize, 50), recorder.total);
}

test "work pool worker count honours the request, the automatic limit and the task count" {
    try testing.expectEqual(@as(usize, 0), work_pool.workerCount(0, null));
    try testing.expectEqual(@as(usize, 1), work_pool.workerCount(1, null));
    try testing.expectEqual(@as(usize, 3), work_pool.workerCount(3, 12));
    try testing.expectEqual(@as(usize, 12), work_pool.workerCount(100, 12));
    try testing.expectEqual(@as(usize, 1), work_pool.workerCount(100, 0));
    try testing.expect(work_pool.workerCount(100, null) <= work_pool.automatic_worker_limit);
}
