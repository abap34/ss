const std = @import("std");
const packages = @import("project").packages;
const ast = @import("ast");
const core = @import("core");
const syntax = @import("../syntax.zig");
const syntax_hole = @import("../syntax/hole.zig");
const names = @import("../language/names.zig");
const stdlib_assets = @import("stdlib_assets");
const stdlib_source = @import("stdlib_source.zig");
const utils = @import("utils");
const error_report = utils.err;
const diagnostic_report = @import("diagnostic").report;
const source = utils.source;

const max_module_bytes = 256 * 1024;
const implicit_prelude_spec = "std:prelude";

pub const IncludeLoader = struct {
    io: std.Io,
    overlay: ?*const SourceOverlay = null,
    diagnostics: ?*LoadDiagnostics = null,
    file_inputs: ?*utils.FileInputs = null,

    pub fn resolver(self: *IncludeLoader) syntax.IncludeResolver {
        return .{ .context = self, .read = read, .report = report };
    }

    fn read(context: *anyopaque, allocator: std.mem.Allocator, from: []const u8, spec: []const u8) !ast.SourceFile {
        const self: *IncludeLoader = @ptrCast(@alignCast(context));
        if (std.mem.startsWith(u8, spec, "std:")) return error.InvalidIncludePath;
        if (spec.len == 0) return error.InvalidIncludePath;
        const path = try std.fs.path.resolve(allocator, &.{ std.fs.path.dirname(from) orelse ".", spec });
        errdefer allocator.free(path);
        const overlaid = if (self.overlay) |overlay| try overlay.get(path) else null;
        const text = if (overlaid) |bytes| try allocator.dupe(u8, bytes) else blk: {
            if (self.file_inputs) |inputs| try inputs.record(".", path, .file);
            const bytes = try readModuleFile(allocator, self.io, path);
            errdefer allocator.free(bytes);
            if (self.file_inputs) |inputs| try inputs.recordContents(path, bytes);
            break :blk bytes;
        };
        return .{ .path = path, .source = text, .offset = 0 };
    }

    fn report(context: *anyopaque, path: []const u8, text: []const u8, err: anyerror, diagnostic: ?syntax.ParseDiagnostic) !void {
        const self: *IncludeLoader = @ptrCast(@alignCast(context));
        if (err == error.OutOfMemory or err == error.Canceled) return;
        if (self.diagnostics) |bag| {
            var buffer: [512]u8 = undefined;
            const message = if (diagnostic) |diag| diagnostic_report.formatParseDiagnostic(&buffer, diag) else diagnostic_report.formatParseFailureWithoutDiagnostic(&buffer, err);
            try bag.add(path, text, .@"error", @errorName(err), message, if (diagnostic) |diag| diag.span else null, null);
        }
    }
};

pub const SourceOverlay = struct {
    allocator: std.mem.Allocator,
    by_path: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) SourceOverlay {
        return .{
            .allocator = allocator,
            .by_path = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *SourceOverlay) void {
        var iterator = self.by_path.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.by_path.deinit();
    }

    pub fn put(self: *SourceOverlay, path: []const u8, text: []const u8) !void {
        const absolute = try std.fs.path.resolve(self.allocator, &.{path});
        errdefer self.allocator.free(absolute);
        const owned_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_text);
        if (self.by_path.fetchRemove(absolute)) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        try self.by_path.put(absolute, owned_text);
    }

    pub fn get(self: *const SourceOverlay, path: []const u8) !?[]const u8 {
        const absolute = try std.fs.path.resolve(self.allocator, &.{path});
        defer self.allocator.free(absolute);
        return self.by_path.get(absolute);
    }
};

const embedded_modules = stdlib_assets.modules;
pub const standard_module_specs = blk: {
    var specs: [embedded_modules.len][]const u8 = undefined;
    for (embedded_modules, 0..) |module, index| specs[index] = module.spec;
    break :blk specs;
};

pub const EmbeddedSyntaxCache = struct {
    arena: std.heap.ArenaAllocator,
    modules: [embedded_modules.len]?ast.Module = @splat(null),
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator) EmbeddedSyntaxCache {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *EmbeddedSyntaxCache) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn parsedModuleCount(self: *EmbeddedSyntaxCache, io: std.Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var count: usize = 0;
        for (self.modules) |maybe_module| if (maybe_module != null) {
            count += 1;
        };
        return count;
    }

    fn cloneModule(self: *EmbeddedSyntaxCache, io: std.Io, allocator: std.mem.Allocator, index: usize, failure: *syntax.ParseFailure) !ast.Module {
        failure.* = .{};
        // A module is parsed once; a caller that needs it meanwhile waits.
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.modules[index] == null) {
            const parse_start = utils.profile.start();
            defer utils.profile.recordAnalysis(.embedded_parse, parse_start);
            self.modules[index] = try syntax.parseWithOptions(
                self.arena.allocator(),
                embedded_modules[index].source,
                embedded_modules[index].spec,
                .{ .failure = failure },
            );
        }
        const clone_start = utils.profile.start();
        defer utils.profile.recordAnalysis(.embedded_clone, clone_start);
        return try self.modules[index].?.clone(allocator);
    }
};

pub const ModuleGraph = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayList(core.SourceModule),
    recovery_holes: std.ArrayList(syntax_hole.ModuleResult) = .empty,
    module_order: std.ArrayList(core.SourceModuleId),
    project_implicit_import_ids: std.ArrayList(core.SourceModuleId),
    project_import_ids: std.ArrayList(core.SourceModuleId),
    /// The `std:` specification of a project file that is one of the
    /// standard library's sources; null for every other project.
    project_spec: ?[]u8 = null,

    // Both lists and their modules use this graph's allocator. Allocation
    // failure leaves both owners unchanged.
    pub fn moveModulesTo(self: *ModuleGraph, destination: *std.ArrayList(core.SourceModule)) !void {
        try destination.ensureUnusedCapacity(self.allocator, self.modules.items.len);
        destination.appendSliceAssumeCapacity(self.modules.items);
        self.modules.deinit(self.allocator);
        self.modules = .empty;
    }

    pub fn deinit(self: *ModuleGraph) void {
        for (self.modules.items) |*module| module.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        for (self.recovery_holes.items) |*table| table.result.deinit(self.allocator);
        self.recovery_holes.deinit(self.allocator);
        self.module_order.deinit(self.allocator);
        self.project_implicit_import_ids.deinit(self.allocator);
        self.project_import_ids.deinit(self.allocator);
        if (self.project_spec) |spec| self.allocator.free(spec);
    }
};

pub const LoadDiagnostics = @import("diagnostic").Bag;

pub const LoadOptions = struct {
    project_file: ?[]const u8 = null,
    /// The project's source file. A file inside a standard-library root
    /// (`stdlib_source.Roots`) is that `std:` module.
    project_path: ?[]const u8 = null,
    file_inputs: ?*utils.FileInputs = null,
    cancellation: ?utils.Cancellation = null,
    overlay: ?*const SourceOverlay = null,
    diagnostics: ?*LoadDiagnostics = null,
    print_diagnostics: bool = true,
    recovering: bool = false,
    embedded_cache: ?*EmbeddedSyntaxCache = null,
};

pub fn loadGraph(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    project_module: ast.Module,
) !ModuleGraph {
    return loadGraphWithOverlay(allocator, io, project_dir, project_module, null);
}

pub fn loadGraphWithOverlay(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    project_module: ast.Module,
    overlay: ?*const SourceOverlay,
) !ModuleGraph {
    return loadGraphWithOptions(allocator, io, project_dir, project_module, .{ .overlay = overlay });
}

pub fn loadGraphWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    project_module: ast.Module,
    options: LoadOptions,
) !ModuleGraph {
    const measure_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.module_graph, measure_start);
    var builder = Builder{
        .allocator = allocator,
        .io = io,
        .overlay = options.overlay,
        .file_inputs = options.file_inputs,
        .diagnostics = options.diagnostics,
        .print_diagnostics = options.print_diagnostics,
        .recovering = options.recovering,
        .embedded_cache = options.embedded_cache,
        .cancellation = options.cancellation,
        .modules = std.ArrayList(core.SourceModule).empty,
        .by_key = std.StringHashMap(core.SourceModuleId).init(allocator),
        .state_by_id = std.AutoHashMap(core.SourceModuleId, VisitState).init(allocator),
        .next_id = 1,
        .packages = packages.resolve.Resolver.init(allocator, io, project_dir, options.file_inputs),
    };
    defer builder.deinit();
    builder.packages.config_path = options.project_file;

    var graph = ModuleGraph{
        .allocator = allocator,
        .modules = .empty,
        .module_order = .empty,
        .project_implicit_import_ids = .empty,
        .project_import_ids = .empty,
    };
    errdefer graph.deinit();

    if (options.project_path) |path| graph.project_spec = try stdlib_source.moduleSpec(allocator, io, path);
    // The prelude is selected by module specification alone: project and
    // `pkg:` modules import it, `std:` modules never do, even as the project.
    // Every document still loads it: the standard library relies on modules
    // it does not import, such as std:internal/settings for page fields.
    const prelude_id = try builder.loadImport(project_dir, implicit_prelude_spec);
    if (graph.project_spec == null) try graph.project_implicit_import_ids.append(allocator, prelude_id);

    for (project_module.imports.items) |import_decl| {
        const module_id = try builder.loadImport(import_decl.base_dir orelse project_dir, import_decl.spec);
        try graph.project_import_ids.append(allocator, module_id);
    }

    var seen = std.AutoHashMap(core.SourceModuleId, void).init(allocator);
    defer seen.deinit();
    try builder.appendPostOrder(prelude_id, &graph.module_order, &seen);
    for (graph.project_import_ids.items) |module_id| {
        try builder.appendPostOrder(module_id, &graph.module_order, &seen);
    }

    graph.modules = try builder.takeModules();
    graph.recovery_holes = builder.recovery_holes;
    builder.recovery_holes = .empty;
    return graph;
}

pub fn formatUnknownImportMessage(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    import_spec: []const u8,
) ![]u8 {
    if (std.mem.startsWith(u8, import_spec, "pkg:")) return std.fmt.allocPrint(allocator, "package module was not found: {s}", .{import_spec});
    if (std.mem.startsWith(u8, import_spec, "std:")) {
        return std.fmt.allocPrint(
            allocator,
            "stdlib module was not found: {s}",
            .{import_spec},
        );
    }
    const resolved = try resolveExplicitPathForMessage(allocator, base_dir, import_spec);
    defer allocator.free(resolved);
    return std.fmt.allocPrint(
        allocator,
        "module file was not found: {s}",
        .{resolved},
    );
}

pub fn isImportReadFailure(err: anyerror) bool {
    return core.catalog.packageError(err) != null or (err != error.FileNotFound and error_report.isFileSystemError(err));
}

/// The diagnostic code of an import that could not be read: the package
/// code when a `pkg:` import could not be resolved, `ImportReadFailed`
/// when the module file could not be read.
pub fn importReadFailureCode(err: anyerror) []const u8 {
    return if (core.catalog.packageError(err)) |failure| core.catalog.name(failure.code) else core.catalog.name(.ImportReadFailed);
}

pub fn formatImportReadFailureMessage(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    import_spec: []const u8,
    err: anyerror,
) ![]u8 {
    if (core.catalog.packageError(err)) |failure| return allocator.dupe(u8, failure.message);
    const resolved = try resolveExplicitPathForMessage(allocator, base_dir, import_spec);
    defer allocator.free(resolved);
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => std.fmt.allocPrint(
            allocator,
            "module file is not readable: {s}",
            .{resolved},
        ),
        error.FileTooBig, error.StreamTooLong => std.fmt.allocPrint(
            allocator,
            "module file exceeds the {d}-byte limit: {s}",
            .{ max_module_bytes, resolved },
        ),
        error.IsDir => std.fmt.allocPrint(
            allocator,
            "module path is a directory: {s}",
            .{resolved},
        ),
        error.NotDir => std.fmt.allocPrint(
            allocator,
            "a module path component is not a directory: {s}",
            .{resolved},
        ),
        else => blk: {
            if (!isImportReadFailure(err)) return error.UnexpectedImportReadFailure;
            var reason_buf: [256]u8 = undefined;
            break :blk std.fmt.allocPrint(
                allocator,
                "could not read module file {s}: {s}",
                .{ resolved, error_report.formatErrorReason(&reason_buf, err) },
            );
        },
    };
}

pub const UnknownImportReport = struct {
    message: []u8,
    span: ast.Span,
    code: []const u8 = core.catalog.name(.UnknownImport),

    pub fn deinit(self: *UnknownImportReport, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

pub fn findUnknownImportReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    program: ast.Module,
    overlay: ?*const SourceOverlay,
    project_file: ?[]const u8,
) !?UnknownImportReport {
    for (program.imports.items) |import_decl| {
        const resolved = resolveImport(allocator, io, import_decl.base_dir orelse base_dir, import_decl.spec, overlay, project_file, null) catch |err| switch (err) {
            error.UnknownImport => {
                return .{
                    .message = try formatUnknownImportMessage(allocator, import_decl.base_dir orelse base_dir, import_decl.spec),
                    .span = import_decl.span,
                };
            },
            else => return err,
        };
        freeResolvedModule(allocator, resolved);
    }
    return null;
}

pub fn findImportReadFailureReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    program: ast.Module,
    overlay: ?*const SourceOverlay,
    expected_error: anyerror,
    project_file: ?[]const u8,
) !?UnknownImportReport {
    for (program.imports.items) |import_decl| {
        const resolved = resolveImport(allocator, io, import_decl.base_dir orelse base_dir, import_decl.spec, overlay, project_file, null) catch |err| {
            if (err != expected_error) return err;
            return .{
                .message = try formatImportReadFailureMessage(allocator, import_decl.base_dir orelse base_dir, import_decl.spec, err),
                .span = import_decl.span,
                .code = importReadFailureCode(err),
            };
        };
        freeResolvedModule(allocator, resolved);
    }
    return null;
}

pub fn importFailureSpan(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    program: *const ast.Module,
    overlay: ?*const SourceOverlay,
    diagnostics: *const LoadDiagnostics,
    project_file: ?[]const u8,
) !?source.ByteSpan {
    for (diagnostics.items.items) |diagnostic| {
        for (program.imports.items) |import_decl| {
            if (try importMatchesDiagnosticPath(allocator, io, import_decl.base_dir orelse base_dir, import_decl.spec, diagnostic.path, overlay, project_file)) {
                return .{ .start = import_decl.span.start, .end = import_decl.span.end };
            }
        }
    }
    return null;
}

fn importMatchesDiagnosticPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    import_spec: []const u8,
    diagnostic_path: []const u8,
    overlay: ?*const SourceOverlay,
    project_file: ?[]const u8,
) !bool {
    const resolved = resolveImport(allocator, io, base_dir, import_spec, overlay, project_file, null) catch |err| switch (err) {
        error.UnknownImport => return false,
        else => return err,
    };
    defer freeResolvedModule(allocator, resolved);
    if (resolved.path) |path| {
        return std.mem.eql(u8, path, diagnostic_path);
    }
    return std.mem.eql(u8, resolved.spec, diagnostic_path);
}

const VisitState = enum {
    visiting,
    done,
};

const ResolvedModule = struct {
    key: []u8,
    path: ?[]u8,
    source: []u8,
    spec: []u8,
};

const Builder = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    overlay: ?*const SourceOverlay,
    diagnostics: ?*LoadDiagnostics,
    print_diagnostics: bool,
    file_inputs: ?*utils.FileInputs,
    recovering: bool,
    embedded_cache: ?*EmbeddedSyntaxCache,
    cancellation: ?utils.Cancellation,
    modules: std.ArrayList(core.SourceModule),
    recovery_holes: std.ArrayList(syntax_hole.ModuleResult) = .empty,
    by_key: std.StringHashMap(core.SourceModuleId),
    state_by_id: std.AutoHashMap(core.SourceModuleId, VisitState),
    next_id: core.SourceModuleId,
    packages: packages.resolve.Resolver,

    fn deinit(self: *Builder) void {
        self.packages.deinit();
        var key_iterator = self.by_key.keyIterator();
        while (key_iterator.next()) |key| self.allocator.free(key.*);
        self.by_key.deinit();
        self.state_by_id.deinit();
        for (self.modules.items) |*module| module.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        for (self.recovery_holes.items) |*table| table.result.deinit(self.allocator);
        self.recovery_holes.deinit(self.allocator);
    }

    fn addDiagnostic(
        self: *Builder,
        path: []const u8,
        text: []const u8,
        severity: core.DiagnosticSeverity,
        code: []const u8,
        message: []const u8,
        span: ?source.ByteSpan,
    ) !void {
        if (self.diagnostics) |diagnostics| {
            try diagnostics.add(path, text, severity, code, message, span, null);
        }
    }

    fn addParseFailureDiagnostic(self: *Builder, path: []const u8, text: []const u8, err: anyerror, diagnostic: ?syntax.ParseDiagnostic) !void {
        var message_buf: [256]u8 = undefined;
        const message = if (diagnostic) |diag|
            diagnostic_report.formatParseDiagnostic(&message_buf, diag)
        else
            diagnostic_report.formatParseFailureWithoutDiagnostic(&message_buf, err);
        try self.addDiagnostic(path, text, .@"error", @errorName(err), message, if (diagnostic) |diag| .{ .start = diag.span.start, .end = diag.span.end } else null);
        if (self.print_diagnostics) {
            diagnostic_report.printParseError(path, text, err, diagnostic);
        }
    }

    fn addParseHoleDiagnostics(self: *Builder, path: []const u8, text: []const u8, files: []const ast.SourceFile, hole_diagnostics: []const syntax_hole.Diagnostic) !void {
        const diagnostics = self.diagnostics orelse return;
        if (hole_diagnostics.len == 0) return;
        for (hole_diagnostics) |diagnostic| {
            const location = ast.SourceFile.locate(files, path, text, diagnostic.span);
            const source_id = try diagnostics.registerSource(location.path, location.source);
            var message_buf: [256]u8 = undefined;
            const message = diagnostic_report.formatParseDiagnostic(&message_buf, diagnostic);
            try diagnostics.addAt(source_id, .@"error", @errorName(diagnostic.err), message, .{
                .start = location.span.start,
                .end = location.span.end,
            }, null);
        }
    }

    fn takeModules(self: *Builder) !std.ArrayList(core.SourceModule) {
        const out = self.modules;
        self.modules = .empty;
        return out;
    }

    fn loadImport(self: *Builder, importer_dir: []const u8, import_spec: []const u8) anyerror!core.SourceModuleId {
        if (self.cancellation) |token| try token.check();
        const resolved = if (std.mem.startsWith(u8, import_spec, "pkg:")) blk: {
            const path = try self.packages.resolve(importer_dir, import_spec);
            break :blk try resolveFileModule(self.allocator, self.io, path, import_spec, self.overlay, self.file_inputs);
        } else try resolveImport(self.allocator, self.io, importer_dir, import_spec, self.overlay, self.packages.config_path, self.file_inputs);
        defer freeResolvedModule(self.allocator, resolved);
        return try self.loadResolved(.library, resolved);
    }

    fn loadResolved(self: *Builder, kind: core.SourceModuleKind, resolved: ResolvedModule) anyerror!core.SourceModuleId {
        if (self.by_key.get(resolved.key)) |existing_id| {
            return existing_id;
        }

        const module_id = self.next_id;
        self.next_id += 1;

        const text = try self.allocator.dupe(u8, resolved.source);
        var owns_source = true;
        errdefer if (owns_source) self.allocator.free(text);
        const parse_path = resolved.path orelse resolved.spec;
        const cached_index = if (self.embedded_cache != null and resolved.path == null) embeddedModuleIndex(resolved.spec) else null;
        var parse_failure: syntax.ParseFailure = .{};
        var include_loader = IncludeLoader{ .io = self.io, .overlay = self.overlay, .diagnostics = self.diagnostics, .file_inputs = self.file_inputs };
        const module_syntax = if (cached_index) |index| self.embedded_cache.?.cloneModule(self.io, self.allocator, index, &parse_failure) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            try self.addParseFailureDiagnostic(parse_path, text, err, parse_failure.diagnostic);
            return error.DiagnosticsFailed;
        } else blk: {
            const parse_start = utils.profile.start();
            defer utils.profile.recordAnalysis(if (embeddedModuleIndex(resolved.spec) != null) .embedded_parse else .module_parse, parse_start);
            break :blk if (self.recovering) recover: {
                var result = syntax.parseRecoveringWithOptions(self.allocator, text, parse_path, .{ .failure = &parse_failure, .cancellation = self.cancellation, .include_resolver = include_loader.resolver() }) catch |err| {
                    if (err == error.OutOfMemory or err == error.Canceled) return err;
                    try self.addParseFailureDiagnostic(parse_path, text, err, parse_failure.diagnostic);
                    return error.DiagnosticsFailed;
                };
                errdefer result.module.deinit(self.allocator);
                errdefer result.holes.deinit(self.allocator);
                try self.addParseHoleDiagnostics(parse_path, text, result.module.source_files.items, result.holes.diagnostics);
                try self.recovery_holes.append(self.allocator, .{ .module_id = module_id, .result = result.holes });
                break :recover result.module;
            } else syntax.parseWithOptions(self.allocator, text, parse_path, .{ .failure = &parse_failure, .cancellation = self.cancellation, .include_resolver = include_loader.resolver() }) catch |err| {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                try self.addParseFailureDiagnostic(parse_path, text, err, parse_failure.diagnostic);
                return error.DiagnosticsFailed;
            };
        };
        var owns_module_syntax = true;
        errdefer if (owns_module_syntax) {
            var cleanup = module_syntax;
            cleanup.deinit(self.allocator);
        };
        if (kind == .project) unreachable;

        const key = try self.allocator.dupe(u8, resolved.key);
        var owns_key = true;
        errdefer if (owns_key) self.allocator.free(key);
        try self.by_key.put(key, module_id);
        owns_key = false;

        const spec = try self.allocator.dupe(u8, resolved.spec);
        var owns_spec = true;
        errdefer if (owns_spec) self.allocator.free(spec);
        const path = if (resolved.path) |path_value| try self.allocator.dupe(u8, path_value) else null;
        var owns_path = path != null;
        errdefer if (owns_path) if (path) |owned_path| self.allocator.free(owned_path);

        const line_index = try source.LineIndex.init(self.allocator, text);
        var owns_line_index = true;
        errdefer if (owns_line_index) line_index.deinit(self.allocator);
        try self.modules.append(self.allocator, .{
            .id = module_id,
            .kind = kind,
            .spec = spec,
            .path = path,
            .source = text,
            .line_index = line_index,
            .syntax = module_syntax,
            .implicit_import_ids = .empty,
            .resolved_import_ids = .empty,
        });
        owns_source = false;
        owns_module_syntax = false;
        owns_spec = false;
        owns_path = false;
        owns_line_index = false;
        try self.modules.items[self.modules.items.len - 1].prepareIncludes(self.allocator);

        const importer_base_dir = if (path) |module_path| std.fs.path.dirname(module_path) orelse "." else ".";
        if (shouldImplicitlyImportPrelude(kind, spec)) {
            const import_id = try self.loadImport(importer_base_dir, implicit_prelude_spec);
            const module = self.moduleByIdMutable(module_id).?;
            try module.implicit_import_ids.append(self.allocator, import_id);
        }
        for (module_syntax.imports.items) |import_decl| {
            const physical = ast.SourceFile.locate(module_syntax.source_files.items, path orelse spec, text, import_decl.span);
            const base_dir = import_decl.base_dir orelse importer_base_dir;
            const import_id = self.loadImport(base_dir, import_decl.spec) catch |err| {
                if (err == error.UnknownImport) {
                    const message = try formatUnknownImportMessage(self.allocator, base_dir, import_decl.spec);
                    defer self.allocator.free(message);
                    try self.addDiagnostic(physical.path, physical.source, .@"error", core.catalog.name(.UnknownImport), message, physical.span);
                    if (self.print_diagnostics) {
                        diagnostic_report.print(.{
                            .path = physical.path,
                            .source = physical.source,
                            .severity = .@"error",
                            .code = core.catalog.name(.UnknownImport),
                            .message = message,
                            .span = physical.span,
                        });
                    }
                    return error.DiagnosticsFailed;
                }
                if (isImportReadFailure(err)) {
                    const message = try formatImportReadFailureMessage(self.allocator, base_dir, import_decl.spec, err);
                    defer self.allocator.free(message);
                    try self.addDiagnostic(physical.path, physical.source, .@"error", importReadFailureCode(err), message, physical.span);
                    if (self.print_diagnostics) {
                        diagnostic_report.print(.{
                            .path = physical.path,
                            .source = physical.source,
                            .severity = .@"error",
                            .code = importReadFailureCode(err),
                            .message = message,
                            .span = physical.span,
                        });
                    }
                    return error.DiagnosticsFailed;
                }
                return err;
            };
            const module = self.moduleByIdMutable(module_id).?;
            try module.resolved_import_ids.append(self.allocator, import_id);
        }

        try self.state_by_id.put(module_id, .done);
        return module_id;
    }

    fn moduleByIdMutable(self: *Builder, id: core.SourceModuleId) ?*core.SourceModule {
        for (self.modules.items) |*module| {
            if (module.id == id) return module;
        }
        return null;
    }

    fn appendPostOrder(
        self: *Builder,
        module_id: core.SourceModuleId,
        order: *std.ArrayList(core.SourceModuleId),
        seen: *std.AutoHashMap(core.SourceModuleId, void),
    ) !void {
        if (seen.contains(module_id)) return;
        const gop = try self.state_by_id.getOrPut(module_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .visiting;
        } else if (gop.value_ptr.* == .visiting) {
            return error.ImportCycle;
        } else if (gop.value_ptr.* == .done and seen.contains(module_id)) {
            return;
        } else {
            gop.value_ptr.* = .visiting;
        }

        const module = self.moduleByIdMutable(module_id) orelse return error.UnknownImport;
        for (module.implicit_import_ids.items) |import_id| {
            if (self.state_by_id.get(import_id)) |state| {
                if (state == .visiting) {
                    try self.reportImportCycle(module, null);
                    return error.DiagnosticsFailed;
                }
            }
            try self.appendPostOrder(import_id, order, seen);
        }
        for (module.resolved_import_ids.items, 0..) |import_id, import_index| {
            if (self.state_by_id.get(import_id)) |state| {
                if (state == .visiting) {
                    try self.reportImportCycle(module, import_index);
                    return error.DiagnosticsFailed;
                }
            }
            try self.appendPostOrder(import_id, order, seen);
        }
        gop.value_ptr.* = .done;
        try seen.put(module_id, {});
        try order.append(self.allocator, module_id);
    }

    fn reportImportCycle(self: *Builder, module: *const core.SourceModule, import_index: ?usize) !void {
        const span: ?source.ByteSpan = if (import_index) |index| blk: {
            if (index >= module.syntax.imports.items.len) break :blk null;
            const import_span = module.syntax.imports.items[index].span;
            break :blk .{ .start = import_span.start, .end = import_span.end };
        } else null;
        const physical = module.location(span orelse .{ .start = 0, .end = 0 });
        const path = physical.path;
        const physical_span = if (span != null) physical.span else null;
        const message = "import graph contains a cycle";
        try self.addDiagnostic(path, physical.source, .@"error", core.catalog.name(.ImportCycle), message, physical_span);
        if (!self.print_diagnostics) return;
        diagnostic_report.print(.{
            .path = path,
            .source = physical.source,
            .severity = .@"error",
            .code = core.catalog.name(.ImportCycle),
            .message = message,
            .span = physical_span,
        });
    }
};

fn shouldImplicitlyImportPrelude(kind: core.SourceModuleKind, spec: []const u8) bool {
    if (kind == .project) return true;
    return !std.mem.startsWith(u8, spec, "std:");
}

fn embeddedModuleIndex(spec: []const u8) ?usize {
    for (embedded_modules, 0..) |module, index| {
        if (std.mem.eql(u8, module.spec, spec)) return index;
    }
    return null;
}

fn resolveImport(
    allocator: std.mem.Allocator,
    io: std.Io,
    importer_dir: []const u8,
    import_spec: []const u8,
    overlay: ?*const SourceOverlay,
    project_file: ?[]const u8,
    inputs: ?*utils.FileInputs,
) !ResolvedModule {
    if (std.mem.startsWith(u8, import_spec, "std:")) {
        return (try resolveStdModule(allocator, import_spec)) orelse error.UnknownImport;
    }
    if (std.mem.startsWith(u8, import_spec, "pkg:")) {
        var resolver = packages.resolve.Resolver.init(allocator, io, importer_dir, inputs);
        defer resolver.deinit();
        resolver.config_path = project_file;
        const path = try resolver.resolve(importer_dir, import_spec);
        return resolveFileModule(allocator, io, path, import_spec, overlay, inputs);
    }
    const path = try resolveExplicitPath(allocator, importer_dir, import_spec);
    defer allocator.free(path);
    return resolveFileModule(allocator, io, path, import_spec, overlay, inputs);
}

fn resolveFileModule(allocator: std.mem.Allocator, io: std.Io, module_path: []const u8, import_spec: []const u8, overlay: ?*const SourceOverlay, inputs: ?*utils.FileInputs) !ResolvedModule {
    const path = try allocator.dupe(u8, module_path);
    errdefer allocator.free(path);
    const overlaid = if (overlay) |sources| try sources.get(path) else null;
    const module_text = if (overlaid) |bytes| try allocator.dupe(u8, bytes) else blk: {
        if (inputs) |observed| try observed.record(".", path, .file);
        const bytes = readModuleFile(allocator, io, path) catch |err| switch (err) {
            error.FileNotFound => return error.UnknownImport,
            else => return err,
        };
        errdefer allocator.free(bytes);
        if (inputs) |observed| try observed.recordContents(path, bytes);
        break :blk bytes;
    };
    errdefer allocator.free(module_text);
    const key = try allocator.dupe(u8, path);
    errdefer allocator.free(key);
    const spec = try allocator.dupe(u8, import_spec);
    errdefer allocator.free(spec);
    return .{
        .key = key,
        .path = path,
        .source = module_text,
        .spec = spec,
    };
}

fn freeResolvedModule(allocator: std.mem.Allocator, resolved: ResolvedModule) void {
    allocator.free(resolved.key);
    if (resolved.path) |path| allocator.free(path);
    allocator.free(resolved.source);
    allocator.free(resolved.spec);
}

fn resolveStdModule(allocator: std.mem.Allocator, spec: []const u8) !?ResolvedModule {
    for (embedded_modules) |module| {
        if (std.mem.eql(u8, module.spec, spec)) {
            const key = try allocator.dupe(u8, spec);
            errdefer allocator.free(key);
            const module_source = try allocator.dupe(u8, module.source);
            errdefer allocator.free(module_source);
            const owned_spec = try allocator.dupe(u8, spec);
            return .{
                .key = key,
                .path = null,
                .source = module_source,
                .spec = owned_spec,
            };
        }
    }
    return null;
}

fn resolveExplicitPath(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    spec: []const u8,
) ![]u8 {
    const normalized = try specWithDefaultExtension(allocator, spec);
    defer allocator.free(normalized);
    if (std.fs.path.isAbsolute(normalized)) return allocator.dupe(u8, normalized);
    return std.fs.path.resolve(allocator, &.{ base_dir, normalized });
}

fn resolveExplicitPathForMessage(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    spec: []const u8,
) ![]u8 {
    return resolveExplicitPath(allocator, base_dir, spec);
}

fn specWithDefaultExtension(allocator: std.mem.Allocator, spec: []const u8) ![]u8 {
    return names.importPathWithDefaultExtension(allocator, spec);
}

fn readModuleFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) ![]u8 {
    return utils.fs.readFileAllocLimited(io, allocator, path, .limited(max_module_bytes));
}
