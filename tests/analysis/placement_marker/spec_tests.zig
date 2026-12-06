//! The placement marker: a function name ends in '!' exactly when the
//! function places objects itself, not only through callbacks it receives.
const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const testing = std.testing;

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try allocator.dupe(u8, text);
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "marker-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "marker-spec.ss", ".", &source, &syntax, &index);
}

fn analyzeAndEvaluate(state: *core.DocumentState) !void {
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, state, .evaluation)) orelse return error.AnalysisFailed;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(state, &graph, .{ .io = testing.io });
}

fn printDiagnostics(state: *const core.DocumentState) void {
    for (state.diagnostics.entries.items) |diagnostic| switch (diagnostic.data) {
        .report => |report| std.debug.print("{s}: {s}\n", .{ @tagName(report.code), report.message }),
        else => std.debug.print("{s}\n", .{diagnostic.code()}),
    };
}

fn expectAccepted(text: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch |err| {
        printDiagnostics(&state);
        return err;
    };
}

/// Expects a diagnostic `code` located at the source text `located`.
fn expectReported(text: []const u8, code: []const u8, located: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch {};
    for (state.diagnostics.entries.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.code(), code)) continue;
        const span = diagnostic.origin.?.span.?;
        try testing.expectEqualStrings(located, text[span.start..span.end]);
        return;
    }
    std.debug.print("expected {s}\n", .{code});
    printDiagnostics(&state);
    return error.ExpectedDiagnosticMissing;
}

test "placement marker: a name with '!' must place objects itself" {
    try expectReported("fn label!() -> String = \"x\"\n", "UnusedPlacementMarker", "label!");
    try expectReported("fn configure!() -> Void\n  speaker_notes(\"x\")\nend\n", "UnusedPlacementMarker", "configure!");
    // Applying a callback received as a parameter is the caller's effect.
    try expectReported("fn each!(f: () -> Void) -> Void\n  f()\nend\n", "UnusedPlacementMarker", "each!");
    try expectAccepted("fn each(f: () -> Placed<Text>) -> Void\n  let placed = f()\nend\npage main\n  each(() |-> text!(\"x\"))\nend\n");
}

test "placement marker: a placing function must end with '!'" {
    try expectReported("fn label() -> Placed<Text> = text!(\"x\")\n", "PlacementEffect", "label");
    // Closures created in the function place for it, also as callbacks.
    try expectReported("fn all() -> Void\n  let f = () |-> text!(\"x\")\n  f()\nend\n", "PlacementEffect", "all");
    try expectAccepted(
        \\fn all!() -> Void
        \\  foreach(pages(), (p: Page) |-> place!(text("x"), target = p))
        \\end
        \\fn twice!(f: () -> Placed<Text>) -> Void
        \\  f()
        \\  text!("own")
        \\end
        \\page main
        \\  all!()
        \\  twice!(() |-> text!("callback"))
        \\end
    );
}

test "placement marker: unknown function values may place" {
    try expectAccepted(
        \\type Action { run: () -> Void }
        \\fn run!(action: Action) -> Void
        \\  action.run()
        \\end
    );
}

test "placement marker: constants and defaults may not place" {
    try expectReported("const placed: Placed<Text> = place!(text(\"x\"), target = first(pages()))\n", "PlacementInConstant", "placed");
    try expectReported("fn f(x: Placed<Text> = text!(\"x\")) -> Number = 1\n", "PlacementInDefault", "x");
}

test "placement marker: paired functions place on an explicit page" {
    var state = try document(
        \\fn/! badge(label: String) -> Text = text(label)
        \\page first
        \\  badge!("A")
        \\end
        \\page second
        \\  badge!("B", target = first(pages()))
        \\  badge!("C")
        \\end
    );
    defer state.deinit();
    analyzeAndEvaluate(&state) catch |err| {
        printDiagnostics(&state);
        return err;
    };
    const pages = state.graph.page_order.items;
    try testing.expectEqual(@as(usize, 2), state.placementRootsOf(pages[0]).len);
    try testing.expectEqual(@as(usize, 1), state.placementRootsOf(pages[1]).len);
}
