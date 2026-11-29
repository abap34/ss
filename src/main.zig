const std = @import("std");
const app = @import("app.zig");
const build_options = @import("build_options");
const utils = @import("utils");
const watcher = @import("watch.zig");
const project = @import("project");
const lsp = @import("lsp.zig");
const pdf = @import("render/pdf.zig");
const render_compiler = @import("render/compile.zig");
const cli_arguments = @import("cli/arguments.zig");
const cli_init = @import("cli/init.zig");
const cli_help = @import("cli/help.zig");
const cli_packages = @import("cli/packages.zig");
const cli_present = @import("cli/present.zig");
const cli_completion = @import("cli/completion.zig");
const cli_expand = @import("cli/expand.zig");
const error_report = utils.err;

fn failUsage(comptime fmt: []const u8, args: anytype) error{CliUsage} {
    std.debug.print(fmt ++ "\n", args);
    return error.CliUsage;
}

fn failCli(comptime fmt: []const u8, args: anytype) error{InvalidUsage} {
    std.debug.print(fmt ++ "\n", args);
    return error.InvalidUsage;
}

fn version(io: std.Io) !void {
    try utils.io.print(io, .stdout, "ss {s}\n", .{build_options.version});
}

fn printBuildDetails(io: std.Io) !void {
    const native = render_compiler.nativeRuntimeVersions();
    var buffer: [2048]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer,
        \\ss {s}
        \\commit: {s}
        \\uncommitted changes: {s}
        \\tree-sitter manifest: {s}
        \\tree-sitter ABI: {d}..{d}
        \\native PDF:
        \\  Cairo: {s}
        \\  Pango: {s}
        \\  librsvg: {s}
        \\  GdkPixbuf: {s}
        \\  Fontconfig: {d}
        \\  HarfBuzz: {s}
        \\  qpdf: {s}
        \\render cache schema:
        \\  PDF: {s}
        \\  Native artifacts: {s}
        \\
    , .{
        build_options.version,
        build_options.commit,
        build_options.uncommitted_changes,
        build_options.tree_sitter_manifest_hash,
        render_compiler.tree_sitter_min_compatible_language_version,
        render_compiler.tree_sitter_language_version,
        native.cairo,
        native.pango,
        native.librsvg,
        native.gdk_pixbuf,
        native.fontconfig,
        native.harfbuzz,
        native.qpdf,
        pdf.cache_version,
        render_compiler.native_artifact_cache_version,
    });
    try utils.io.writeStdoutAll(io, text);
    try utils.io.writeStdoutAll(io, if (utils.profile.available) "profiling: Perfetto\n" else "profiling: disabled\n");
}

fn printCacheStats(io: std.Io, stats: utils.render_cache.Stats) !void {
    try utils.io.print(io, .stdout, "render cache: {s}\n", .{utils.render_cache.path});
    try printCacheTotals(io, stats.files, stats.directories, stats.bytes);
}

fn printCacheTotals(io: std.Io, files: usize, directories: usize, bytes: u64) !void {
    try utils.io.print(io, .stdout, "files: {d}\n", .{files});
    try utils.io.print(io, .stdout, "directories: {d}\n", .{directories});
    try utils.io.print(io, .stdout, "size: ", .{});
    try printByteSize(io, bytes);
    try utils.io.print(io, .stdout, "\n", .{});
}

fn printByteSize(io: std.Io, bytes: u64) !void {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var unit_index: usize = 0;
    var divisor: u64 = 1;
    while (unit_index + 1 < units.len and bytes >= divisor * 1024) {
        unit_index += 1;
        divisor *= 1024;
    }

    if (unit_index == 0) {
        try utils.io.print(io, .stdout, "{d} {s}", .{ bytes, units[unit_index] });
        return;
    }

    const scaled_tenths = (bytes / divisor) * 10 + ((bytes % divisor) * 10 + divisor / 2) / divisor;
    try utils.io.print(io, .stdout, "{d}.{d} {s}", .{
        scaled_tenths / 10,
        scaled_tenths % 10,
        units[unit_index],
    });
}

const SourceOptions = struct {
    input_path: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    asset_base_dir: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    jobs: ?usize = null,
    diagnostic_level: ?error_report.DiagnosticLevel = null,
    quiet: bool = false,
};

const RenderOptions = struct {
    source: SourceOptions,
    format: app.RenderFormat,
    diagnostics_json_path: ?[]const u8,
    no_open: bool,
};

const WatchOptions = struct {
    source: SourceOptions,
    format: app.RenderFormat,
    interval_ms: u64,
    diagnostics_json_path: ?[]const u8,
};

const DoctorOptions = struct {
    input_path: ?[]const u8 = null,
    asset_base_dir: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    strict: bool = false,
};

fn sourceOptions(parsed: cli_arguments.Parsed) SourceOptions {
    return .{
        .input_path = parsed.operands[0],
        .output_path = parsed.value(.output),
        .project_path = parsed.value(.project),
        .asset_base_dir = parsed.value(.asset_base_dir),
        .jobs = if (parsed.flag(.jobs)) @intCast(parsed.number(.jobs, 0)) else null,
        .diagnostic_level = if (parsed.value(.diagnostic_level)) |level| error_report.parseDiagnosticLevel(level).? else null,
        .quiet = parsed.flag(.quiet),
    };
}

fn renderFormat(parsed: cli_arguments.Parsed) app.RenderFormat {
    return if (parsed.value(.format)) |format| std.meta.stringToEnum(app.RenderFormat, format).? else if (parsed.command == .present) .html else .pdf;
}

fn applyDiagnosticOptions(options: SourceOptions, resolved: ?*const project.Resolved) void {
    error_report.setDiagnosticLevel(effectiveDiagnosticLevel(options, resolved));
}

fn effectiveDiagnosticLevel(options: SourceOptions, resolved: ?*const project.Resolved) error_report.DiagnosticLevel {
    if (options.quiet) return .@"error";
    if (options.diagnostic_level) |level| return level;
    if (resolved) |project_resolved| {
        if (project_resolved.cli.diagnostic_level) |level| return level;
    }
    return .warning;
}

fn effectiveJobs(options: SourceOptions, resolved: *const project.Resolved) ?usize {
    return options.jobs orelse resolved.cli.jobs;
}

fn commandProgress(total: usize, options: SourceOptions) utils.progress.Progress {
    return if (options.quiet)
        utils.progress.Progress.disabled(total)
    else
        utils.progress.Progress.init(total);
}

const DoctorTool = struct {
    name: []const u8,
    purpose: []const u8,
};

const doctor_tools = [_]DoctorTool{
    .{ .name = "pdflatex", .purpose = "LaTeX math rendering" },
    .{ .name = "lualatex", .purpose = "LuaLaTeX math rendering" },
};

fn runDoctor(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    options: DoctorOptions,
) !void {
    try utils.io.print(io, .stdout, "ss doctor\n", .{});
    try printBuildDetails(io);
    try utils.io.writeStdoutAll(io, "\n");

    var highlight_config: ?utils.highlight.Config = null;
    defer if (highlight_config) |*cfg| cfg.deinit(allocator);

    var issues: usize = 0;
    issues += try doctorProject(io, allocator, options, &highlight_config);
    issues += try doctorTools(io, allocator, environ);
    issues += try doctorTreeSitter(io, allocator, if (highlight_config) |*cfg| cfg.languages else null);

    if (issues == 0) {
        try utils.io.print(io, .stdout, "\ndoctor: ok\n", .{});
        return;
    }

    try utils.io.print(io, .stdout, "\ndoctor: {d} issue(s) found", .{issues});
    if (!options.strict) try utils.io.print(io, .stdout, " (use --strict to fail on issues)", .{});
    try utils.io.print(io, .stdout, "\n", .{});
    if (options.strict) return error.DoctorIssues;
}

fn doctorProject(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: DoctorOptions,
    highlight_config: *?utils.highlight.Config,
) !usize {
    try utils.io.print(io, .stdout, "project:\n", .{});
    if (options.input_path == null and options.project_path == null and options.asset_base_dir == null) {
        const discovered_path = try project.discoverPath(allocator, ".");
        if (discovered_path == null) {
            try utils.io.print(io, .stdout, "  warn project configuration: not found from current directory\n", .{});
            return 1;
        }
        defer allocator.free(discovered_path.?);
        var config = project.loadFile(allocator, io, discovered_path.?) catch |err| {
            var reason_buf: [256]u8 = undefined;
            try utils.io.print(io, .stdout, "  fail project configuration {s}: {s}\n", .{
                discovered_path.?,
                project.configErrorMessage(err) orelse error_report.formatErrorReason(&reason_buf, err),
            });
            return 1;
        };
        defer config.deinit(allocator);
        highlight_config.* = try config.highlight.clone(allocator);
        return doctorResolvedProject(io, config.path, config.entry, config.asset_base_dir);
    }

    const project_config_path = try projectConfigPathForOptions(allocator, .{
        .input_path = options.input_path,
        .project_path = options.project_path,
    });
    defer if (project_config_path) |path| allocator.free(path);
    var resolved = project.resolve(allocator, io, options.input_path, options.project_path, options.asset_base_dir) catch |err| {
        var reason_buf: [256]u8 = undefined;
        const reason = project.configErrorMessage(err) orelse error_report.formatErrorReason(&reason_buf, err);
        if (project_config_path) |path| {
            try utils.io.print(io, .stdout, "  fail resolve {s}: {s}\n", .{ path, reason });
        } else {
            try utils.io.print(io, .stdout, "  fail resolve: {s}\n", .{reason});
        }
        return 1;
    };
    defer resolved.deinit(allocator);
    highlight_config.* = try resolved.highlight.clone(allocator);
    return doctorResolvedProject(
        io,
        resolved.project_file orelse "(explicit input)",
        resolved.entry_path,
        resolved.asset_base_dir,
    );
}

fn doctorResolvedProject(
    io: std.Io,
    project_file: []const u8,
    entry_path: []const u8,
    asset_base_dir: []const u8,
) !usize {
    var issues: usize = 0;
    if (std.mem.eql(u8, project_file, "(explicit input)")) {
        try utils.io.print(io, .stdout, "  ok project: explicit input\n", .{});
    } else {
        try utils.io.print(io, .stdout, "  ok ss.toml: {s}\n", .{project_file});
    }
    const entry_stat = utils.fs.statFile(io, entry_path) catch |err| blk: {
        var reason_buf: [256]u8 = undefined;
        try utils.io.print(io, .stdout, "  fail entry: {s}: {s}\n", .{ entry_path, error_report.formatErrorReason(&reason_buf, err) });
        issues += 1;
        break :blk null;
    };
    if (entry_stat) |stat| {
        if (stat.kind == .directory) {
            try utils.io.print(io, .stdout, "  fail entry: {s}: expected a file, but found a directory\n", .{entry_path});
            issues += 1;
        } else {
            try utils.io.print(io, .stdout, "  ok entry: {s}\n", .{entry_path});
        }
    }
    const asset_base_stat = utils.fs.statFile(io, asset_base_dir) catch |err| blk: {
        var reason_buf: [256]u8 = undefined;
        try utils.io.print(io, .stdout, "  fail asset base: {s}: {s}\n", .{ asset_base_dir, error_report.formatErrorReason(&reason_buf, err) });
        issues += 1;
        break :blk null;
    };
    if (asset_base_stat) |stat| {
        if (stat.kind != .directory) {
            try utils.io.print(io, .stdout, "  fail asset base: {s}: expected a directory\n", .{asset_base_dir});
            issues += 1;
        } else {
            try utils.io.print(io, .stdout, "  ok asset base: {s}\n", .{asset_base_dir});
        }
    }
    return issues;
}

fn doctorTools(io: std.Io, allocator: std.mem.Allocator, environ: std.process.Environ) !usize {
    try utils.io.print(io, .stdout, "\nrender tools:\n", .{});
    var available: usize = 0;
    for (doctor_tools) |tool| {
        const found = try findOnPath(allocator, environ, tool.name);
        if (found) |path| {
            defer allocator.free(path);
            try utils.io.print(io, .stdout, "  ok {s}: {s}\n", .{ tool.name, path });
            available += 1;
        } else {
            try utils.io.print(io, .stdout, "  info {s}: not found ({s})\n", .{ tool.name, tool.purpose });
        }
    }
    if (available != 0) return 0;
    try utils.io.print(io, .stdout, "  warn LaTeX engine: neither pdflatex nor lualatex was found\n", .{});
    return 1;
}

fn doctorTreeSitter(
    io: std.Io,
    allocator: std.mem.Allocator,
    configured_languages: ?[]const utils.highlight.Language,
) !usize {
    try utils.io.print(io, .stdout, "\ntree-sitter:\n", .{});
    if (utils.tree_sitter_cache.defaultRoot(allocator, build_options.tree_sitter_cache_subdir)) |cache_root| {
        defer allocator.free(cache_root);
        if (utils.tree_sitter_cache.pathExists(allocator, cache_root)) {
            try utils.io.print(io, .stdout, "  ok cache: {s}\n", .{cache_root});
        } else {
            try utils.io.print(io, .stdout, "  info cache: {s} not found\n", .{cache_root});
        }
        const bundle_root = try utils.tree_sitter_cache.bundlePath(
            allocator,
            cache_root,
            build_options.tree_sitter_manifest_hash,
        );
        defer allocator.free(bundle_root);
        if (utils.tree_sitter_cache.pathExists(allocator, bundle_root)) {
            try utils.io.print(io, .stdout, "  ok bundle: {s}\n", .{bundle_root});
        } else {
            try utils.io.print(io, .stdout, "  info bundle: {s} not found\n", .{bundle_root});
        }
    } else |err| switch (err) {
        error.HomeNotFound => try utils.io.print(io, .stdout, "  info cache: HOME is not set\n", .{}),
        else => |other| return other,
    }
    try utils.io.print(io, .stdout, "  ok manifest hash: {s}\n", .{build_options.tree_sitter_manifest_hash});
    try utils.io.print(io, .stdout, "  ok runtime ABI range: {d}..{d}\n", .{
        render_compiler.tree_sitter_min_compatible_language_version,
        render_compiler.tree_sitter_language_version,
    });

    var default_config: ?utils.highlight.Config = null;
    defer if (default_config) |*cfg| cfg.deinit(allocator);
    const languages = configured_languages orelse blk: {
        default_config = try utils.highlight.defaultConfig(allocator);
        break :blk default_config.?.languages;
    };

    var report = try render_compiler.treeSitterHealthReport(allocator, io, languages);
    defer report.deinit(allocator);

    if (report.items.len == 0) {
        try utils.io.print(io, .stdout, "  fail languages: no configured highlight languages\n", .{});
        return 1;
    }

    try utils.io.print(io, .stdout, "  ok configured names: {d}\n", .{report.configured_languages});
    for (report.items) |item| {
        switch (item.status) {
            .ok => try utils.io.print(
                io,
                .stdout,
                "  ok {s}: parser={s}, query={s}, captures={d}, mapped={d}\n",
                .{ item.name, item.parser, item.query, item.capture_count, item.mapped_capture_count },
            ),
            .warning => try utils.io.print(
                io,
                .stdout,
                "  warn {s}: parser={s}, query={s}: {s}\n",
                .{ item.name, item.parser, item.query, item.detail },
            ),
            .fail => try utils.io.print(
                io,
                .stdout,
                "  fail {s}: parser={s}, query={s}: {s}\n",
                .{ item.name, item.parser, item.query, item.detail },
            ),
        }
    }
    return report.failures + report.warnings;
}

fn findOnPath(allocator: std.mem.Allocator, environ: std.process.Environ, name: []const u8) !?[]u8 {
    if (std.mem.indexOfAny(u8, name, "/\\")) |_| {
        return if (isExecutable(allocator, name)) try allocator.dupe(u8, name) else null;
    }

    const path_env = std.process.Environ.getAlloc(environ, allocator, "PATH") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => |e| return e,
    };
    defer allocator.free(path_env);

    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
        if (isExecutable(allocator, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn isExecutable(allocator: std.mem.Allocator, path: []const u8) bool {
    const zpath = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(zpath);
    return std.c.access(zpath.ptr, std.c.X_OK) == 0;
}

fn resolveProjectOrUsage(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: SourceOptions,
) !project.Resolved {
    var resolved = project.resolve(allocator, io, options.input_path, options.project_path, options.asset_base_dir) catch |err| {
        if (err == error.MissingInputPath) {
            return failUsage("missing input path or --project", .{});
        }
        if (project.isConfigError(err)) {
            if (try printProjectConfigErrorForOptions(allocator, io, options, err)) {
                return error.DiagnosticsFailed;
            }
        }
        if (error_report.isFileSystemError(err)) {
            if (try printProjectConfigAccessErrorForOptions(allocator, options, err)) {
                return error.DiagnosticsFailed;
            }
        }
        return err;
    };
    errdefer resolved.deinit(allocator);
    try validateResolvedEntryPath(allocator, io, options, &resolved);
    utils.profile.identifyInput(io, allocator, resolved.entry_path);
    return resolved;
}

fn printProjectConfigAccessErrorForOptions(
    allocator: std.mem.Allocator,
    options: SourceOptions,
    err: anyerror,
) !bool {
    const maybe_config_path = try projectConfigPathForOptions(allocator, options);
    const config_path = maybe_config_path orelse return false;
    defer allocator.free(config_path);
    const message = switch (err) {
        error.IsDir => try std.fmt.allocPrint(
            allocator,
            "ProjectConfigIsDirectory: expected an ss.toml file, but found a directory: {s}",
            .{config_path},
        ),
        error.FileNotFound => try std.fmt.allocPrint(
            allocator,
            "ProjectConfigNotFound: project configuration file was not found: {s}",
            .{config_path},
        ),
        else => blk: {
            if (!error_report.isFileSystemError(err)) return false;
            var reason_buf: [256]u8 = undefined;
            break :blk try std.fmt.allocPrint(
                allocator,
                "ProjectConfigReadFailed: could not read project configuration '{s}': {s}",
                .{ config_path, error_report.formatErrorReason(&reason_buf, err) },
            );
        },
    };
    defer allocator.free(message);
    error_report.print(.{
        .path = config_path,
        .source = "",
        .severity = .@"error",
        .message = message,
        .span = null,
    });
    return true;
}

const EntryPathProblem = enum {
    not_found,
    is_directory,
};

fn validateResolvedEntryPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: SourceOptions,
    resolved: *const project.Resolved,
) !void {
    const stat = utils.fs.statFile(io, resolved.entry_path) catch |err| switch (err) {
        error.FileNotFound => {
            try printEntryPathDiagnostic(allocator, io, options, resolved, .not_found);
            return error.DiagnosticsFailed;
        },
        else => {
            if (!error_report.isFileSystemError(err)) return err;
            var message_buf: [8192]u8 = undefined;
            const code = if (options.input_path != null) "InputAccessFailed" else "ProjectEntryAccessFailed";
            const operation = if (options.input_path != null) "inspect input file" else "inspect project entry file";
            error_report.print(.{
                .path = resolved.entry_path,
                .source = "",
                .severity = .@"error",
                .message = error_report.formatPathFailure(&message_buf, code, operation, resolved.entry_path, err),
                .span = null,
            });
            return error.DiagnosticsFailed;
        },
    };
    if (stat.kind != .directory) return;
    try printEntryPathDiagnostic(allocator, io, options, resolved, .is_directory);
    return error.DiagnosticsFailed;
}

fn printEntryPathDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: SourceOptions,
    resolved: *const project.Resolved,
    problem: EntryPathProblem,
) !void {
    const explicit_input = options.input_path != null;
    const message = if (explicit_input)
        switch (problem) {
            .not_found => try std.fmt.allocPrint(
                allocator,
                "InputNotFound: input file was not found: {s}",
                .{resolved.entry_path},
            ),
            .is_directory => try std.fmt.allocPrint(
                allocator,
                "InputIsDirectory: input path is a directory: {s}; use `--project {s}` to load its ss.toml",
                .{ resolved.entry_path, resolved.entry_path },
            ),
        }
    else switch (problem) {
        .not_found => try std.fmt.allocPrint(
            allocator,
            "ProjectEntryNotFound: project entry file was not found: {s}",
            .{resolved.entry_path},
        ),
        .is_directory => try std.fmt.allocPrint(
            allocator,
            "ProjectEntryIsDirectory: project entry must be a file, but found a directory: {s}",
            .{resolved.entry_path},
        ),
    };
    defer allocator.free(message);

    if (!explicit_input) {
        if (resolved.project_file) |config_path| {
            const config_source = utils.fs.readFileAlloc(io, allocator, config_path) catch null;
            if (config_source) |source_text| {
                defer allocator.free(source_text);
                error_report.print(.{
                    .path = config_path,
                    .source = source_text,
                    .severity = .@"error",
                    .message = message,
                    .span = project.tomlKeySpan(source_text, "project", "entry"),
                });
                return;
            }
        }
    }

    error_report.print(.{
        .path = resolved.entry_path,
        .source = "",
        .severity = .@"error",
        .message = message,
        .span = null,
    });
}

fn printProjectConfigErrorForOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: SourceOptions,
    err: anyerror,
) !bool {
    const maybe_config_path = try projectConfigPathForOptions(allocator, options);
    const config_path = maybe_config_path orelse return false;
    defer allocator.free(config_path);
    const source = utils.fs.readFileAlloc(io, allocator, config_path) catch return false;
    defer allocator.free(source);
    const explanation = project.configErrorMessage(err) orelse return false;
    const diagnostic = project.configErrorDiagnostic(source, err);
    var message_buffer: [512]u8 = undefined;
    const message = if (diagnostic.message().len == 0) explanation else try std.fmt.bufPrint(&message_buffer, "{s}: {s}", .{ explanation, diagnostic.message() });
    error_report.print(.{
        .path = config_path,
        .source = source,
        .severity = .@"error",
        .message = message,
        .span = diagnostic.span,
    });
    return true;
}

fn projectConfigPathForOptions(allocator: std.mem.Allocator, options: SourceOptions) !?[]u8 {
    if (options.project_path) |arg| {
        return try project.projectArgumentPath(allocator, arg);
    }
    if (options.input_path) |input| {
        const absolute = try project.absolutePath(allocator, input);
        defer allocator.free(absolute);
        const dir = std.fs.path.dirname(absolute) orelse ".";
        return try project.discoverPath(allocator, dir);
    }
    return try project.discoverPath(allocator, ".");
}

fn runWatchCommand(
    io: std.Io,
    allocator: std.mem.Allocator,
    watch_options: WatchOptions,
) !void {
    const options = watch_options.source;
    const configuration_paths = try project.configurationPaths(allocator, options.input_path, options.project_path);
    defer {
        for (configuration_paths) |path| allocator.free(path);
        allocator.free(configuration_paths);
    }
    var last_error: ?anyerror = null;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const generation_allocator = arena.allocator();
        const configuration = watcher.Configuration.init(io, configuration_paths);
        var resolved = project.resolve(generation_allocator, io, options.input_path, options.project_path, options.asset_base_dir) catch |err| {
            if (watchRecoverableProjectError(options, err)) {
                if (last_error == null or last_error.? != err) {
                    try printWatchProjectError(io, generation_allocator, options, err);
                    std.debug.print("watch: project configuration is unavailable: {s}; waiting every {d}ms\n", .{
                        project.configErrorMessage(err) orelse "project configuration could not be loaded",
                        @max(watch_options.interval_ms, 50),
                    });
                }
                last_error = err;
                try configuration.waitForChange(io, watch_options.interval_ms);
                continue;
            }
            if (err == error.MissingInputPath) return failUsage("missing input path or --project", .{});
            if (error_report.isFileSystemError(err)) {
                try printWatchProjectError(io, generation_allocator, options, err);
                return error.DiagnosticsFailed;
            }
            return err;
        };
        defer resolved.deinit(generation_allocator);
        if (last_error != null) std.debug.print("watch: project configuration is valid\n", .{});
        last_error = null;
        applyDiagnosticOptions(options, &resolved);
        try runResolvedWatch(io, generation_allocator, watch_options, &resolved, configuration);
    }
}

fn printWatchProjectError(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: SourceOptions,
    err: anyerror,
) !void {
    if (project.isConfigError(err)) {
        if (try printProjectConfigErrorForOptions(allocator, io, options, err)) return;
        const maybe_config_path = try projectConfigPathForOptions(allocator, options);
        if (maybe_config_path) |config_path| {
            defer allocator.free(config_path);
            error_report.print(.{
                .path = config_path,
                .source = "",
                .severity = .@"error",
                .message = project.configErrorMessage(err) orelse "ProjectConfigInvalid: ss.toml is invalid; fix the reported configuration and save the file to resume watching",
                .span = null,
            });
        }
        return;
    }
    if (error_report.isFileSystemError(err)) {
        if (try printProjectConfigAccessErrorForOptions(allocator, options, err)) return;
    }
    if (err == error.MissingInputPath) {
        const current_dir = try project.absolutePath(allocator, ".");
        defer allocator.free(current_dir);
        const expected_config = try std.fs.path.join(allocator, &.{ current_dir, "ss.toml" });
        defer allocator.free(expected_config);
        error_report.print(.{
            .path = expected_config,
            .source = "",
            .severity = .@"error",
            .message = "WatchInputUnavailable: no input file was given and no ss.toml was found; pass an input file or --project, or create ss.toml to resume watching",
            .span = null,
        });
    }
}

fn watchRecoverableProjectError(options: SourceOptions, err: anyerror) bool {
    return project.isConfigError(err) or
        (options.input_path == null and err == error.MissingInputPath) or
        error_report.isFileSystemError(err);
}

fn runResolvedWatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    watch_options: WatchOptions,
    resolved: *const project.Resolved,
    configuration: watcher.Configuration,
) !void {
    const options = watch_options.source;
    const output_path = options.output_path orelse try utils.fs.siblingPathWithExtension(
        allocator,
        resolved.entry_path,
        if (watch_options.format == .pdf) "pdf" else "html",
    );
    try validateOutputParentOrCliError(io, output_path);
    if (watch_options.diagnostics_json_path) |path| try validateOutputParentOrCliError(io, path);
    const output_targets = [_]OutputTarget{
        .{ .path = output_path, .option = "--output" },
        .{ .path = watch_options.diagnostics_json_path orelse output_path, .option = "--diagnostics-json" },
    };
    const output_target_count: usize = if (watch_options.diagnostics_json_path == null) 1 else 2;
    try validateOutputPathConflicts(io, allocator, resolved, output_targets[0..output_target_count]);
    try watcher.run(io, std.heap.smp_allocator, .{
        .input_path = resolved.entry_path,
        .output_path = output_path,
        .asset_base_dir = resolved.asset_base_dir,
        .project_file = resolved.project_file,
        .highlight_languages = resolved.highlight.languages,
        .format = watch_options.format,
        .jobs = effectiveJobs(options, resolved),
        .cache = resolved.cache,
        .interval_ms = watch_options.interval_ms,
        .quiet = options.quiet,
        .diagnostics_json_path = watch_options.diagnostics_json_path,
        .configuration = configuration,
    });
}

fn runDebugCommand(io: std.Io, allocator: std.mem.Allocator, command: cli_arguments.Command, options: SourceOptions) !void {
    applyDiagnosticOptions(options, null);
    const output_path = options.output_path.?;
    try validateOutputParentOrCliError(io, output_path);
    var resolved = try resolveProjectOrUsage(allocator, io, options);
    defer resolved.deinit(allocator);
    applyDiagnosticOptions(options, &resolved);
    try validateOutputPathConflicts(io, allocator, &resolved, &.{.{ .path = output_path, .option = "--output" }});
    const request = app.SourceRequest{
        .input_path = resolved.entry_path,
        .asset_base_dir = resolved.asset_base_dir,
        .project_file = resolved.project_file,
        .layout_jobs = effectiveJobs(options, &resolved),
    };
    switch (command) {
        .debug_schedule => {
            var progress = commandProgress(5, options);
            try app.writeScheduleTraceJson(io, allocator, request, output_path, &progress);
        },
        .debug_layout_trace => {
            var progress = commandProgress(6, options);
            try app.writeLayoutTraceJson(io, allocator, request, output_path, &progress);
        },
        .debug_layout_conflicts => {
            var progress = commandProgress(8, options);
            try app.writeLayoutConflictReportFile(io, allocator, request, output_path, &progress);
        },
        else => unreachable,
    }
}

fn validateOutputParentOrCliError(io: std.Io, output_path: []const u8) !void {
    utils.fs.validateOutputParent(io, output_path) catch |err| switch (err) {
        error.OutputParentNotFound => {
            const parent = std.fs.path.dirname(output_path) orelse ".";
            return failCli("output parent directory does not exist: {s}", .{parent});
        },
        error.OutputParentNotDirectory => {
            const parent = std.fs.path.dirname(output_path) orelse ".";
            return failCli("output parent path is not a directory: {s}", .{parent});
        },
        else => {
            if (!error_report.isFileSystemError(err)) return err;
            var message_buf: [8192]u8 = undefined;
            const parent = std.fs.path.dirname(output_path) orelse ".";
            return failCli("{s}", .{error_report.formatPathFailure(&message_buf, "OutputPathAccessFailed", "inspect output parent", parent, err)});
        },
    };
    const output_stat = utils.fs.statFile(io, output_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            if (!error_report.isFileSystemError(err)) return err;
            var message_buf: [8192]u8 = undefined;
            return failCli("{s}", .{error_report.formatPathFailure(&message_buf, "OutputPathAccessFailed", "inspect output path", output_path, err)});
        },
    };
    if (output_stat.kind == .directory) {
        return failCli("output path is a directory: {s}", .{output_path});
    }
}

const OutputTarget = struct {
    path: []const u8,
    option: []const u8,
};

fn validateOutputPathConflicts(
    io: std.Io,
    allocator: std.mem.Allocator,
    resolved: *const project.Resolved,
    outputs: []const OutputTarget,
) !void {
    for (outputs) |output| {
        if (try project.pathsReferToSameFile(allocator, io, output.path, resolved.entry_path)) {
            const absolute = try project.absolutePath(allocator, output.path);
            defer allocator.free(absolute);
            return failCli(
                "OutputPathConflictsWithInput: {s} resolves to the input file '{s}'; choose a different output path",
                .{ output.option, absolute },
            );
        }
        if (resolved.project_file) |project_file| {
            if (try project.pathsReferToSameFile(allocator, io, output.path, project_file)) {
                const absolute = try project.absolutePath(allocator, output.path);
                defer allocator.free(absolute);
                return failCli(
                    "OutputPathConflictsWithProject: {s} resolves to project configuration '{s}'; choose a different output path",
                    .{ output.option, absolute },
                );
            }
        }
    }

    for (outputs, 0..) |left, left_index| {
        for (outputs[left_index + 1 ..]) |right| {
            if (!try project.pathsReferToSameFile(allocator, io, left.path, right.path)) continue;
            const absolute = try project.absolutePath(allocator, left.path);
            defer allocator.free(absolute);
            return failCli(
                "OutputPathsConflict: {s} and {s} resolve to the same file '{s}'; choose different output paths",
                .{ left.option, right.option, absolute },
            );
        }
    }
}

fn runCacheCommand(io: std.Io, allocator: std.mem.Allocator, parsed: cli_arguments.Parsed) !void {
    if (std.mem.eql(u8, parsed.value(.scope) orelse "project", "project")) {
        switch (parsed.command) {
            .cache_stats => try printCacheStats(io, try utils.render_cache.stats(io, allocator)),
            .cache_clear => {
                utils.render_cache.clear(io, allocator, .{ .force = parsed.flag(.force) }) catch |err| switch (err) {
                    error.ActiveRenderCacheLease => return failCli("project render cache is currently in use", .{}),
                    else => return err,
                };
                try utils.io.print(io, .stdout, "cleared project render cache: {s}\n", .{utils.render_cache.path});
            },
            .cache_prune => {
                var config = utils.render_cache.Config{};
                if (try project.discoverPath(allocator, ".")) |config_path| {
                    defer allocator.free(config_path);
                    var loaded = project.loadFile(allocator, io, config_path) catch |err| {
                        if (project.configErrorMessage(err)) |message| return failCli("{s}: {s}", .{ config_path, message });
                        return err;
                    };
                    defer loaded.deinit(allocator);
                    config = loaded.cache;
                }
                const before = try utils.render_cache.stats(io, allocator);
                utils.render_cache.pruneNow(io, allocator, config) catch |err| switch (err) {
                    error.ActiveRenderCacheLease => return failCli("project render cache is currently in use", .{}),
                    else => return err,
                };
                const after = try utils.render_cache.stats(io, allocator);
                try utils.io.print(io, .stdout, "pruned project render cache: {s}\nfreed: ", .{utils.render_cache.path});
                try printByteSize(io, before.bytes -| after.bytes);
                try utils.io.writeStdoutAll(io, "\n");
            },
            else => unreachable,
        }
        return;
    }
    const cache_root = try treeSitterCacheRoot(allocator);
    defer allocator.free(cache_root);
    if (parsed.command == .cache_stats) return printTreeSitterCacheStats(io, allocator, cache_root);
    const before = try utils.tree_sitter_cache.stats(io, allocator, cache_root);
    if (parsed.command == .cache_clear) {
        try utils.tree_sitter_cache.clear(io, allocator, cache_root);
        try utils.io.print(io, .stdout, "cleared global cache: {s}\nremoved: ", .{cache_root});
        try printByteSize(io, before.bytes);
    } else {
        std.debug.assert(parsed.command == .cache_prune);
        const result = try utils.tree_sitter_cache.prune(io, allocator, cache_root, build_options.tree_sitter_manifest_hash);
        const after = try utils.tree_sitter_cache.stats(io, allocator, cache_root);
        try utils.io.print(io, .stdout, "pruned global cache: {s}\nremoved bundles: {d}\nremoved build dirs: {d}\nremoved source dirs: {d}\nfreed: ", .{ cache_root, result.removed_bundles, result.removed_build_dirs, result.removed_source_dirs });
        try printByteSize(io, before.bytes -| after.bytes);
    }
    try utils.io.writeStdoutAll(io, "\n");
}

fn treeSitterCacheRoot(allocator: std.mem.Allocator) ![]u8 {
    return utils.tree_sitter_cache.defaultRoot(allocator, build_options.tree_sitter_cache_subdir) catch |err| switch (err) {
        error.HomeNotFound => return failCli("HOME is required to locate the tree-sitter cache", .{}),
        else => |other| return other,
    };
}

fn printTreeSitterCacheStats(io: std.Io, allocator: std.mem.Allocator, cache_root: []const u8) !void {
    const bundle_root = try utils.tree_sitter_cache.bundlePath(
        allocator,
        cache_root,
        build_options.tree_sitter_manifest_hash,
    );
    defer allocator.free(bundle_root);
    const total = try utils.tree_sitter_cache.stats(io, allocator, cache_root);
    const current = try utils.tree_sitter_cache.stats(io, allocator, bundle_root);
    const bundles = try utils.tree_sitter_cache.bundleCount(io, allocator, cache_root);
    try utils.io.print(io, .stdout, "global cache: {s}\n", .{cache_root});
    try utils.io.print(io, .stdout, "current manifest hash: {s}\n", .{build_options.tree_sitter_manifest_hash});
    try utils.io.print(io, .stdout, "current bundle: {s}\n", .{bundle_root});
    try utils.io.print(io, .stdout, "bundles: {d}\n", .{bundles});
    try utils.io.print(io, .stdout, "total:\n", .{});
    try printCacheTotals(io, total.files, total.directories, total.bytes);
    try utils.io.print(io, .stdout, "current bundle:\n", .{});
    try printCacheTotals(io, current.files, current.directories, current.bytes);
}

fn run(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    var failure = cli_arguments.Failure{};
    const parsed = cli_arguments.parse(if (args.len == 0) &.{} else args[1..], &failure) catch |err| {
        var buffer: [4096]u8 = undefined;
        std.debug.print("{s}\n\n", .{failure.message(&buffer)});
        cli_help.brief(init.io, .stderr, failure.command) catch {};
        return err;
    };
    if (parsed.value(.color)) |mode| error_report.setColorMode(std.meta.stringToEnum(error_report.ColorMode, mode).?);
    if (parsed.help) return cli_help.show(init.io, .stdout, parsed.command);
    utils.profile.setEnabled(parsed.flag(.measure_profile));
    const directory = parsed.value(.profile) orelse return runCommand(init.io, allocator, init.minimal.environ, parsed);
    if (!utils.profile.available) return failCli("profiling is not included in this build; rebuild with -Dprofiling=true", .{});
    const name = cli_arguments.command(parsed.command).path;
    var session = utils.profile.Session.init(std.heap.smp_allocator, init.io, directory, @intCast(parsed.number(.profile_buffer_kb, utils.profile.default_buffer_kb)), .{
        .version = build_options.version,
        .commit = build_options.commit,
        .dirty = build_options.uncommitted_changes,
        .command = name,
    }) catch |err| return failCli("cannot create profile directory '{s}': {s}", .{ directory, @errorName(err) });
    defer session.deinit();
    utils.profile.activate(&session);
    defer utils.profile.deactivate();
    var operation = utils.profile.Operation.begin(name, .{});
    runCommand(init.io, allocator, init.minimal.environ, parsed) catch |err| {
        operation.outcome = .failed;
        operation.finish();
        session.write(true) catch |write_err| std.debug.print("profile export failed: {s}\n", .{@errorName(write_err)});
        return err;
    };
    operation.finish();
    try session.write(true);
}

fn runCommand(io: std.Io, allocator: std.mem.Allocator, environ: std.process.Environ, parsed: cli_arguments.Parsed) !void {
    switch (parsed.command) {
        .version => try version(io),
        .init => try cli_init.run(io, allocator, environ, .{
            .dir = parsed.operands[0] orelse ".",
            .entry = parsed.value(.entry),
            .package = parsed.flag(.package),
            .force = parsed.flag(.force),
            .git = .{ .user = parsed.value(.user), .host = parsed.value(.host), .disabled = parsed.flag(.no_git) },
        }),
        .doctor => try runDoctor(io, allocator, environ, .{
            .input_path = parsed.operands[0],
            .project_path = parsed.value(.project),
            .asset_base_dir = parsed.value(.asset_base_dir),
            .strict = parsed.flag(.strict),
        }),
        .add, .fetch, .update, .status => {
            cli_packages.run(allocator, io, environ, cli_arguments.command(parsed.command).name, .{
                .name = parsed.operands[0],
                .locked = parsed.flag(.locked),
                .project = parsed.value(.project),
                .git = parsed.value(.git),
                .tag = parsed.value(.tag),
                .branch = parsed.value(.branch),
                .rev = parsed.value(.rev),
            }) catch |err| {
                if (cli_packages.errorMessage(err)) |message| return failCli("{s}", .{message});
                return err;
            };
        },
        .debug_dump, .debug_expand => {
            const options = sourceOptions(parsed);
            applyDiagnosticOptions(options, null);
            var resolved = try resolveProjectOrUsage(allocator, io, options);
            defer resolved.deinit(allocator);
            applyDiagnosticOptions(options, &resolved);
            if (options.output_path) |output_path| {
                try validateOutputParentOrCliError(io, output_path);
                try validateOutputPathConflicts(io, allocator, &resolved, &.{.{ .path = output_path, .option = "--output" }});
            }
            if (parsed.command == .debug_expand) return cli_expand.run(io, allocator, resolved.entry_path, options.output_path);
            var progress = commandProgress(7, options);
            const request = app.SourceRequest{
                .input_path = resolved.entry_path,
                .asset_base_dir = resolved.asset_base_dir,
                .project_file = resolved.project_file,
                .layout_jobs = effectiveJobs(options, &resolved),
                .highlight_languages = resolved.highlight.languages,
            };
            if (options.output_path) |output_path| {
                try app.writeContextJson(io, allocator, request, output_path, &progress);
            } else try app.printContextJson(io, allocator, request, &progress);
        },
        .render, .present => {
            const options = sourceOptions(parsed);
            if (parsed.flag(.watch)) {
                applyDiagnosticOptions(options, null);
                try runWatchCommand(io, allocator, .{
                    .source = options,
                    .format = renderFormat(parsed),
                    .interval_ms = parsed.number(.interval_ms, 500),
                    .diagnostics_json_path = parsed.value(.diagnostics_json),
                });
            } else try runRenderCommand(io, allocator, .{
                .source = options,
                .format = renderFormat(parsed),
                .diagnostics_json_path = parsed.value(.diagnostics_json),
                .no_open = parsed.flag(.no_open),
            }, parsed.command == .present);
        },
        .debug_schedule, .debug_layout_trace, .debug_layout_conflicts => try runDebugCommand(io, allocator, parsed.command, sourceOptions(parsed)),
        .cache_clear, .cache_prune, .cache_stats => try runCacheCommand(io, allocator, parsed),
        .lsp => try lsp.run(io, std.heap.smp_allocator),
        .completion => try cli_completion.run(io, allocator, .{
            .shell = cli_completion.Shell.parse(parsed.operands[0].?).?,
            .print = parsed.flag(.print),
            .yes = parsed.flag(.yes),
        }),
        else => unreachable,
    }
}

fn runRenderCommand(io: std.Io, allocator: std.mem.Allocator, render_options: RenderOptions, presenting: bool) !void {
    const options = render_options.source;
    applyDiagnosticOptions(options, null);
    var resolved = try resolveProjectOrUsage(allocator, io, options);
    defer resolved.deinit(allocator);
    applyDiagnosticOptions(options, &resolved);
    const output_path = options.output_path orelse if (presenting)
        try cli_present.defaultOutputPath(allocator, io, resolved.entry_path)
    else
        try utils.fs.siblingPathWithExtension(
            allocator,
            resolved.entry_path,
            if (render_options.format == .pdf) "pdf" else "html",
        );
    try validateOutputParentOrCliError(io, output_path);
    if (render_options.diagnostics_json_path) |diagnostics_json_path| try validateOutputParentOrCliError(io, diagnostics_json_path);
    var output_targets = [_]OutputTarget{
        .{ .path = output_path, .option = "--output" },
        .{ .path = render_options.diagnostics_json_path orelse output_path, .option = "--diagnostics-json" },
    };
    const output_target_count: usize = if (render_options.diagnostics_json_path == null) 1 else 2;
    try validateOutputPathConflicts(io, allocator, &resolved, output_targets[0..output_target_count]);
    var progress = commandProgress(app.render_progress_steps, options);
    const jobs = effectiveJobs(options, &resolved);
    const backend_options = app.RenderOptions{
        .jobs = jobs,
        .cache = resolved.cache,
        .highlight_languages = resolved.highlight.languages,
    };
    const source = app.SourceRequest{
        .input_path = resolved.entry_path,
        .asset_base_dir = resolved.asset_base_dir,
        .project_file = resolved.project_file,
        .layout_jobs = jobs,
        .highlight_languages = resolved.highlight.languages,
    };
    switch (render_options.format) {
        .pdf => try app.writePdf(io, allocator, .{
            .source = source,
            .output_path = output_path,
            .options = .{
                .render = backend_options,
                .diagnostics_json_path = render_options.diagnostics_json_path,
            },
        }, &progress),
        .html => try app.writeHtml(io, allocator, .{
            .source = source,
            .output_path = output_path,
            .start_presentation = presenting,
            .options = .{
                .render = backend_options,
                .diagnostics_json_path = render_options.diagnostics_json_path,
            },
        }, &progress),
    }
    if (presenting) {
        const url = try cli_present.documentUrl(allocator, io, output_path);
        try utils.io.writeStdoutAll(io, url);
        try utils.io.writeStdoutAll(io, "\n");
        if (!render_options.no_open) cli_present.openBrowser(io, url) catch |err| {
            return failCli("could not open the browser ({s}); open the URL above, or use --no-open", .{@errorName(err)});
        };
    }
    return;
}

pub fn main(init: std.process.Init) void {
    const status = @import("cli/interrupt.zig").run(init, run) catch |err| {
        if (err != error.CliUsage and !error_report.isExpectedCliError(err)) error_report.printUnexpectedCliError(err);
        utils.profile.printIfEnabled();
        std.process.exit(if (err == error.CliUsage) 2 else 1);
    };
    utils.profile.printIfEnabled();
    if (status != 0) std.process.exit(status);
}
