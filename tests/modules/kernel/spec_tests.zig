const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const kernel = compiler.language.kernel;
const registry = compiler.language.registry;
const testing = std.testing;

const Options = struct {
    /// The code of an expected error diagnostic.
    diagnostic: ?[]const u8 = null,
    /// Text the expected diagnostic's message contains.
    message: ?[]const u8 = null,
    verify: ?*const fn (*core.DocumentState) anyerror!void = null,
};

/// Builds `main.ss` with a library module `lib.ss` beside it.
fn exercise(source: []const u8, library: []const u8, options: Options) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try std.fs.path.join(allocator, &.{ root, "main.ss" });
    var overlay = compiler.module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    try overlay.put(try std.fs.path.join(allocator, &.{ root, "lib.ss" }), library);
    var source_buf = try allocator.dupe(u8, source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, root, syntax, .{ .overlay = &overlay });
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, root, &source_buf, &syntax, &modules, .{});
    defer state.deinit();
    if (options.diagnostic) |expected| {
        try testing.expectError(error.DiagnosticsFailed, compiler.analysis.analyzeDocumentState(allocator, &state));
        for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data != .user_report or !std.mem.eql(u8, diagnostic.code(), expected)) continue;
            if (options.message) |text| if (std.mem.indexOf(u8, diagnostic.data.user_report.message, text) == null) continue;
            return;
        }
        for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data == .user_report) std.debug.print("{s}\n", .{diagnostic.data.user_report.message});
        }
        return error.ExpectedDiagnostic;
    }
    errdefer for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data == .user_report) std.debug.print("{f}: {s}\n", .{ diagnostic.origin orelse core.SourceOrigin{}, diagnostic.data.user_report.message });
    };
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    if (options.verify) |verify| try verify(&state);
}

fn expectText(state: *core.DocumentState, expected: []const u8) !void {
    for (state.graph.nodes.items) |*node| {
        if (std.mem.eql(u8, core.nodeDisplayContent(node), expected)) return;
    }
    return error.ExpectedText;
}

test "kernel source is generated from the primitive registry" {
    var expected = std.ArrayList(u8).empty;
    defer expected.deinit(testing.allocator);
    try kernel.writeSource(testing.allocator, &expected);
    const actual = try std.Io.Dir.cwd().readFileAlloc(testing.io, "stdlib/internal/kernel.ss", testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(actual);
    testing.expectEqualStrings(expected.items, actual) catch |err| {
        std.debug.print("stdlib/internal/kernel.ss is out of date; run `zig build kernel-source`\n", .{});
        return err;
    };
    for (registry.primitiveDescriptors()) |descriptor| {
        try testing.expect(kernel.declarationSpan(actual, descriptor.name) != null);
    }
}

test "each public primitive is re-exported under its kernel name by one public module" {
    for (registry.primitiveDescriptors()) |descriptor| {
        if (!kernel.isPublic(descriptor.op)) continue;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const spec = kernel.facade(descriptor.op) orelse "std:prelude";
        const source = try std.fmt.allocPrint(arena.allocator(), "import {s} as {{ {s} }}\n", .{ spec, descriptor.name });
        try exercise(source, "", .{});
    }
}

test "the prelude re-exports the common primitives and std:string the text operations" {
    try exercise(
        \\page main
        \\  let total = count(pages())
        \\  text!(to_string(max(total, min(3, 4))) ++ "/" ++ to_string(page_count()))
        \\end
    , "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            try expectText(state, "3/1");
        }
    }.verify });
    try exercise(
        \\page main
        \\  text!(replace("a-b", "-", "+"))
        \\end
    , "", .{ .diagnostic = "UnknownFunction", .message = "import std:string as { replace }" });
    try exercise(
        \\import std:string as { replace, contains }
        \\page main
        \\  let found: Bool = contains("a-b", "-")
        \\  text!(replace("a-b", "-", "+"))
        \\end
    , "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            try expectText(state, "a+b");
        }
    }.verify });
}

test "place_on! is internal to std:layout, which wraps it as place!" {
    try exercise(
        \\page main
        \\  place_on!(current_page(), text("x"))
        \\end
    , "", .{ .diagnostic = "UnknownFunction", .message = "place!(value, target = page)" });
    try exercise("import std:layout as { place_on! }\n", "", .{ .diagnostic = "UnknownImportedName" });
    try exercise(
        \\document
        \\  let target = new_page("extra")
        \\  place!(text("placed"), target = target)
        \\end
    , "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            try expectText(state, "placed");
        }
    }.verify });
}

test "local declarations shadow primitives the prelude provides" {
    try exercise(
        \\fn count(items: Selection<Page>) -> Number = 41
        \\page main
        \\  text!(to_string(count(pages()) + 1))
        \\end
    , "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            try expectText(state, "42");
        }
    }.verify });
}

test "elaborated syntax reaches primitives regardless of user bindings" {
    try exercise(
        \\fn current_page() -> Number = 1
        \\fn/! label(title: String) -> Text = text(title)
        \\page main
        \\  label!("hygienic")
        \\end
    , "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            try expectText(state, "hygienic");
        }
    }.verify });
}

test "open imports of public modules agree on the primitives they re-export" {
    try exercise(
        \\import std:query as *
        \\import lib as *
        \\page main
        \\  text!(to_string(count(pages())))
        \\end
    , "import std:query as { count }\n", .{});
    try exercise(
        \\import std:query as *
        \\import lib as *
        \\page main
        \\  text!(to_string(count(pages())))
        \\end
    , "fn count(items: Selection<Page>) -> Number = 0\n", .{ .diagnostic = "AmbiguousName" });
}
