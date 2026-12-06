//! Patches: base-less `with { … }` literals checked against an expected
//! `Patch<T>`, `T ≤ Patch<T>`, application and composition with `with`, and
//! the effects the abstract interpreter tracks through patched values.
const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const testing = std.testing;

const declarations =
    \\type Font { family: String = "Sans" weight: Number = 400 }
    \\type Style { font: Font = Font {} size: Number = 20 }
    \\fn describe(s: Style) -> String = s.font.family ++ " " ++ to_string(s.font.weight) ++ " " ++ to_string(s.size)
    \\
;

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try std.mem.concat(allocator, u8, &.{ declarations, text });
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "patch-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "patch-spec.ss", ".", &source, &syntax, &index);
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
    evaluate(&state) catch |err| {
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

fn evaluate(state: *core.DocumentState) !void {
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, state, .evaluation)) orelse return error.AnalysisFailed;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(state, &graph, .{ .io = testing.io });
}

fn expectReported(text: []const u8, code: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    evaluate(&state) catch {};
    for (state.diagnostics.entries.items) |diagnostic| if (std.mem.eql(u8, diagnostic.code(), code)) return;
    std.debug.print("expected {s} for:\n{s}\n", .{ code, text });
    printDiagnostics(&state);
    return error.ExpectedDiagnosticMissing;
}

test "patches: a base-less with takes its type from each checking position" {
    try expectPages(
        \\type Card { style: Patch<Style> = with { size = 11 } }
        \\fn applied(p: Patch<Style> = with { size = 12 }) -> String = describe(Style {} with p)
        \\fn made() -> Patch<Style> = with { size = 13 }
        \\fn built() -> Patch<Style>
        \\  return with { size = 17 }
        \\end
        \\const constant: Patch<Style> = with { font.family = "Serif" }
        \\page main
        \\  let annotated: Patch<Style> = with { size = 14 }
        \\  text!(describe(Style {} with annotated))
        \\  text!(applied(with { font.weight = 700 }))
        \\  text!(applied())
        \\  text!(describe(Style {} with Card {}.style))
        \\  text!(describe(Style {} with Card { style = with { size = 15 } }.style))
        \\  text!(describe(Style {} with made() with built()))
        \\  text!(describe(Style {} with constant))
        \\  let optional: Patch<Style>? = none
        \\  text!(describe(Style {} with (optional ?? with { size = 16 })))
        \\  text!(describe(Style {} with { font with { family = "Mono" } }))
        \\end
    , "Sans 400 14|Sans 700 20|Sans 400 12|Sans 400 11|Sans 400 15|Sans 400 17|Serif 400 20|Sans 400 16|Mono 400 20");
}

test "patches: a whole value is a patch, and with applies and composes left to right" {
    try expectPages(
        \\page main
        \\  let p: Patch<Style> = with { size = 30 }
        \\  let q: Patch<Style> = p with { font.weight = 700 }
        \\  let whole: Patch<Style> = Style { size = 5 }
        \\  text!(describe(Style {} with q))
        \\  text!(describe(Style { size = 1 } with whole))
        \\  text!(describe(Style {} with p with { size = 31 } with with { font.family = "Serif" }))
        \\  text!(describe(Style {} with whole with p))
        \\  text!(describe(Style {} with { font = Font { family = "Mono" } } with { font.weight = 300 }))
        \\  text!(describe(Style {} with q with Style {}))
        \\end
    , "Sans 700 30|Sans 400 5|Serif 400 31|Sans 400 30|Mono 300 20|Sans 400 20");
}

test "patches: static semantics reject patches without a record type or used as values" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "page main\n  let p = with { size = 1 }\nend\n", "PatchTypeRequired" },
        .{ "page main\n  let n: Number = with {}\nend\n", "TypeMismatch" },
        .{ "page main\n  text!(with {})\nend\n", "TypeMismatch" },
        .{ "page main\n  let p: Patch<Number> = 1\nend\n", "InvalidPatchType" },
        .{ "fn f(p: Patch<Style?>) -> Number = 1\npage main\nend\n", "InvalidPatchType" },
        .{ "page main\n  let p: Patch<Style> = with {}\n  let s = p.size\nend\n", "InvalidProperty" },
        .{ "page main\n  let p: Patch<Style> = with {}\n  let b = p == p\nend\n", "TypeMismatch" },
        .{ "page main\n  let o: Style? = none\n  let s = o with { size = 1 }\nend\n", "InvalidValueUpdate" },
        .{ "page main\n  let p: Patch<Style> = with { missing = 1 }\nend\n", "UnknownField" },
        .{ "page main\n  let p: Patch<Style> = with { size.x = 1 }\nend\n", "InvalidValueUpdatePath" },
        .{ "page main\n  let p: Patch<Style> = with { size = \"a\" }\nend\n", "TypeMismatch" },
        .{ "page main\n  let p: Patch<Style> = with { font with 3 }\nend\n", "TypeMismatch" },
        .{ "page main\n  let p: Patch<Style> = with { size = 1, size = 2 }\nend\n", "OverlappingValueUpdate" },
        .{ "page main\n  let s = Style {} with Font {}\nend\n", "TypeMismatch" },
    };
    for (cases) |case| try expectReported(case[0], case[1]);
}

test "patches: effects of functions stored through a patch reach the schedule" {
    const source =
        \\type Hooks { run: () -> Number = () |-> 0 }
        \\fn setter() -> Number
        \\  theme(Theme {} with { text.size = 44 })
        \\  return 1
        \\end
        \\page main
        \\  text!(to_string(current_page().theme.text.size))
        \\  let hp: Patch<Hooks> = with { run = () |-> setter() }
        \\  let h = Hooks {} with hp
        \\  let _ = h.run()
        \\end
    ;
    try expectPages(source, "44");
    var state = try document(source);
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &state, .evaluation)) orelse return error.AnalysisFailed;
    defer graph.deinit();
    const reader = try unitIndex(&graph, "text!(to_string(current_page().theme.text.size))");
    const writer = try unitIndex(&graph, "let _ = h.run()");
    var found = false;
    for (graph.edges.items) |edge| found = found or (edge.from == writer and edge.to == reader);
    try testing.expect(found);
}

fn unitIndex(graph: anytype, source: []const u8) !usize {
    for (graph.units.items, 0..) |unit, index| {
        const text = std.mem.trim(u8, unit.source[unit.span.start..unit.span.end], " \t\r\n");
        if (unit.kind != .display and std.mem.eql(u8, text, source)) return index;
    }
    return error.MissingUnit;
}
