const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const testing = std.testing;

const implementation =
    \\const suffix: String = "original"
    \\type Item { value: String = "original" }
    \\enum Choice { first second }
    \\type Card { content: String }
    \\fn display(self: Placed<Card>) -> Text = text(self.value.content)
    \\fn default_item() -> Item
    \\  return Item { value = suffix }
    \\end
    \\fn/! make(item: Item = default_item()) -> Card
    \\  return Card { content = item.value }
    \\end
    \\fn hidden() -> Number
    \\  return 99
    \\end
;
const facade = "import a using { make, make!, Item, Choice, Card, suffix }\n";

const Options = struct {
    diagnostic: ?[]const u8 = null,
    verify: ?*const fn (*core.DocumentState) anyerror!void = null,
};

fn exercise(source: []const u8, first: []const u8, second: []const u8, options: Options) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try std.fs.path.join(allocator, &.{ root, "main.ss" });
    var overlay = compiler.module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    try overlay.put(try std.fs.path.join(allocator, &.{ root, "a.ss" }), first);
    try overlay.put(try std.fs.path.join(allocator, &.{ root, "b.ss" }), second);
    var source_buf = try allocator.dupe(u8, source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, root, syntax, .{ .overlay = &overlay });
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, root, &source_buf, &syntax, &modules, .{});
    defer state.deinit();
    errdefer for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data == .report) std.debug.print("{f}: {s}\n", .{ diagnostic.origin orelse core.SourceOrigin{}, diagnostic.data.report.message });
    };
    if (options.diagnostic) |expected| {
        try testing.expectError(error.DiagnosticsFailed, compiler.analysis.analyzeDocumentState(allocator, &state));
        for (state.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.data == .report and std.mem.eql(u8, diagnostic.code(), std.mem.trimEnd(u8, expected, ":"))) return;
        }
        return error.ExpectedDiagnostic;
    }
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    if (options.verify) |verify| try verify(&state);
}

fn verifyOriginalDeclarations(state: *core.DocumentState) !void {
    const sema = compiler.semantic_env.SemanticEnv.init(state, state.declaration_index, &state.functions);
    const direct = sema.resolvedFunction(.{ .qualifier = "a", .name = "make" }) orelse return error.MissingFunction;
    const reexported = sema.resolvedFunction(.{ .qualifier = "b", .name = "make" }) orelse return error.MissingFunction;
    const selected = sema.resolvedFunction(.bare("make")) orelse return error.MissingFunction;
    try testing.expectEqual(direct.module_id, reexported.module_id);
    try testing.expectEqual(direct.module_id, selected.module_id);
    try testing.expect(direct.decl.params.items.ptr == reexported.decl.params.items.ptr);
    try testing.expect(direct.decl.statements.items.ptr == selected.decl.statements.items.ptr);
    const placed = sema.resolvedFunction(.bare("make!")) orelse return error.MissingFunction;
    try testing.expectEqual(direct.module_id, placed.module_id);
    const original_type = sema.resolveTypeNameInContext(0, "a::Item") orelse return error.MissingType;
    const exported_type = sema.resolveTypeNameInContext(0, "b::Item") orelse return error.MissingType;
    try testing.expectEqual(original_type.nominal_module_id, exported_type.nominal_module_id);
    const original_card = sema.resolveTypeNameInContext(0, "a::Card") orelse return error.MissingType;
    const exported_card = sema.resolveTypeNameInContext(0, "b::Card") orelse return error.MissingType;
    try testing.expect(compiler.language.Type.eql(original_card, exported_card));
    const display = sema.displayForType(exported_card) orelse return error.MissingDisplay;
    try testing.expectEqual(direct.module_id, display.module_id);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 3), roots.len);
    for (roots) |root| {
        const node = state.getNode(root).?;
        try testing.expect(compiler.language.Type.eql(original_card, node.placement.?.value.record.ty));
        const children = state.childrenOf(root).?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("original", core.nodeDisplayContent(state.getNode(children[0]).?));
    }
}

test "selected imports preserve declarations, default environments and placement pairs" {
    try exercise(
        \\import a as a
        \\import b as b
        \\import b using { make, make!, Item, Choice, Card, suffix }
        \\const suffix: String = "caller"
        \\fn default_item() -> String
        \\  return "caller"
        \\end
        \\page main
        \\  let item: a::Item = Item {}
        \\  let choice: a::Choice = Choice.first
        \\  let card: Card = make()
        \\  make!()
        \\  b::make!()
        \\  a::make!()
        \\end
    , implementation, facade, .{ .verify = verifyOriginalDeclarations });
}

test "selected imports reject missing names even without a use" {
    try exercise("import b using { hidden }\n", implementation, facade, .{ .diagnostic = "UnknownImportedName:" });
    try exercise("import a using { missing }\n", implementation, "", .{ .diagnostic = "UnknownImportedName:" });
}

test "selected imports do not turn open imports or the implicit prelude into exports" {
    try exercise("import b using { make }\n", implementation, "import a using *\n", .{ .diagnostic = "UnknownImportedName:" });
    try exercise("import b using { text }\n", implementation, "", .{ .diagnostic = "UnknownImportedName:" });
}

test "selected imports expose only the selected placement variant" {
    try exercise(
        \\import b as b
        \\page main
        \\  b::make!()
        \\end
    , implementation, "import a using { make }\n", .{ .diagnostic = "UnknownFunction:" });
}

test "selected bindings precede open imports and local declarations precede both" {
    const first = "const value: String = \"selected\"\n";
    const second = "const value: Number = 12\n";
    inline for (.{ "import a using { value }\nimport b using *\n", "import b using *\nimport a using { value }\n" }) |imports| {
        try exercise(imports ++ "page main\n  let s: String = value\nend\n", first, second, .{});
        try exercise(imports ++ "const value: Bool = true\npage main\n  let b: Bool = value\nend\n", first, second, .{});
    }
}

test "the last selected import of a name wins without a diagnostic" {
    const first = "const value: String = \"first\"\n";
    const second = "const value: Number = 2\n";
    // The later selection decides the binding, whichever module it names.
    try exercise("import a using { value }\nimport b using { value }\npage main\n  let n: Number = value\nend\n", first, second, .{});
    try exercise("import b using { value }\nimport a using { value }\npage main\n  let s: String = value\nend\n", first, second, .{});
    try exercise("import a using { value }\nimport b using { value }\npage main\n  let s: String = value\nend\n", first, second, .{ .diagnostic = "TypeMismatch:" });
    // The module's own declaration precedes every selection.
    try exercise("import a using { value }\nimport b using { value }\nconst value: Bool = true\npage main\n  let b: Bool = value\nend\n", first, second, .{});
}

test "prelude exports use the canonical parameters without forwarding functions" {
    try exercise(
        \\import std:prelude as prelude
        \\page main
        \\  prelude::text!("custom")
        \\end
    , "", "", .{ .verify = struct {
        fn verify(state: *core.DocumentState) !void {
            const prelude = state.moduleByPathOrSpec("std:prelude") orelse return error.MissingPrelude;
            try testing.expectEqual(@as(usize, 0), prelude.syntax.functions.items.len);
            const sema = compiler.semantic_env.SemanticEnv.init(state, state.declaration_index, &state.functions);
            const function = sema.resolvedFunction(.{ .qualifier = "prelude", .name = "text!" }) orelse return error.MissingFunction;
            const generated = state.moduleByPathOrSpec("std:text") orelse return error.MissingModule;
            try testing.expectEqual(generated.id, function.module_id);
            const text_sema = sema.forModule(generated.id);
            const direct = text_sema.resolvedFunction(.bare("text!")) orelse return error.MissingFunction;
            try testing.expect(direct.key.eql(function.key));
            try testing.expect(direct.decl.params.items.ptr == function.decl.params.items.ptr);
            try testing.expect(direct.decl.statements.items.ptr == function.decl.statements.items.ptr);
            try testing.expectEqual(@as(usize, 5), function.decl.params.items.len);
            for (function.decl.params.items, [_][]const u8{ "content", "style", "markup", "latex_config", "target" }) |parameter, name| {
                try testing.expectEqualStrings(name, parameter.name);
            }
            var found_custom = false;
            for (state.graph.nodes.items) |*node| {
                if (std.mem.eql(u8, core.nodeDisplayContent(node), "custom")) found_custom = true;
            }
            try testing.expect(found_custom);
        }
    }.verify });
}

test "open imports do not re-export what their module imports openly" {
    const first = "const value: String = \"first\"\n";
    try exercise("import b using *\npage main\n  let s: String = value\nend\n", first, "import a using *\n", .{ .diagnostic = "UnknownIdentifier:" });
    try exercise("import b as b\npage main\n  let s: String = b::value\nend\n", first, "import a using *\n", .{ .diagnostic = "UnknownIdentifier:" });
    // A selection re-exports the declaration through either access.
    try exercise("import b using *\nimport b as b\npage main\n  let s: String = value ++ b::value\nend\n", first, "import a using { value }\n", .{});
}

test "open imports that provide different declarations of a name are ambiguous at the use" {
    const first = "const value: String = \"first\"\n";
    try exercise("import a using *\nimport b using *\npage main\n  let s: String = value\nend\n", first, "const value: String = \"second\"\n", .{ .diagnostic = "AmbiguousName:" });
    try exercise("import a using *\nimport b using *\npage main\n  let s: String = value\nend\n", first, "fn value() -> String = \"second\"\n", .{ .diagnostic = "AmbiguousName:" });
    try exercise("import a using *\nimport b using *\nimport a as a\npage main\n  let s: a::Item = Item {}\nend\n", "type Item { value: String = \"a\" }\n", "type Item { value: String = \"b\" }\n", .{ .diagnostic = "AmbiguousName:" });
    // Unused conflicts are not errors, and qualification or selection resolves them.
    try exercise("import a using *\nimport b using *\npage main\nend\n", first, "const value: String = \"second\"\n", .{});
    try exercise("import a using *\nimport b using *\nimport b using { value }\npage main\n  let s: String = value\nend\n", first, "const value: String = \"second\"\n", .{});
    // The same declaration reached through two open imports is not ambiguous.
    try exercise("import a using *\nimport b using *\npage main\n  let s: String = value\nend\n", first, "import a using { value }\n", .{});
}

test "the prelude is the weakest open import and shadowing it is silent" {
    try exercise(
        \\import a using *
        \\page main
        \\  let n: Number = text(2)
        \\end
    , "fn text(value: Number) -> Number = value + 1\n", "", .{});
    try exercise(
        \\fn text(value: Number) -> Number = value + 1
        \\page main
        \\  let n: Number = text(2)
        \\end
    , "", "", .{});
}

test "import aliases are distinct and share the qualifier namespace with page names" {
    try exercise("import a as m\nimport b as m\n", "", "", .{ .diagnostic = "DuplicateImportAlias:" });
    try exercise("import a as intro\npage intro\nend\n", "", "", .{ .diagnostic = "QualifierConflict:" });
    try exercise("import a as intro\npage other\nend\n", "", "", .{});
}

test "imported modules may not contain page or document blocks" {
    try exercise("import a using *\n", "page extra\n  text!(\"extra\")\nend\n", "", .{ .diagnostic = "PageBlockInImportedModule:" });
    try exercise("import a as a\n", "document\n  hflow(HorizontalFlow.center)\nend\n", "", .{ .diagnostic = "PageBlockInImportedModule:" });
}

test "the prelude is selected by module specification, not by the project path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // A project directory shaped like an embedded module directory.
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/stdlib/text", .{tmp.sub_path});
    const path = try std.fs.path.join(allocator, &.{ root, "main.ss" });
    var overlay = compiler.module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    try overlay.put(try std.fs.path.join(allocator, &.{ root, "a.ss" }), "fn label() -> String = \"a\"\n");
    var source_buf = try allocator.dupe(u8, "import a using *\npage main\n  text!(label())\nend\n");
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source_buf, path);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, root, syntax, .{ .overlay = &overlay });
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentStateWithOptions(allocator, path, root, &source_buf, &syntax, &modules, .{});
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    const prelude = state.moduleByPathOrSpec("std:prelude") orelse return error.MissingPrelude;
    try testing.expectEqualSlices(core.SourceModuleId, &.{prelude.id}, state.projectModule().implicit_import_ids.items);
    for (state.modules.entries.items) |module| {
        const standard = std.mem.startsWith(u8, module.spec, "std:");
        try testing.expectEqual(@as(usize, if (standard) 0 else 1), module.implicit_import_ids.items.len);
    }
}

test "ambiguous type annotations are reported at the annotation" {
    try exercise("import a using *\nimport b using *\nfn f(item: Item) -> Number = 1\n", "type Item { value: String = \"a\" }\n", "type Item { value: String = \"b\" }\n", .{ .diagnostic = "AmbiguousName:" });
}

test "page names qualify placement references only" {
    try exercise("page intro\n  let a = text!(\"A\")\nend\npage other\n  let b = &intro::a\nend\n", "", "", .{});
    try exercise("page intro\n  let a = text!(\"A\")\nend\npage other\n  let b = intro::a\nend\n", "", "", .{ .diagnostic = "UnknownIdentifier:" });
    try exercise("page intro\n  let a = text!(\"A\")\nend\npage other\n  intro::a()\nend\n", "", "", .{ .diagnostic = "UnknownModuleAlias:" });
}
