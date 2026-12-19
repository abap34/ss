const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const testing = std.testing;

const File = struct { path: []const u8, source: []const u8 };

const Expected = struct {
    /// The file the diagnostic is reported in.
    file: []const u8,
    /// Text the diagnostic's message contains.
    message: []const u8,
};

/// Analyzes `main.ss` with the other files beside it. With `expected`, the
/// analysis must fail with one InternalModuleImport diagnostic at an import
/// specification of that file.
fn exercise(main: []const u8, files: []const File, expected: ?Expected) !void {
    return exerciseAt("main.ss", main, files, expected);
}

fn exerciseAt(main_path: []const u8, main: []const u8, files: []const File, expected: ?Expected) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = if (std.fs.path.isAbsolute(main_path)) main_path else try std.fs.path.join(allocator, &.{ root, main_path });
    var overlay = compiler.module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    for (files) |file| try overlay.put(try std.fs.path.join(allocator, &.{ root, file.path }), file.source);
    var source_buf = try allocator.dupe(u8, main);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, std.fs.path.dirname(path).?, syntax, .{ .overlay = &overlay, .project_path = path });
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, root, &source_buf, &syntax, &modules, .{});
    defer state.deinit();
    const want = expected orelse {
        errdefer for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data == .report) std.debug.print("{f}: {s}\n", .{ diagnostic.origin orelse core.SourceOrigin{}, diagnostic.data.report.message });
        };
        try compiler.analysis.analyzeDocumentState(allocator, &state);
        return;
    };
    try testing.expectError(error.DiagnosticsFailed, compiler.analysis.analyzeDocumentState(allocator, &state));
    var found: usize = 0;
    for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data != .report or !std.mem.eql(u8, diagnostic.code(), "InternalModuleImport")) continue;
        found += 1;
        try testing.expect(std.mem.indexOf(u8, diagnostic.data.report.message, want.message) != null);
        const origin = diagnostic.origin orelse return error.ExpectedOrigin;
        try testing.expect(std.mem.endsWith(u8, origin.path orelse "", want.file));
        const file_source = if (std.mem.eql(u8, want.file, main_path)) main else for (files) |file| {
            if (std.mem.eql(u8, file.path, want.file)) break file.source;
        } else return error.UnknownFile;
        const span = origin.span orelse return error.ExpectedSpan;
        try testing.expect(std.mem.startsWith(u8, file_source[span.start..span.end], "std:internal/"));
    }
    if (found != 1) {
        for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data == .report) std.debug.print("{s}: {s}\n", .{ diagnostic.code(), diagnostic.data.report.message });
        }
        return error.ExpectedOneDiagnostic;
    }
}

test "a project cannot import internal standard modules" {
    try exercise(
        \\import std:internal/kernel using { replace }
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "import std:string using { replace } instead" });
    try exercise(
        \\import std:internal/kernel using { max }
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "'max' is available without an import" });
    try exercise(
        \\import std:internal/kernel using { place_on! }
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "place!(value, target = page)" });
    try exercise(
        \\import std:internal/settings
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "module 'std:internal/settings' is internal to the standard library" });
}

test "modules a project imports by path belong to the project" {
    try exercise(
        \\import lib using *
        \\page main
        \\end
    , &.{.{ .path = "lib.ss", .source = "import std:internal/kernel\n" }}, .{ .file = "lib.ss", .message = "is internal to the standard library" });
}

test "a project may name its own modules internal" {
    try exercise(
        \\import ./internal/helper as helper
        \\page main
        \\  text!(helper::label())
        \\end
    , &.{.{ .path = "internal/helper.ss", .source = "fn label() -> String = \"helper\"\n" }}, null);
}

const opens_settings =
    \\import std:internal/settings
    \\page main
    \\end
;

test "standard-library sources opened directly belong to the standard library" {
    // A file inside a configured standard-library root is its `std:` module:
    // the checkout this binary was built from, and the cached copies of the
    // embedded sources.
    const roots = try compiler.stdlib_source.configuredRoots(testing.allocator, testing.io);
    defer roots.deinit(testing.allocator);
    const checkout = try std.fs.path.join(testing.allocator, &.{ roots.checkout.?, "document.ss" });
    defer testing.allocator.free(checkout);
    try exerciseAt(checkout, opens_settings, &.{}, null);
    const cached = try std.fs.path.join(testing.allocator, &.{ roots.cache.?, "document.ss" });
    defer testing.allocator.free(cached);
    try exerciseAt(cached, opens_settings, &.{}, null);
    // Elsewhere, and for a file that is no standard-library module, a file
    // is a project module whatever its path looks like.
    const unregistered = try std.fs.path.join(testing.allocator, &.{ roots.checkout.?, "unregistered-visibility-test.ss" });
    defer testing.allocator.free(unregistered);
    try exerciseAt(unregistered, opens_settings, &.{}, .{ .file = unregistered, .message = "is internal to the standard library" });
    try exerciseAt("stdlib/document.ss", opens_settings, &.{}, .{ .file = "stdlib/document.ss", .message = "is internal to the standard library" });
    try exerciseAt("project/document.ss", opens_settings, &.{}, .{ .file = "project/document.ss", .message = "is internal to the standard library" });
}

const uses_prelude =
    \\fn label() -> String = "local"
    \\page main
    \\  text!(label())
    \\end
;

/// Loads and analyzes `source` as the project file `path`.
fn analyzeProject(allocator: std.mem.Allocator, path: []const u8, source: []const u8) !struct { core.DocumentState, bool } {
    var source_buf = try allocator.dupe(u8, source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, std.fs.path.dirname(path) orelse ".", syntax, .{ .project_path = path });
    defer modules.deinit();
    if (modules.module_graph.project_spec != null) try testing.expectEqual(@as(usize, 0), modules.module_graph.project_implicit_import_ids.items.len);
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, std.fs.path.dirname(path) orelse ".", &source_buf, &syntax, &modules, .{});
    errdefer state.deinit();
    compiler.analysis.analyzeDocumentState(allocator, &state) catch |err| switch (err) {
        error.DiagnosticsFailed => return .{ state, false },
        else => return err,
    };
    return .{ state, true };
}

test "a standard-library source opened directly is named by its std: specification and does not import the prelude" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const roots = try compiler.stdlib_source.configuredRoots(allocator, testing.io);
    const path = try std.fs.path.join(allocator, &.{ roots.checkout.?, "internal", "numbering.ss" });

    var standard, const standard_ok = try analyzeProject(allocator, path, uses_prelude);
    defer standard.deinit();
    try testing.expectEqualStrings("std:internal/numbering", standard.projectModule().spec);
    try testing.expectEqualStrings(path, standard.projectModule().path.?);
    try testing.expectEqual(@as(usize, 0), standard.projectModule().implicit_import_ids.items.len);
    // The prelude's names are out of scope, as for any `std:` module, while
    // the document still loads the standard library the kernel reads.
    try testing.expect(!standard_ok);
    var reports: usize = 0;
    for (standard.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data != .report) continue;
        reports += 1;
        try testing.expectEqualStrings("UnknownFunction", diagnostic.code());
        try testing.expect(std.mem.indexOf(u8, diagnostic.data.report.message, "text!") != null);
    }
    try testing.expectEqual(@as(usize, 1), reports);
    try testing.expect(standard.moduleByPathOrSpec("std:internal/settings") != null);
    try testing.expect(standard.moduleByPathOrSpec("std:internal/numbering").?.path == null);

    var project, const project_ok = try analyzeProject(allocator, "numbering.ss", uses_prelude);
    defer project.deinit();
    try testing.expectEqualStrings("numbering.ss", project.projectModule().spec);
    try testing.expect(project_ok);
}
