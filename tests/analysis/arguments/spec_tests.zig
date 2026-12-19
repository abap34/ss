const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const arguments = compiler.language.arguments;
const testing = std.testing;

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try allocator.dupe(u8, text);
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "arguments-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "arguments-spec.ss", ".", &source, &syntax, &index);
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

/// Evaluates a document and expects the display contents of its objects,
/// joined with '|' in creation order.
fn expectContents(text: []const u8, expected: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch |err| {
        printDiagnostics(&state);
        return err;
    };
    var contents = std.ArrayList(u8).empty;
    defer contents.deinit(testing.allocator);
    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const content = core.nodeDisplayContent(&node);
        if (content.len == 0) continue;
        if (contents.items.len != 0) try contents.append(testing.allocator, '|');
        try contents.appendSlice(testing.allocator, content);
    }
    try testing.expectEqualStrings(expected, contents.items);
}

fn expectReported(text: []const u8, code: []const u8, fragment: []const u8, located: ?[]const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch {};
    for (state.diagnostics.entries.items) |diagnostic| switch (diagnostic.data) {
        .report => |report| {
            if (!std.mem.eql(u8, @tagName(report.code), code) or std.mem.indexOf(u8, report.message, fragment) == null) continue;
            if (located) |expected_text| {
                const span = diagnostic.origin.?.span.?;
                try testing.expectEqualStrings(expected_text, text[span.start..span.end]);
            }
            return;
        },
        else => {},
    };
    std.debug.print("expected {s} containing '{s}'\n", .{ code, fragment });
    printDiagnostics(&state);
    return error.ExpectedDiagnosticMissing;
}

test "named arguments: user functions bind names and skip defaulted parameters" {
    try expectContents(
        \\fn label(prefix: String, body: String = "b", suffix: String = body ++ "s") -> String = prefix ++ body ++ suffix
        \\page main
        \\  text!(label("p", suffix = "!"))
        \\  text!(label(suffix = "x", prefix = "q", body = "y"))
        \\  text!(label("r", body = "z"))
        \\end
    , "pb!|qyx|rzzs");
}

test "named arguments: generic, paired and standard library functions accept names" {
    try expectContents(
        \\fn first_of<T>(value: T, fallback: T) -> T = value
        \\fn/! tagged(content: String, tag: String = "-") -> Text = text(tag ++ content)
        \\page main
        \\  text!(to_string(first_of(fallback = 2, value = 1)))
        \\  tagged!(tag = "#", content = "a")
        \\  text!(content = "plain")
        \\end
    , "1|#a|plain");
}

test "named arguments: kernel primitives read named arguments by parameter" {
    try expectContents(
        \\import std:string as string
        \\page first
        \\  text!(string::replace(replacement = "b", pattern = "a", text = "aaa"))
        \\  text!(join(separator = "-", format = (p: Page) |-> to_string(page_index(p)), items = pages()))
        \\  text!(to_string(fold(initial = 10, items = pages(), step = (total: Number, p: Page) |-> total + page_index(p))))
        \\  let found = is_empty(items = select<Text>(scope = page))
        \\end
        \\page second
        \\end
    , "bbb|1-2|13");
}

test "named arguments: arguments run in source order before defaults" {
    try expectContents(
        \\fn pair!(first: Placed<Text>, second: Placed<Text>, last: Text = text("default")) -> Void
        \\  place!(last)
        \\end
        \\page main
        \\  pair!(second = text!("written first"), first = text!("written second"))
        \\  let shown = place!(target = page, value = text("value"))
        \\end
    , "written first|written second|default|value");
}

test "named arguments: binding failures are reported at the argument" {
    const functions =
        \\fn label(prefix: String, body: String = "b") -> String = prefix ++ body
        \\
    ;
    try expectReported(functions ++ "page main\n  text!(label(\"p\", bdy = \"x\"))\nend\n", "UnknownArgument", "'label' has no parameter named 'bdy'; did you mean 'body'?", "bdy = \"x\"");
    try expectReported(functions ++ "page main\n  text!(label(\"p\", prefix = \"q\"))\nend\n", "DuplicateArgument", "parameter 'prefix' of 'label' is already given by argument 1", "prefix = \"q\"");
    try expectReported(functions ++ "page main\n  text!(label(body = \"x\"))\nend\n", "MissingArgument", "missing argument for parameter 'prefix' of 'label'", "label");
    try expectReported(functions ++ "page main\n  text!(label(\"a\", \"b\", \"c\"))\nend\n", "TooManyArguments", "'label' takes at most 2 arguments, got 3", "\"c\"");
    try expectReported("page main\n  text!(to_string(1, 2))\nend\n", "TooManyArguments", "'to_string' takes 1 argument, got 2", "2");
    try expectReported("page main\n  text!(to_string(number = 1))\nend\n", "UnknownArgument", "'to_string' has no parameter named 'number'", null);
    try expectReported("import std:graphics using { path }\npage main\n  let shape = path(commands = 1)\nend\n", "VariadicArgumentByName", "'path' takes its 'commands' arguments by position only", "commands = 1");
    try expectReported(
        \\fn apply(f: (Number) -> Number) -> Number = f(value = 1)
        \\page main
        \\end
    , "NamedArgumentRequiresDeclaration", "a function value has no parameter names", "value = 1");
    try expectReported(
        \\page main
        \\  let n = ((x: Number) |-> x)(x = 1)
        \\end
    , "NamedArgumentRequiresDeclaration", "pass 'x' by position", null);
}

test "named arguments: the checker records parameter sources once" {
    var state = try document(
        \\fn label(prefix: String, body: String = "b", suffix: String = "s") -> String = prefix ++ body ++ suffix
        \\page main
        \\  text!(label(suffix = "!", prefix = "p"))
        \\  text!(label("positional"))
        \\end
    );
    defer state.deinit();
    try analyzeAndEvaluate(&state);
    var found = false;
    var maps = state.argument_maps.valueIterator();
    while (maps.next()) |sources| {
        if (sources.len != 3) continue;
        if (sources.*[0] != .argument or sources.*[0].argument != 1) continue;
        try testing.expect(sources.*[1] == .default);
        try testing.expectEqual(@as(u16, 0), sources.*[2].argument);
        found = true;
    }
    try testing.expect(found);
}

test "named arguments: binding rules" {
    const parameters = [_]arguments.Parameter{ .{ .name = "width" }, .{ .name = "height", .has_default = true }, .{ .name = "style", .has_default = true } };
    var names = compiler.ast.ArgumentNames{};
    defer names.entries.deinit(testing.allocator);
    try names.entries.appendSlice(testing.allocator, &.{ null, .{ .name = "style", .span = .{ .start = 0, .end = 0 } } });
    const bound = try arguments.bind(testing.allocator, &parameters, false, names, 2);
    defer testing.allocator.free(bound.sources);
    try testing.expectEqual(@as(u16, 0), bound.sources[0].argument);
    try testing.expect(bound.sources[1] == .default);
    try testing.expectEqual(@as(u16, 1), bound.sources[2].argument);
    try testing.expectEqual(@as(?usize, 2), arguments.parameterOf(bound.sources, 1));
    try testing.expectEqual(@as(?usize, 1), arguments.argumentFor(bound.sources, 2, 2));
    try testing.expectEqual(@as(?usize, null), arguments.argumentFor(bound.sources, 1, 2));
    try testing.expectEqual(@as(?usize, 1), arguments.argumentFor(null, 1, 2));
    try testing.expectEqualStrings("height", arguments.suggest(&parameters, "heigth").?);
    try testing.expect(arguments.suggest(&parameters, "color") == null);
}
