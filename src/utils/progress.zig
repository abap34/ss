const std = @import("std");

pub const Progress = struct {
    total: usize,
    current: usize = 0,
    started_at_ns: i128,
    last_step_at_ns: i128,
    enabled: bool = true,
    interactive: bool = false,
    status_active: bool = false,
    active_label: ?[]const u8 = null,

    pub fn init(total: usize) Progress {
        const now = monotonicNowNs();
        return .{
            .total = total,
            .started_at_ns = now,
            .last_step_at_ns = now,
            .interactive = @import("io.zig").isTerminal(.stderr),
        };
    }

    pub fn disabled(total: usize) Progress {
        var progress = init(total);
        progress.enabled = false;
        return progress;
    }

    pub fn step(self: *Progress, label: []const u8) void {
        std.debug.assert(self.active_label == null);
        self.finish(label);
    }

    pub fn complete(self: *Progress) void {
        const label = self.active_label orelse {
            std.debug.assert(false);
            return;
        };
        self.active_label = null;
        self.finish(label);
    }

    fn finish(self: *Progress, label: []const u8) void {
        std.debug.assert(self.current < self.total);
        const now = monotonicNowNs();
        const stage_elapsed_ns = now - self.last_step_at_ns;
        const total_elapsed_ns = now - self.started_at_ns;
        self.current += 1;
        self.last_step_at_ns = now;
        const replace_status = self.status_active;
        self.status_active = false;
        if (!self.enabled) return;
        if (replace_status) {
            std.debug.print("\r", .{});
        }
        printProgress(
            self.current,
            self.total,
            label,
            @intCast(@divTrunc(stage_elapsed_ns, std.time.ns_per_ms)),
            @intCast(@divTrunc(total_elapsed_ns, std.time.ns_per_ms)),
            replace_status,
        );
    }

    pub fn begin(self: *Progress, label: []const u8) void {
        std.debug.assert(self.active_label == null);
        std.debug.assert(self.current < self.total);
        self.active_label = label;
        self.showStatus(label, null);
    }

    pub fn detail(self: *Progress, label: []const u8, detail_current: usize, detail_total: usize) void {
        const stage_label = self.active_label orelse {
            std.debug.assert(false);
            return;
        };
        self.showStatus(stage_label, .{ .label = label, .current = detail_current, .total = detail_total });
    }

    fn showStatus(self: *Progress, label: []const u8, stage_detail: ?ProgressDetail) void {
        if (!self.enabled or !self.interactive) return;
        const now = monotonicNowNs();
        self.status_active = true;
        std.debug.print("\r", .{});
        printProgressBar(@min(self.current + 1, self.total), self.total, label);
        printElapsed(
            stage_detail,
            @intCast(@divTrunc(now - self.last_step_at_ns, std.time.ns_per_ms)),
            @intCast(@divTrunc(now - self.started_at_ns, std.time.ns_per_ms)),
        );
        std.debug.print("\x1b[K", .{});
    }

    pub fn abort(self: *Progress) void {
        const status_active = self.status_active;
        self.status_active = false;
        self.active_label = null;
        if (self.enabled and status_active) std.debug.print("\n", .{});
    }
};

const monotonicNowNs = @import("time.zig").monotonicNowNs;

fn printProgress(current: usize, total: usize, label: []const u8, stage_elapsed_ms: i64, total_elapsed_ms: i64, clear_eol: bool) void {
    printProgressBar(current, total, label);
    printElapsed(null, stage_elapsed_ms, total_elapsed_ms);
    if (clear_eol) std.debug.print("\x1b[K", .{});
    std.debug.print("\n", .{});
}

const ProgressDetail = struct {
    label: []const u8,
    current: usize,
    total: usize,
};

fn printProgressBar(current: usize, total: usize, label: []const u8) void {
    const width: usize = 18;
    const filled = if (total == 0) width else @min(width, (current * width) / total);
    var bar: [width]u8 = @splat(' ');
    @memset(bar[0..filled], '=');
    if (filled > 0 and filled < width) bar[filled - 1] = '>';
    std.debug.print("[{s}] {d}/{d} {s:<19}", .{ bar, current, total, label });
}

fn printElapsed(detail: ?ProgressDetail, stage_elapsed_ms: i64, total_elapsed_ms: i64) void {
    var stage_buf: [32]u8 = undefined;
    var total_buf: [32]u8 = undefined;
    const stage_text = formatDurationMsText(stage_elapsed_ms, &stage_buf) catch "<?>";
    const total_text = formatDurationMsText(total_elapsed_ms, &total_buf) catch "<?>";
    std.debug.print("  (", .{});
    if (detail) |value| std.debug.print("{s} {d}/{d}, ", .{ value.label, value.current, value.total });
    std.debug.print("{s:>8}, total {s:>8})", .{ stage_text, total_text });
}

fn formatDurationMsText(value: i64, buf: []u8) ![]const u8 {
    if (value < 1000) {
        return std.fmt.bufPrint(buf, "{d}ms", .{value});
    }

    const seconds = @as(f64, @floatFromInt(value)) / 1000.0;
    if (seconds < 10.0) {
        return std.fmt.bufPrint(buf, "{d:.2}s", .{seconds});
    } else if (seconds < 100.0) {
        return std.fmt.bufPrint(buf, "{d:.1}s", .{seconds});
    } else {
        return std.fmt.bufPrint(buf, "{d:.0}s", .{seconds});
    }
}
