const std = @import("std");
const core = @import("core");
const render = @import("render");
const pdf = @import("../render/pdf.zig");
const project = @import("project");
const utils = @import("utils");

const app_progress = @import("progress.zig");
const types = @import("types.zig");

const error_report = utils.err;
const diagnostic_report = @import("diagnostic").report;
const Progress = utils.progress.Progress;

pub const OutputKind = enum {
    dump_json,
    schedule_trace,
    layout_trace,
    layout_conflict_report,
    html,
    pdf,
    diagnostics_json,
    expanded_source,
};

pub const OutputTarget = struct {
    path: []const u8,
    kind: OutputKind,
    /// The option that named the path; messages name the kind when null.
    option: ?[]const u8 = null,

    fn label(self: OutputTarget) []const u8 {
        return self.option orelse outputKindLabel(self.kind);
    }
};

/// The files a command reads before analysis finds its source modules.
pub const OutputSources = struct {
    input_path: []const u8,
    project_file: ?[]const u8 = null,
};

/// Rejects outputs before a command reads its sources: an output whose
/// parent is missing or not a directory, an output that is a directory,
/// the input file, the project configuration, or another output. Source
/// modules found by analysis are checked by `validateOutputPathAgainstSources`.
/// Returns `error.InvalidOutputPath` for a rejected path.
pub fn validateOutputTargets(
    io: std.Io,
    allocator: std.mem.Allocator,
    sources: OutputSources,
    targets: []const OutputTarget,
) !void {
    for (targets) |target| try validateOutputLocation(io, target);
    for (targets) |target| {
        if (try project.pathsReferToSameFile(allocator, io, target.path, sources.input_path)) {
            const absolute = try project.absolutePath(allocator, target.path);
            defer allocator.free(absolute);
            diagnostic_report.printFileFormat(absolute, .OutputPathConflictsWithInput, .{ target.label(), absolute });
            return error.InvalidOutputPath;
        }
        const project_file = sources.project_file orelse continue;
        if (try project.pathsReferToSameFile(allocator, io, target.path, project_file)) {
            const absolute = try project.absolutePath(allocator, target.path);
            defer allocator.free(absolute);
            diagnostic_report.printFileFormat(absolute, .OutputPathConflictsWithProject, .{ target.label(), absolute });
            return error.InvalidOutputPath;
        }
    }
    for (targets, 0..) |left, left_index| {
        for (targets[left_index + 1 ..]) |right| {
            if (!try project.pathsReferToSameFile(allocator, io, left.path, right.path)) continue;
            const absolute = try project.absolutePath(allocator, left.path);
            defer allocator.free(absolute);
            diagnostic_report.printFileFormat(absolute, .OutputPathsConflict, .{ left.label(), right.label(), absolute });
            return error.InvalidOutputPath;
        }
    }
}

fn validateOutputLocation(io: std.Io, target: OutputTarget) !void {
    const parent = std.fs.path.dirname(target.path) orelse ".";
    utils.fs.validateOutputParent(io, target.path) catch |err| switch (err) {
        error.OutputParentNotFound => {
            diagnostic_report.printFileFormat(parent, .OutputParentNotFound, .{parent});
            return error.InvalidOutputPath;
        },
        error.OutputParentNotDirectory => {
            diagnostic_report.printFileFormat(parent, .OutputParentNotDirectory, .{parent});
            return error.InvalidOutputPath;
        },
        else => {
            if (!error_report.isFileSystemError(err)) return err;
            var reason_buf: [256]u8 = undefined;
            diagnostic_report.printFileFormat(parent, .OutputPathAccessFailed, .{ "inspect output parent", parent, error_report.formatErrorReason(&reason_buf, err) });
            return error.DiagnosticsFailed;
        },
    };
    const stat = utils.fs.statFile(io, target.path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            if (!error_report.isFileSystemError(err)) return err;
            var reason_buf: [256]u8 = undefined;
            diagnostic_report.printFileFormat(target.path, .OutputPathAccessFailed, .{ "inspect output path", target.path, error_report.formatErrorReason(&reason_buf, err) });
            return error.DiagnosticsFailed;
        },
    };
    if (stat.kind == .directory) {
        diagnostic_report.printFileFormat(target.path, .OutputPathIsDirectory, .{ target.label(), target.path });
        return error.InvalidOutputPath;
    }
}

pub fn acquireRenderCacheLeaseOrPrintDiagnostic(io: std.Io, cache_dir: []const u8) !utils.render_cache.Lease {
    return utils.render_cache.Lease.acquire(io, cache_dir) catch |err| {
        var reason_buf: [256]u8 = undefined;
        var message_buf: [8192]u8 = undefined;
        const message = std.fmt.bufPrint(
            &message_buf,
            "could not acquire a render cache lease for '{s}': {s}; remove a conflicting file or fix the cache permissions",
            .{ cache_dir, error_report.formatErrorReason(&reason_buf, err) },
        ) catch "could not acquire a render cache lease";
        diagnostic_report.printFile(cache_dir, .RenderCacheAccessFailed, message);
        return error.DiagnosticsFailed;
    };
}

pub fn writeFileOrPrintDiagnostic(
    io: std.Io,
    path: []const u8,
    data: []const u8,
    kind: OutputKind,
) !void {
    utils.fs.writeFile(io, path, data) catch |err| {
        printOutputWriteFailure(kind, path, err);
        return error.DiagnosticsFailed;
    };
}

pub fn validateOutputPathAgainstSources(
    io: std.Io,
    allocator: std.mem.Allocator,
    state: *const core.DocumentState,
    path: []const u8,
    kind: OutputKind,
) !void {
    for (state.modules.entries.items) |module| {
        if (module.path) |source_path| try validateSourceOutputPath(io, allocator, path, source_path, kind);
        for (module.syntax.source_files.items) |file| try validateSourceOutputPath(io, allocator, path, file.path, kind);
    }
}

fn validateSourceOutputPath(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source_path: []const u8, kind: OutputKind) !void {
    if (!try project.pathsReferToSameFile(allocator, io, path, source_path)) return;
    const absolute_output = try project.absolutePath(allocator, path);
    defer allocator.free(absolute_output);
    diagnostic_report.printFileFormat(absolute_output, .OutputPathConflictsWithSource, .{ outputKindLabel(kind), absolute_output, source_path });
    return error.InvalidOutputPath;
}

pub fn outputWriteFailed(kind: OutputKind, path: []const u8, err: anyerror) error{DiagnosticsFailed} {
    printOutputWriteFailure(kind, path, err);
    return error.DiagnosticsFailed;
}

pub fn htmlMaterializationFailed(path: []const u8, operation: []const u8, err: anyerror) error{DiagnosticsFailed} {
    var reason_buf: [256]u8 = undefined;
    diagnostic_report.printFileFormat(path, .HtmlMaterializationFailed, .{ operation, path, outputFailureReason(&reason_buf, err) });
    return error.DiagnosticsFailed;
}

pub fn layoutTraceMaterializationFailed(path: []const u8, operation: []const u8, err: anyerror) error{DiagnosticsFailed} {
    var reason_buf: [256]u8 = undefined;
    diagnostic_report.printFileFormat(path, .LayoutTraceGenerationFailed, .{ operation, path, outputFailureReason(&reason_buf, err) });
    return error.DiagnosticsFailed;
}

pub fn pruneRenderCacheOrPrintWarning(io: std.Io, allocator: std.mem.Allocator, cache_dir: []const u8, config: utils.render_cache.Config) void {
    utils.render_cache.pruneConfigured(io, allocator, cache_dir, config) catch |err| {
        var reason_buf: [256]u8 = undefined;
        diagnostic_report.printFileFormat(cache_dir, .RenderCachePruneFailed, .{ cache_dir, error_report.formatErrorReason(&reason_buf, err) });
    };
}

pub fn writePdfOrPrintDiagnostics(
    allocator: std.mem.Allocator,
    io: std.Io,
    state: *core.DocumentState,
    layouts: *const core.layout.Document,
    ir: *const render.Ir,
    output_path: []const u8,
    options: types.RenderOptions,
    cache_dir: []const u8,
    progress: *Progress,
    diagnostics_json_path: ?[]const u8,
) !void {
    var write_failure = pdf.WriteFailure{};
    defer write_failure.deinit(allocator);
    return pdf.writeValidated(allocator, io, ir, output_path, .{
        .jobs = options.jobs,
        .cache_dir = cache_dir,
        .failure = &write_failure,
    }, app_progress.pdfWrite(progress)) catch |err| {
        progress.abort();
        diagnostic_report.printDocumentStateDiagnostics(state.projectPath(), state.projectSource(), state);
        if (!diagnostic_report.hasDocumentStateErrors(state)) {
            if (write_failure.cause != null) {
                printPdfWriteFailure(&write_failure, output_path);
            } else {
                printUnclassifiedPdfFailure(output_path, err);
            }
        }
        writeDiagnosticsJsonIfRequested(io, allocator, state, layouts, diagnostics_json_path) catch {};
        return error.DiagnosticsFailed;
    };
}

pub fn writeDiagnosticsJsonIfRequested(
    io: std.Io,
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    layouts: *const core.layout.Document,
    diagnostics_json_path: ?[]const u8,
) !void {
    const path = diagnostics_json_path orelse return;
    try validateOutputPathAgainstSources(io, allocator, state, path, .diagnostics_json);
    const data = diagnostic_report.irDiagnosticsJson(allocator, state.projectPath(), state.projectSource(), state, layouts, .{}) catch |err| {
        printDiagnosticsSerializationFailure(path, err);
        return error.DiagnosticsFailed;
    };
    defer allocator.free(data);
    try writeFileOrPrintDiagnostic(io, path, data, .diagnostics_json);
}

fn printOutputWriteFailure(kind: OutputKind, path: []const u8, err: anyerror) void {
    var reason_buf: [256]u8 = undefined;
    switch (kind) {
        inline else => |value| diagnostic_report.printFileFormat(path, comptime outputFailureCode(value), .{ outputKindLabel(value), path, outputFailureReason(&reason_buf, err) }),
    }
}

fn printPdfWriteFailure(failure: *const pdf.WriteFailure, fallback_output_path: []const u8) void {
    const cause = failure.cause orelse return;
    const path = failure.pathOr(fallback_output_path);
    var reason_buf: [256]u8 = undefined;
    const detail = failure.detail orelse outputFailureReason(&reason_buf, cause);
    const arguments = .{ failure.operation, path, detail };
    switch (failure.kind) {
        .preparation => diagnostic_report.printFileFormat(path, .PdfPreparationFailed, arguments),
        .output => {
            // The publication steps name their own operation.
            var message_buf: [8192]u8 = undefined;
            diagnostic_report.printFile(path, .PdfOutputWriteFailed, std.fmt.bufPrint(&message_buf, "could not {s} '{s}': {s}", arguments) catch "the PDF output could not be written");
        },
        .cache => diagnostic_report.printFileFormat(path, .PdfCacheAccessFailed, arguments),
        .page_render => diagnostic_report.printFileFormat(path, .PdfPageRenderFailed, arguments),
        .assembly => diagnostic_report.printFileFormat(path, .PdfAssemblyFailed, arguments),
    }
}

fn printUnclassifiedPdfFailure(path: []const u8, err: anyerror) void {
    var reason_buf: [256]u8 = undefined;
    diagnostic_report.printFileFormat(path, .PdfPreparationFailed, .{ "generate the PDF", path, outputFailureReason(&reason_buf, err) });
}

fn printDiagnosticsSerializationFailure(path: []const u8, err: anyerror) void {
    var reason_buf: [256]u8 = undefined;
    diagnostic_report.printFileFormat(path, .DiagnosticsOutputFailed, .{ path, error_report.formatErrorReason(&reason_buf, err) });
}

fn outputFailureCode(kind: OutputKind) core.catalog.Code {
    return switch (kind) {
        .dump_json => .DumpOutputWriteFailed,
        .schedule_trace => .ScheduleTraceWriteFailed,
        .layout_trace => .LayoutTraceWriteFailed,
        .layout_conflict_report => .LayoutConflictReportWriteFailed,
        .html => .HtmlOutputWriteFailed,
        .pdf => .PdfOutputWriteFailed,
        .diagnostics_json => .DiagnosticsOutputWriteFailed,
        .expanded_source => .OutputWriteFailed,
    };
}

fn outputKindLabel(kind: OutputKind) []const u8 {
    return switch (kind) {
        .dump_json => "dump JSON",
        .schedule_trace => "schedule trace JSON",
        .layout_trace => "layout trace JSON",
        .layout_conflict_report => "layout conflict report",
        .html => "HTML output",
        .pdf => "PDF output",
        .diagnostics_json => "diagnostics JSON",
        .expanded_source => "expanded source",
    };
}

fn outputFailureReason(buf: []u8, err: anyerror) []const u8 {
    return switch (err) {
        error.OutputPathNotFile => "the destination cannot be replaced with a regular file",
        error.PdfPageRenderFailed => "one or more pages could not be rendered as PDF",
        error.PdfAssemblyFailed => "the rendered PDF pages could not be assembled into the destination file",
        error.CairoCreateFailed => "the native PDF backend could not create the destination file",
        error.CairoFailed => "the native PDF backend reported a drawing failure",
        error.ImageDecodeFailed => "an image could not be decoded while writing the output; verify that its contents match its file format",
        error.AssetConversionFailed => "an asset could not be converted while writing the output; verify the asset and required external tools",
        error.UnsupportedAssetType => "a placement refers to an unsupported asset type; use image! for images and pdf! for PDF files",
        error.InvalidFontCollection => "a font resource is not a valid OpenType font or collection",
        error.InvalidFontFaceIndex => "a font resource refers to a face index outside the font collection",
        error.FontTooLarge => "a font resource exceeds the HTML embedding size limit",
        error.FontEmbeddingRestricted => "a font license forbids embedding this font in HTML output",
        error.MissingRenderFont => "the compiled document refers to a font that is unavailable during output",
        error.MissingRenderResource => "the compiled document refers to an asset that is unavailable during output",
        error.InvalidTextLayout => "the compiled document contains an invalid text layout",
        else => error_report.formatErrorReason(buf, err),
    };
}
