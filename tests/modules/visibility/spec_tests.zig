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
    const path = try std.fs.path.join(allocator, &.{ root, main_path });
    var overlay = compiler.module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    for (files) |file| try overlay.put(try std.fs.path.join(allocator, &.{ root, file.path }), file.source);
    var source_buf = try allocator.dupe(u8, main);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, root, syntax, .{ .overlay = &overlay });
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, root, &source_buf, &syntax, &modules, .{});
    defer state.deinit();
    const want = expected orelse {
        errdefer for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data == .user_report) std.debug.print("{f}: {s}\n", .{ diagnostic.origin orelse core.SourceOrigin{}, diagnostic.data.user_report.message });
        };
        try compiler.analysis.analyzeDocumentState(allocator, &state);
        return;
    };
    try testing.expectError(error.DiagnosticsFailed, compiler.analysis.analyzeDocumentState(allocator, &state));
    var found: usize = 0;
    for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data != .user_report or !std.mem.eql(u8, diagnostic.code(), "InternalModuleImport")) continue;
        found += 1;
        try testing.expect(std.mem.indexOf(u8, diagnostic.data.user_report.message, want.message) != null);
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
            if (diagnostic.data == .user_report) std.debug.print("{s}: {s}\n", .{ diagnostic.code(), diagnostic.data.user_report.message });
        }
        return error.ExpectedOneDiagnostic;
    }
}

test "a project cannot import internal standard modules" {
    try exercise(
        \\import std:internal/kernel as { replace }
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "import std:string as { replace } instead" });
    try exercise(
        \\import std:internal/kernel as { max }
        \\page main
        \\end
    , &.{}, .{ .file = "main.ss", .message = "'max' is available without an import" });
    try exercise(
        \\import std:internal/kernel as { place_on! }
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
        \\import lib as *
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

test "standard-library sources opened directly belong to the standard library" {
    try exerciseAt("stdlib/document.ss",
        \\import std:internal/settings
        \\page main
        \\end
    , &.{}, null);
    try exerciseAt("project/document.ss",
        \\import std:internal/settings
        \\page main
        \\end
    , &.{}, .{ .file = "project/document.ss", .message = "is internal to the standard library" });
}
