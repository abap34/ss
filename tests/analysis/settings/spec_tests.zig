//! Settings scopes: `Scope`, `current_scope()`, settings written through a
//! scope and the effective read of a page setting (page, then document,
//! then the declared default).
const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const testing = std.testing;

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try allocator.dupe(u8, text);
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "settings-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "settings-spec.ss", ".", &source, &syntax, &index);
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

/// The display contents of the text objects of each page, in page order,
/// pages separated by '/' and objects by '|'.
fn expectPages(text: []const u8, expected: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch |err| {
        printDiagnostics(&state);
        return err;
    };
    var contents = std.ArrayList(u8).empty;
    defer contents.deinit(testing.allocator);
    for (state.graph.page_order.items, 0..) |page, page_index| {
        if (page_index != 0) try contents.append(testing.allocator, '/');
        for (state.placementRootsOf(page), 0..) |root, index| {
            if (index != 0) try contents.append(testing.allocator, '|');
            try contents.appendSlice(testing.allocator, core.nodeDisplayContent(state.getNode(root).?));
        }
    }
    try testing.expectEqualStrings(expected, contents.items);
}

fn expectReported(text: []const u8, code: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch {};
    for (state.diagnostics.entries.items) |diagnostic| if (std.mem.eql(u8, diagnostic.code(), code)) return;
    std.debug.print("expected {s}\n", .{code});
    printDiagnostics(&state);
    return error.ExpectedDiagnosticMissing;
}

test "settings: a page reads its own setting, then the document's, then the default" {
    try expectPages(
        \\page first
        \\  text!(to_string(current_page().theme.text.size))
        \\end
        \\page second
        \\  theme(Theme {} with { text.size = 12 })
        \\  text!(to_string(current_page().theme.text.size))
        \\end
        \\document
        \\  theme(Theme {} with { text.size = 30 })
        \\end
    , "30/12");
    try expectPages(
        \\page only
        \\  text!(to_string(current_page().theme.text.size) ++ " " ++ to_string(current_document().theme.text.size))
        \\end
    , "24 24");
}

test "settings: setters write the scope of the block that calls them" {
    try expectPages(
        \\fn notes_for(label: String) -> Void
        \\  speaker_notes(label)
        \\end
        \\document
        \\  notes_for("deck")
        \\  hflow(HorizontalFlow.center, 7)
        \\end
        \\page first
        \\  notes_for("first")
        \\  text!(current_page().speaker_notes ++ " " ++ current_document().speaker_notes)
        \\end
        \\page second
        \\  text!(current_page().speaker_notes ++ " " ++ to_string(current_page().horizontal_center_offset))
        \\end
    , "first deck/deck 7");
}

test "settings: a Scope target accepts pages and documents" {
    try expectPages(
        \\fn offset(target: Scope, value: Number) -> Void
        \\  target.vertical_center_offset = value
        \\end
        \\page first
        \\  offset(current_scope(), 3)
        \\  vflow(VerticalFlow.top, target = current_document())
        \\  speaker_notes("moved", target = first(pages()))
        \\end
        \\page second
        \\  text!(to_string(current_page().vertical_center_offset) ++ " " ++ current_document().speaker_notes)
        \\end
        \\page third
        \\  let s: Scope = current_scope()
        \\  s.vertical_center_offset = 5
        \\  text!(to_string(current_page().vertical_center_offset))
        \\end
    , "/0 /5");
}

test "settings: Scope is not a Page and current_scope has no page in document blocks" {
    try expectReported(
        \\page first
        \\  let p: Page = current_scope()
        \\end
    , "TypeMismatch");
    try expectReported(
        \\document
        \\  current_scope().missing = 1
        \\end
    , "UnknownField");
    try expectReported(
        \\document
        \\  define_theme!(Theme {})
        \\end
    , "UnknownFunction");
}

test "settings: repeated setters apply in source order and a patch updates the value so far" {
    try expectPages(
        \\page first
        \\  text!(to_string(current_page().theme.text.size) ++ " " ++ current_page().speaker_notes)
        \\  theme(with { text.size = 30 })
        \\  theme(with { text.size = current_page().theme.text.size + 2 })
        \\  speaker_notes("one")
        \\  speaker_notes("two")
        \\end
        \\page second
        \\  text!(to_string(current_page().theme.text.size))
        \\end
        \\page third
        \\  theme(with { text.line_height = 40 })
        \\  text!(to_string(current_page().theme.text.size) ++ " " ++ to_string(current_page().theme.text.line_height ?? 0))
        \\end
        \\document
        \\  theme(Theme {} with { text.size = 20 })
        \\  theme(with { text.size = current_document().theme.text.size + 1 })
        \\end
    , "32 two/21/21 40");
}

test "settings: margin patches the margins so far, and background and overflow replace their values" {
    try expectPages(
        \\page first
        \\  margin(with { left = 10 })
        \\  margin(with { right = current_page().margin.left + 10 })
        \\  overflow(OverflowPolicy.error)
        \\  let m = current_page().margin
        \\  text!(to_string(m.left) ++ " " ++ to_string(m.right) ++ " " ++ to_string(m.top) ++ " " ++ to_string(m.bottom))
        \\  if current_page().overflow == OverflowPolicy.error
        \\    text!("error")
        \\  end
        \\end
        \\page second
        \\  let m = current_page().margin
        \\  text!(to_string(m.left) ++ " " ++ to_string(m.top))
        \\  if current_page().background.color == c"#102030"
        \\    text!("document background")
        \\  end
        \\end
        \\document
        \\  margin(with { top = 5 })
        \\  background(solid_fill(c"#102030"))
        \\end
    , "10 20 5 60|error/80 5|document background");
}

/// The non-display unit whose statement is `source`.
fn unitIndex(graph: anytype, source: []const u8) !usize {
    for (graph.units.items, 0..) |unit, index| {
        const text = std.mem.trim(u8, unit.source[unit.span.start..unit.span.end], " \t\r\n");
        if (unit.kind != .display and std.mem.eql(u8, text, source)) return index;
    }
    return error.MissingUnit;
}

fn hasEdge(graph: anytype, from: usize, to: usize) bool {
    for (graph.edges.items) |edge| if (edge.from == from and edge.to == to) return true;
    return false;
}

test "settings: writes follow source order and an update reads only earlier writes" {
    var state = try document(
        \\page first
        \\  text!(to_string(current_page().theme.text.size))
        \\  theme(with { text.size = 30 })
        \\  theme(with { text.size = 31 })
        \\end
        \\document
        \\  theme(with { text.size = 20 })
        \\end
    );
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &state, .evaluation)) orelse return error.AnalysisFailed;
    defer graph.deinit();
    const reader = try unitIndex(&graph, "text!(to_string(current_page().theme.text.size))");
    const first = try unitIndex(&graph, "theme(with { text.size = 30 })");
    const second = try unitIndex(&graph, "theme(with { text.size = 31 })");
    const document_write = try unitIndex(&graph, "theme(with { text.size = 20 })");
    // The later write applies after the earlier one and never before it.
    try testing.expect(hasEdge(&graph, first, second));
    try testing.expect(!hasEdge(&graph, second, first));
    // The first page write updates the document's theme, though the
    // document block comes later in the source.
    try testing.expect(hasEdge(&graph, document_write, first));
    // The second reads the page's theme that the first defined.
    try testing.expect(!hasEdge(&graph, document_write, second));
    // A reader that does not write reads the final value.
    try testing.expect(hasEdge(&graph, second, reader));
    try testing.expect(!hasEdge(&graph, reader, first));
}
