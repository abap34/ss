const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const Type = compiler.language.Type;
const testing = std.testing;

fn document(allocator: std.mem.Allocator, source: []const u8) !core.DocumentState {
    var text = try allocator.dupe(u8, source);
    defer allocator.free(text);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, text, "binding-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    var state = try compiler.analysis.buildDocumentState(allocator, "binding-spec.ss", ".", &text, &syntax, &index);
    errdefer state.deinit();
    try compiler.analysis.definitions.indexDefinitions(&state);
    return state;
}

fn expectType(state: *const core.DocumentState, name: []const u8, scope: []const u8, expected: compiler.language.Type) !void {
    for (state.source_map.definitions.items) |definition| {
        if (definition.kind != .variable or !std.mem.eql(u8, definition.name, name)) continue;
        if (!std.mem.eql(u8, definition.scope_name orelse "", scope)) continue;
        const info = state.bindingTypeAt(definition.module_id, definition.span_start) orelse return error.MissingBindingType;
        try testing.expect(compiler.language.Type.eql(expected, info.ty));
        return;
    }
    return error.MissingBindingDefinition;
}

test "binding types: repeated names preserve function page and branch scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try document(allocator,
        \\fn count(value: Number) -> Number
        \\  let local = value
        \\  return local
        \\end
        \\fn label(value: String) -> String
        \\  let local = value
        \\  return local
        \\end
        \\page first
        \\  let local = count(1)
        \\  if true
        \\    let nested = label("a")
        \\  end
        \\end
        \\page second
        \\  let local = label("b")
        \\end
    );
    defer state.deinit();
    try compiler.analysis.analyzeDocumentState(allocator, &state);
    try expectType(&state, "value", "count", Type.number);
    try expectType(&state, "local", "count", Type.number);
    try expectType(&state, "value", "label", Type.string);
    try expectType(&state, "local", "label", Type.string);
    try expectType(&state, "local", "first", Type.number);
    try expectType(&state, "nested", "first", Type.string);
    try expectType(&state, "local", "second", Type.string);
}

test "binding types: body diagnostics preserve checked facts from other scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try document(allocator,
        \\fn broken() -> Number = "invalid"
        \\fn useful(value: String) -> String = value
        \\page first
        \\  let local = useful("body")
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.DiagnosticsFailed, compiler.analysis.analyzeDocumentState(allocator, &state));
    try expectType(&state, "value", "useful", Type.string);
    try expectType(&state, "local", "first", Type.string);
}

test "binding types: snapshots use checked facts without reinferring expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try document(allocator, "page first\n  let amount = 2\nend\n");
    defer state.deinit();
    try compiler.analysis.analyzeDocumentState(allocator, &state);

    // A snapshot consumes the recorded judgment. Changing the expression after
    // checking makes any accidental second inference observably different.
    const expression = &state.projectModuleMutable().syntax.pages.items[0].statements.items[0].kind.let_binding.expr;
    expression.* = .{ .boolean = true };
    var snapshot = try compiler.lsp_snapshot.AnalysisSnapshot.fromDocumentState(
        allocator,
        &state,
        state.declaration_index,
        compiler.analysis.diagnostics.DiagnosticBag.init(allocator),
        null,
        .{},
    );
    defer snapshot.deinit();
    for (snapshot.variable_bindings) |binding| {
        if (!std.mem.eql(u8, binding.name, "amount")) continue;
        try testing.expectEqual(.number, binding.value_type.kind);
        try testing.expectEqualStrings("Number", binding.type_label);
        return;
    }
    return error.MissingBindingType;
}

test "binding types: same source offsets in imported modules remain distinct" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var sources = compiler.lsp_snapshot.SourceSet.init(allocator, testing.io);
    defer sources.deinit();
    try sources.put("binding-spec.ss", "import ./a as a\nimport ./b as b\npage main\nend\n");
    try sources.put("a.ss", "fn identity() -> Number\n  let shared = 1\n  return shared\nend\n");
    try sources.put("b.ss", "fn identity() -> String\n  let shared = \"a\"\n  return shared\nend\n");
    var snapshot = try compiler.lsp_snapshot.build(allocator, &sources, "binding-spec.ss", ".", .{});
    defer snapshot.deinit();
    errdefer for (snapshot.diagnostics.items.items) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.code, diagnostic.message });
    try testing.expect(!snapshot.diagnostics.hasErrors());
    var number_module: ?core.SourceModuleId = null;
    var string_module: ?core.SourceModuleId = null;
    var first_offset: ?usize = null;
    for (snapshot.variable_bindings) |binding| {
        if (!std.mem.eql(u8, binding.name, "shared")) continue;
        if (first_offset) |offset| try testing.expectEqual(offset, binding.span_start) else first_offset = binding.span_start;
        switch (binding.value_type.kind) {
            .number => number_module = binding.module_id,
            .string => string_module = binding.module_id,
            else => return error.UnexpectedBindingType,
        }
    }
    try testing.expect(number_module != null);
    try testing.expect(string_module != null);
    try testing.expect(number_module.? != string_module.?);
}

/// Checks and evaluates a source; the diagnostic codes, or the contents of
/// the first page's text objects separated by '|'.
fn evaluateContents(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var state = try document(allocator, source);
    defer state.deinit();
    var out = std.ArrayList(u8).empty;
    const evaluated = blk: {
        var graph = (compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation) catch break :blk false) orelse break :blk false;
        defer graph.deinit();
        compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io }) catch break :blk false;
        break :blk true;
    };
    if (!evaluated) {
        for (state.diagnostics.entries.items, 0..) |diagnostic, index| {
            if (index != 0) try out.append(allocator, '|');
            try out.appendSlice(allocator, diagnostic.code());
        }
        return out.toOwnedSlice(allocator);
    }
    for (state.placementRootsOf(state.graph.page_order.items[0]), 0..) |root, index| {
        if (index != 0) try out.append(allocator, '|');
        try out.appendSlice(allocator, core.nodeDisplayContent(state.getNode(root).?));
    }
    return out.toOwnedSlice(allocator);
}

test "discard bindings: let _ = e checks and evaluates e and only skips the binding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The initializer runs for its placements and settings writes, which the
    // schedule orders before readers, and `_` may be repeated.
    try testing.expectEqualStrings("33|kept", try evaluateContents(allocator,
        \\fn resize() -> Number
        \\  theme(with { text.size = 33 })
        \\  return 1
        \\end
        \\page main
        \\  text!(to_string(current_page().theme.text.size))
        \\  let _ = text!("kept")
        \\  let _ = resize()
        \\end
    ));
    // The initializer and an annotation are still checked.
    try testing.expectEqualStrings("TypeMismatch", try evaluateContents(allocator, "page main\n  let _ = 1 + \"a\"\nend\n"));
    try testing.expectEqualStrings("TypeMismatch", try evaluateContents(allocator, "page main\n  let _: Number = \"a\"\nend\n"));
    // An annotation still gives a base-less patch its type.
    try testing.expectEqualStrings("", try evaluateContents(allocator, "page main\n  let _: Patch<Theme> = with { text.size = 3 }\nend\n"));
    // No name is bound.
    try testing.expectEqualStrings("UnknownIdentifier", try evaluateContents(allocator, "page main\n  let _ = 1\n  let x = _\nend\n"));
}
