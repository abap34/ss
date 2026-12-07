//! The source locations render failures are reported at, and the
//! diagnostics of failed preloads, commands and measurements.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const render_text = @import("render_text");
const items = @import("../items.zig");
const preload = @import("preload.zig");
const DrawContext = items.DrawContext;
const CommandFailure = items.CommandFailure;
const ObjectCommand = items.ObjectCommand;
const PreloadTask = preload.PreloadTask;
const collectObjectPreloads = preload.collectObjectPreloads;
const preloadTaskTarget = preload.preloadTaskTarget;
const preloadTaskLabel = preload.preloadTaskLabel;
const freePreloadTasks = preload.freePreloadTasks;
const preloadOne = preload.preloadOne;

pub const RenderDiagnosticTarget = struct {
    page_id: ?core.NodeId = null,
    node_id: ?core.NodeId = null,
    origin: ?core.SourceOrigin = null,
    content_provenance: []const core.ContentProvenance = &.{},
    content_start: ?usize = null,
    content_end: ?usize = null,
};

pub fn preparedObjectDiagnosticTarget(page_id: core.NodeId, object: *const core.prepared.PreparedObject) RenderDiagnosticTarget {
    return .{
        .page_id = page_id,
        .node_id = object.node_id,
        .origin = object.origin,
        .content_provenance = object.content_provenance,
    };
}

pub fn objectDiagnosticTarget(command: *const ObjectCommand) RenderDiagnosticTarget {
    return .{
        .page_id = command.page_id,
        .node_id = command.node_id,
        .origin = command.origin,
        .content_provenance = command.content_provenance,
    };
}

pub fn targetWithContentSpan(target: RenderDiagnosticTarget, start: usize, end: usize) RenderDiagnosticTarget {
    var refined = target;
    refined.content_start = start;
    refined.content_end = end;
    return refined;
}

pub fn addPreloadRenderDiagnostic(state: anytype, task: PreloadTask, err: anyerror, failure: ?*const CommandFailure) !void {
    const target = preloadTaskTarget(task);
    try addTargetedRenderDiagnostic(state, target, preloadTaskLabel(task), err, failure);
}

fn addTargetedRenderDiagnostic(
    state: anytype,
    target: RenderDiagnosticTarget,
    label: []const u8,
    err: anyerror,
    failure: ?*const CommandFailure,
) !void {
    var resolved_target = target;
    if (failure) |detail| {
        if (detail.content_start) |start| {
            if (detail.content_end) |end| resolved_target = targetWithContentSpan(resolved_target, start, end);
        }
    }
    const origin = preloadTaskDiagnosticOrigin(resolved_target);
    var detail_buffer: [512]u8 = undefined;
    const recorded_message = if (failure) |value| value.message else null;
    const font_diagnostic = render_text.diagnosticForError(err);
    const detail = recorded_message orelse
        (if (font_diagnostic) |code| core.catalog.entry(code).template.? else null) orelse
        renderFailureDiagnosticMessage(&detail_buffer, err);
    const reason = if (recorded_message != null and err == error.InvalidPdfResource)
        try std.fmt.allocPrint(state.allocator, "{s}: {s}; {s}", .{ label, renderFailureDiagnosticMessage(&detail_buffer, err), detail })
    else
        try std.fmt.allocPrint(state.allocator, "{s}: {s}", .{ label, detail });
    const cause_code = font_diagnostic orelse if (core.catalog.renderError(err)) |render_error| render_error.code else null;
    try state.addRenderDiagnostic(.@"error", resolved_target.page_id, resolved_target.node_id, origin, .{
        .render_failed = .{
            .reason = reason,
            .cause_code = cause_code,
            .cause = if (cause_code == null) @errorName(err) else null,
        },
    });
}

pub fn addFontFaceSubstitutionWarning(
    state: *core.DocumentState,
    page_id: ?core.NodeId,
    node_id: ?core.NodeId,
    origin: ?core.SourceOrigin,
    failure: ?*const render_text.SyntheticFontFailure,
) !void {
    var message_buffer: [1024]u8 = undefined;
    const message = if (failure) |detail|
        render_text.formatSyntheticFontWarning(&message_buffer, detail)
    else
        render_text.genericSyntheticFontWarning();
    for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.phase != .render or diagnostic.severity != .warning) continue;
        const existing = switch (diagnostic.data) {
            .report => |report| if (report.code == .FontFaceSubstituted) report.message else continue,
            else => continue,
        };
        if (std.mem.eql(u8, existing, message)) return;
    }
    const owned_message = try state.allocator.dupe(u8, message);
    try state.addRenderDiagnostic(.warning, page_id, node_id, origin, .{
        .report = .{ .code = .FontFaceSubstituted, .message = owned_message },
    });
}

fn renderFailureDiagnosticMessage(buffer: []u8, err: anyerror) []const u8 {
    if (core.catalog.renderError(err)) |failure| return failure.message;
    return utils.err.formatErrorReason(buffer, err);
}

fn preloadTaskDiagnosticOrigin(target: RenderDiagnosticTarget) ?core.SourceOrigin {
    if (target.content_start) |start| {
        if (target.content_end) |end| {
            if (core.ContentProvenance.originForSpan(target.content_provenance, start, end)) |origin| return origin;
        }
    }
    return target.origin;
}

pub fn addObjectCommandDiagnostic(state: anytype, command: *const ObjectCommand, err: anyerror, failure: ?*const CommandFailure) !void {
    try addTargetedRenderDiagnostic(state, objectCommandDiagnosticTarget(command), objectCommandLabel(command), err, failure);
}

pub fn addObjectFontSubstitutionWarning(state: *core.DocumentState, command: *const ObjectCommand, failure: *const CommandFailure) !void {
    var target = objectCommandDiagnosticTarget(command);
    if (failure.content_start) |start| {
        if (failure.content_end) |end| target = targetWithContentSpan(target, start, end);
    }
    const origin = preloadTaskDiagnosticOrigin(target);
    const synthetic_font = if (failure.text_failure.synthetic_font) |*detail| detail else null;
    try addFontFaceSubstitutionWarning(state, target.page_id, target.node_id, origin, synthetic_font);
}

pub fn addMeasurementRenderDiagnostic(ctx: *DrawContext, state: anytype, command: *const ObjectCommand, err: anyerror, failure: ?*const CommandFailure) !void {
    var tasks = std.ArrayList(PreloadTask).empty;
    defer {
        freePreloadTasks(ctx.allocator, tasks.items);
        tasks.deinit(ctx.allocator);
    }
    var seen = std.StringHashMap(usize).init(ctx.allocator);
    defer {
        var key_it = seen.keyIterator();
        while (key_it.next()) |key| ctx.allocator.free(key.*);
        seen.deinit();
    }
    var page_deps = std.ArrayList(usize).empty;
    defer page_deps.deinit(ctx.allocator);

    collectObjectPreloads(ctx, command, &tasks, &seen, &page_deps) catch {
        try addObjectCommandDiagnostic(state, command, err, failure);
        return;
    };

    for (tasks.items) |task| {
        var target = CommandFailure{ .allocator = state.allocator };
        defer target.deinit();
        var diagnostic_ctx = ctx.*;
        diagnostic_ctx.command_failure = &target;
        preloadOne(&diagnostic_ctx, task) catch |task_err| {
            try addPreloadRenderDiagnostic(state, task, task_err, &target);
            return;
        };
    }

    try addObjectCommandDiagnostic(state, command, err, failure);
}

fn objectCommandDiagnosticTarget(command: *const ObjectCommand) RenderDiagnosticTarget {
    const target = objectDiagnosticTarget(command);
    return switch (command.render.kind()) {
        .latex, .vector_asset, .raster_asset => targetWithContentSpan(target, 0, command.content.len),
        else => target,
    };
}

fn objectCommandLabel(command: *const ObjectCommand) []const u8 {
    return switch (command.render.kind()) {
        .text => "text object",
        .code => "code block",
        .chrome_only => "object chrome",
        .vector_path => "vector path object",
        .latex => "LaTeX fragment",
        .vector_asset => "vector asset",
        .raster_asset => "raster asset",
    };
}
