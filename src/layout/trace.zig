const Workspace = @import("workspace.zig").Workspace;
const std = @import("std");
const model = @import("model");
const utils = @import("utils");
const graph = @import("graph.zig");

const AxisState = model.AxisState;
const Constraint = model.Constraint;
const Defaults = @import("document.zig").Defaults;
const json = utils.json;

/// Where a layout trace goes. A session that begins replaces what an earlier
/// session wrote, so a document solved twice to explain a failure leaves one
/// trace document.
pub const Output = union(enum) {
    /// A file, truncated when a session begins.
    path: []const u8,
    /// Memory owned by the caller and allocated with the document state's
    /// allocator, cleared when a session begins. Standard output cannot be
    /// truncated, so a command tracing to it collects the trace here and
    /// writes it out once.
    buffer: *std.ArrayList(u8),
};

pub const Session = struct {
    output: ?Output = null,
    json_events: usize = 0,
    run_id: usize = 0,
    pending_messages: std.ArrayList(TraceMessage) = .empty,
    failure: ?graph.TraceFailure = null,
    failure_target: ?*graph.TraceFailure = null,

    pub fn begin(
        self: *Session,
        allocator: std.mem.Allocator,
        output: ?Output,
        failure_target: ?*graph.TraceFailure,
    ) !void {
        if (failure_target) |target| target.* = .{};
        self.* = .{
            .output = output,
            .failure_target = failure_target,
        };
        errdefer self.reset(allocator);

        if (self.output) |target| {
            writeOutput(allocator, target, JsonPrefix, .truncate) catch |err| {
                self.recordFailure(.output, "initialize layout trace output", err);
                return error.LayoutTraceFailed;
            };
        }
    }

    pub fn end(self: *Session, allocator: std.mem.Allocator) !void {
        defer self.reset(allocator);
        var finish_failure: ?anyerror = null;
        if (self.output) |target| {
            writeOutput(allocator, target, JsonSuffix, .append) catch |err| {
                finish_failure = err;
            };
        }
        if (self.failure != null) return error.LayoutTraceFailed;
        if (finish_failure) |err| {
            self.recordFailure(.output, "finish layout trace output", err);
            return error.LayoutTraceFailed;
        }
    }

    pub fn abort(self: *Session, allocator: std.mem.Allocator) void {
        defer self.reset(allocator);
        if (self.output) |target| {
            writeOutput(allocator, target, JsonSuffix, .append) catch {};
        }
    }

    fn reset(self: *Session, allocator: std.mem.Allocator) void {
        self.clearPendingMessages(allocator);
        self.pending_messages.deinit(allocator);
        self.* = .{};
    }

    fn recordFailure(self: *Session, kind: graph.TraceFailureKind, operation: []const u8, cause: anyerror) void {
        if (self.failure != null) return;
        const failure = graph.TraceFailure{
            .kind = kind,
            .operation = operation,
            .cause = cause,
        };
        self.failure = failure;
        if (self.failure_target) |target| target.* = failure;
    }

    pub fn shouldTraceAxisPass(self: *const Session, workspace: *const graph.AxisWorkspace) bool {
        if (!workspace.owns_states) return false;
        return self.output != null and self.failure == null;
    }

    pub fn nextRunId(self: *Session) usize {
        self.run_id += 1;
        return self.run_id;
    }

    pub fn recordDefaultConstraints(
        self: *Session,
        allocator: std.mem.Allocator,
        workspace: *const graph.AxisWorkspace,
        constraints: []const Constraint,
    ) void {
        if (self.output == null or self.failure != null) return;
        for (constraints) |constraint| {
            if (graph.anchorAxis(constraint.target_anchor) != workspace.axis) continue;
            var snapshot = captureSnapshot(allocator, workspace) catch |err| {
                self.recordFailure(.materialization, "capture layout trace constraint state", err);
                return;
            };
            self.pending_messages.append(allocator, .{
                .kind = .default_constraint,
                .constraint = constraint,
                .axis = workspace.axis,
                .soft = true,
                .affected_node = constraint.target_node,
                .snapshot = snapshot,
            }) catch |err| {
                self.recordFailure(.materialization, "record layout trace constraint state", err);
                snapshot.deinit(allocator);
                return;
            };
        }
    }

    pub fn recordConstraintPropagation(
        self: *Session,
        allocator: std.mem.Allocator,
        workspace: *const graph.AxisWorkspace,
        constraint: Constraint,
        is_soft: bool,
        reverse: bool,
    ) void {
        if (self.output == null or self.failure != null) return;
        if (graph.anchorAxis(constraint.target_anchor) != workspace.axis) return;
        const affected_node: ?model.NodeId = if (reverse) switch (constraint.source) {
            .page => null,
            .node => |node_source| node_source.node_id,
        } else constraint.target_node;
        const affected_state = if (affected_node) |node_id| blk: {
            const index = workspace.indexOf(node_id) orelse break :blk null;
            break :blk workspace.states[index];
        } else null;
        var snapshot = captureSnapshot(allocator, workspace) catch |err| {
            self.recordFailure(.materialization, "capture layout trace propagation state", err);
            return;
        };
        self.pending_messages.append(allocator, .{
            .kind = .propagation,
            .constraint = constraint,
            .axis = workspace.axis,
            .soft = is_soft,
            .reverse = reverse,
            .affected_node = affected_node,
            .affected_state = affected_state,
            .snapshot = snapshot,
        }) catch |err| {
            self.recordFailure(.materialization, "record layout trace propagation state", err);
            snapshot.deinit(allocator);
        };
    }

    pub fn axisPassBegin(
        self: *Session,
        allocator: std.mem.Allocator,
        state: *Workspace,
        workspace: *const graph.AxisWorkspace,
        run_id: usize,
    ) void {
        const summary = summarizeAxisStates(workspace.states);
        self.emitEvent(allocator, state, workspace, .{
            .name = "begin",
            .run_id = run_id,
            .summary = summary,
        });
    }

    pub fn axisPassIteration(
        self: *Session,
        allocator: std.mem.Allocator,
        state: *Workspace,
        run_id: usize,
        workspace: *const graph.AxisWorkspace,
        pass: usize,
        local_iterations: usize,
        changed: bool,
        group_bounds_changed: bool,
        group_targets_changed: bool,
        group_sources_changed: bool,
        soft_group_sources_changed: bool,
    ) void {
        const summary = summarizeAxisStates(workspace.states);
        self.emitEvent(allocator, state, workspace, .{
            .name = "iteration",
            .run_id = run_id,
            .pass = pass + 1,
            .local_iterations = local_iterations,
            .changed = changed,
            .group_bounds_changed = group_bounds_changed,
            .group_targets_changed = group_targets_changed,
            .group_sources_changed = group_sources_changed,
            .soft_group_sources_changed = soft_group_sources_changed,
            .summary = summary,
        });
    }

    pub fn axisPassEnd(
        self: *Session,
        allocator: std.mem.Allocator,
        state: *Workspace,
        run_id: usize,
        workspace: *const graph.AxisWorkspace,
        iteration_count: usize,
        converged: bool,
    ) void {
        const summary = summarizeAxisStates(workspace.states);
        self.emitEvent(allocator, state, workspace, .{
            .name = "end",
            .run_id = run_id,
            .iterations = iteration_count,
            .converged = converged,
            .summary = summary,
        });
    }

    fn emitEvent(self: *Session, allocator: std.mem.Allocator, state: *Workspace, workspace: *const graph.AxisWorkspace, event: Event) void {
        if (self.output == null or self.failure != null) return;

        var buffer = std.ArrayList(u8).empty;
        defer buffer.deinit(allocator);
        self.appendEventJson(allocator, &buffer, state, workspace, event) catch |err| {
            self.recordFailure(.materialization, "encode layout trace event", err);
            return;
        };

        if (self.output) |target| {
            appendEvent(allocator, target, buffer.items, &self.json_events) catch |err| {
                self.recordFailure(.output, "write layout trace event", err);
            };
        }
        self.clearPendingMessages(allocator);
    }

    fn appendEventJson(self: *const Session, allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), state: *Workspace, workspace: *const graph.AxisWorkspace, event: Event) !void {
        var object = try json.Object.beginBuffer(allocator, buffer);
        try object.stringField("event", event.name);
        try object.intField("run", event.run_id);
        try object.intField("page_id", workspace.graph.page_id);
        try object.stringField("axis", axisName(workspace.axis));
        try object.floatField("page_width", Defaults.width);
        try object.floatField("page_height", Defaults.height);
        try object.intField("nodes", workspace.states.len);
        try object.intField("soft_constraints", workspace.soft_constraints.len);
        var placement_roots = try object.arrayField("placement_roots");
        for (workspace.graph.placement_root_ids) |node_id| try placement_roots.intItem(node_id);
        try placement_roots.end();
        try object.optionalIntField("pass", event.pass);
        try object.optionalIntField("local_iterations", event.local_iterations);
        try object.optionalBoolField("changed", event.changed);
        try object.optionalIntField("iterations", event.iterations);
        try object.optionalBoolField("converged", event.converged);

        var group_object = try object.objectField("groups");
        try group_object.optionalBoolField("bounds_changed", event.group_bounds_changed);
        try group_object.optionalBoolField("targets_changed", event.group_targets_changed);
        try group_object.optionalBoolField("sources_changed", event.group_sources_changed);
        try group_object.optionalBoolField("soft_sources_changed", event.soft_group_sources_changed);
        try group_object.end();

        var summary = try object.objectField("summary");
        try summary.intField("start_known", event.summary.start_known);
        try summary.intField("size_known", event.summary.size_known);
        try summary.intField("end_known", event.summary.end_known);
        try summary.intField("center_known", event.summary.center_known);
        try summary.intField("complete", event.summary.complete);
        try summary.intField("default_size", event.summary.default_size);
        try summary.end();

        var messages = try object.arrayField("messages");
        for (self.pending_messages.items) |message| {
            var item = try messages.objectItem();
            try appendTraceMessage(&item, state, message);
            try item.end();
        }
        try messages.end();

        try appendStateArray(&object, state, "states", workspace.graph.child_ids, workspace.states);

        try object.end();
    }

    fn clearPendingMessages(self: *Session, allocator: std.mem.Allocator) void {
        for (self.pending_messages.items) |*message| {
            message.deinit(allocator);
        }
        self.pending_messages.clearRetainingCapacity();
    }
};

const Event = struct {
    name: []const u8,
    run_id: usize,
    pass: ?usize = null,
    local_iterations: ?usize = null,
    changed: ?bool = null,
    group_bounds_changed: ?bool = null,
    group_targets_changed: ?bool = null,
    group_sources_changed: ?bool = null,
    soft_group_sources_changed: ?bool = null,
    iterations: ?usize = null,
    converged: ?bool = null,
    summary: AxisTraceSummary,
};

fn appendEvent(allocator: std.mem.Allocator, output: Output, event_json: []const u8, count: *usize) !void {
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(allocator);
    if (count.* != 0) try buffer.appendSlice(allocator, ",\n");
    try buffer.appendSlice(allocator, event_json);
    try writeOutput(allocator, output, buffer.items, .append);
    count.* += 1;
}

fn appendStateArray(object: *json.Object, state: *Workspace, field_name: []const u8, child_ids: []const model.NodeId, axis_states: []const AxisState) !void {
    var states = try object.arrayField(field_name);
    for (child_ids, axis_states) |child_id, axis_state| {
        const node = state.source.getNode(child_id) orelse continue;
        var item = try states.objectItem();
        try item.intField("id", child_id);
        try item.stringField("name", node.name);
        try item.stringField("kind", @tagName(node.kind));
        try appendAxisState(&item, axis_state);
        try item.end();
    }
    try states.end();
}

const MessageKind = enum {
    propagation,
    default_constraint,
};

const TraceMessage = struct {
    kind: MessageKind,
    constraint: Constraint,
    axis: model.Axis,
    soft: bool = false,
    reverse: bool = false,
    affected_node: ?model.NodeId = null,
    affected_state: ?AxisState = null,
    snapshot: TraceSnapshot = .{},

    fn deinit(self: *TraceMessage, allocator: std.mem.Allocator) void {
        self.snapshot.deinit(allocator);
        self.* = undefined;
    }
};

fn appendTraceMessage(object: *json.Object, state: *Workspace, message: TraceMessage) !void {
    try object.stringField("kind", messageKindName(message.kind));
    try object.stringField("axis", axisName(message.axis));
    try object.boolField("soft", message.soft);
    try object.boolField("reverse", message.reverse);

    var constraint = try object.objectField("constraint");
    try appendConstraint(&constraint, state, message.constraint);
    try constraint.end();

    if (message.reverse) {
        var from = try object.objectField("from");
        try appendNodeEndpoint(&from, state, message.constraint.target_node, message.constraint.target_anchor);
        try from.end();

        const source = switch (message.constraint.source) {
            .page => unreachable,
            .node => |node_source| node_source,
        };
        var to = try object.objectField("to");
        try appendNodeEndpoint(&to, state, source.node_id, source.anchor);
        try to.end();
    } else {
        var from = try object.objectField("from");
        try appendConstraintSourceEndpoint(&from, state, message.constraint.source);
        try from.end();

        var to = try object.objectField("to");
        try appendNodeEndpoint(&to, state, message.constraint.target_node, message.constraint.target_anchor);
        try to.end();
    }

    if (message.affected_node) |node_id| {
        var affected = try object.objectField("affected");
        try appendNodeEndpoint(&affected, state, node_id, affectedAnchor(message));
        try affected.end();
    }
    if (message.affected_state) |axis_state| {
        var state_object = try object.objectField("state");
        try appendAxisState(&state_object, axis_state);
        try state_object.end();
    }
    try appendStateArray(object, state, "states", message.snapshot.child_ids, message.snapshot.states);
}

fn appendAxisState(object: *json.Object, state: AxisState) !void {
    try object.optionalFloatField("start", state.start);
    try object.optionalFloatField("size", state.size);
    try object.optionalFloatField("end", state.end);
    try object.optionalFloatField("center", state.center);
    try object.boolField("complete", state.start != null and state.size != null and state.end != null and state.center != null);
    try object.boolField("default_size", state.size_is_default);
}

const TraceSnapshot = struct {
    child_ids: []model.NodeId = &.{},
    states: []AxisState = &.{},

    fn deinit(self: *TraceSnapshot, allocator: std.mem.Allocator) void {
        if (self.child_ids.len != 0) allocator.free(self.child_ids);
        if (self.states.len != 0) allocator.free(self.states);
        self.* = .{};
    }
};

fn captureSnapshot(allocator: std.mem.Allocator, workspace: *const graph.AxisWorkspace) !TraceSnapshot {
    const child_ids = try allocator.dupe(model.NodeId, workspace.graph.child_ids);
    errdefer allocator.free(child_ids);
    const states = try allocator.dupe(AxisState, workspace.states);
    return .{
        .child_ids = child_ids,
        .states = states,
    };
}

fn affectedAnchor(message: TraceMessage) model.Anchor {
    if (message.reverse) {
        return switch (message.constraint.source) {
            .page => message.constraint.target_anchor,
            .node => |node_source| node_source.anchor,
        };
    }
    return message.constraint.target_anchor;
}

fn appendConstraint(object: *json.Object, state: *Workspace, constraint: Constraint) !void {
    try model.SourceOrigin.writeJsonField(object, "origin", constraint.origin);
    try object.stringField("target_anchor", anchorName(constraint.target_anchor));
    try object.floatField("offset", constraint.offset);

    var target = try object.objectField("target");
    try appendNodeEndpoint(&target, state, constraint.target_node, constraint.target_anchor);
    try target.end();

    var source = try object.objectField("source");
    try appendConstraintSourceEndpoint(&source, state, constraint.source);
    try source.end();
}

fn appendConstraintSourceEndpoint(object: *json.Object, state: *Workspace, source: model.ConstraintSource) !void {
    switch (source) {
        .page => |anchor| {
            try object.stringField("type", "page");
            try object.stringField("name", "page");
            try object.stringField("anchor", anchorName(anchor));
        },
        .node => |node_source| try appendNodeEndpoint(object, state, node_source.node_id, node_source.anchor),
    }
}

fn appendNodeEndpoint(object: *json.Object, state: *Workspace, node_id: model.NodeId, anchor: model.Anchor) !void {
    const node = state.source.getNode(node_id);
    try object.stringField("type", "node");
    try object.intField("id", node_id);
    try object.stringField("name", if (node) |value| value.name else "unknown");
    try object.stringField("anchor", anchorName(anchor));
}

const AxisTraceSummary = struct {
    start_known: usize = 0,
    size_known: usize = 0,
    end_known: usize = 0,
    center_known: usize = 0,
    complete: usize = 0,
    default_size: usize = 0,
};

fn summarizeAxisStates(states: []const AxisState) AxisTraceSummary {
    var summary = AxisTraceSummary{};
    for (states) |state| {
        const has_start = state.start != null;
        const has_size = state.size != null;
        const has_end = state.end != null;
        const has_center = state.center != null;
        if (has_start) summary.start_known += 1;
        if (has_size) summary.size_known += 1;
        if (has_end) summary.end_known += 1;
        if (has_center) summary.center_known += 1;
        if (has_start and has_size and has_end and has_center) summary.complete += 1;
        if (state.size_is_default) summary.default_size += 1;
    }
    return summary;
}

fn axisName(axis: model.Axis) []const u8 {
    return switch (axis) {
        .horizontal => "horizontal",
        .vertical => "vertical",
    };
}

fn anchorName(anchor: model.Anchor) []const u8 {
    return switch (anchor) {
        .left => "left",
        .right => "right",
        .top => "top",
        .bottom => "bottom",
        .center_x => "center_x",
        .center_y => "center_y",
    };
}

fn messageKindName(kind: MessageKind) []const u8 {
    return switch (kind) {
        .propagation => "propagation",
        .default_constraint => "default_constraint",
    };
}

const WriteMode = enum {
    truncate,
    append,
};

fn writeOutput(allocator: std.mem.Allocator, output: Output, bytes: []const u8, mode: WriteMode) !void {
    switch (output) {
        .path => |path| try writePath(allocator, path, bytes, mode),
        .buffer => |buffer| {
            if (mode == .truncate) buffer.clearRetainingCapacity();
            try buffer.appendSlice(allocator, bytes);
        },
    }
}

fn writePath(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: WriteMode) !void {
    const zpath = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(zpath);

    const flags: std.c.O = switch (mode) {
        .truncate => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        .append => .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
    };
    const fd = openPath(zpath.ptr, flags) catch |err| return err;
    defer _ = std.c.close(fd);

    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        switch (std.posix.errno(written)) {
            .SUCCESS => {},
            .INTR => continue,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            .PIPE => return error.BrokenPipe,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        if (written == 0) return error.InputOutput;
        offset += @intCast(written);
    }
}

fn openPath(path: [*:0]const u8, flags: std.c.O) !std.c.fd_t {
    while (true) {
        const fd = std.c.open(path, flags, @as(std.c.mode_t, 0o644));
        switch (std.posix.errno(fd)) {
            .SUCCESS => return fd,
            .INTR => continue,
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ISDIR => return error.IsDir,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            .IO => return error.InputOutput,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

const JsonPrefix =
    \\{"schema":2,"kind":"ss-layout-trace","events":[
;

const JsonSuffix =
    \\]}
    \\
;
