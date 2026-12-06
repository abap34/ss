const std = @import("std");
const layout_testing = @import("layout_testing");
const compiler = @import("compiler");
const allocation_testing = @import("allocation_testing");
const core = compiler.core;
const testing = std.testing;

fn document(text: []const u8) !core.DocumentState {
    var source = try testing.allocator.dupe(u8, text);
    defer testing.allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(testing.allocator, source, "staging-spec.ss");
    defer syntax.deinit(testing.allocator);
    var index = try compiler.analysis.loadModuleIndex(testing.allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(testing.allocator, "staging-spec.ss", ".", &source, &syntax, &index);
}

fn evaluate(state: *core.DocumentState) !void {
    var graph = (compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, state, .evaluation) catch |err| {
        for (state.diagnostics.entries.items) |entry| {
            std.debug.print("{s}\n", .{entry.code()});
            if (entry.data == .user_report) std.debug.print("{s}\n", .{entry.data.user_report.message});
        }
        return err;
    }).?;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(state, &graph, .{ .io = testing.io });
}

test "staging: integer ranges and lists evaluate expressions and drawing conditions in order" {
    var state = try document(
        \\page Range
        \\  stages i { 1:3 }
        \\  text!("frame-" ++ to_string(i) ++ ".png")
        \\  show i >= 2
        \\    text! "Detail"
        \\  end
        \\end
        \\page List
        \\  stages i { 7:-2:3 1 }
        \\  let identity = (i: Number) |-> i
        \\  text!(to_string(identity(42)))
        \\  text!(to_string(i))
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    try testing.expectEqual(@as(usize, 7), state.graph.page_order.items.len);
    for (state.graph.page_order.items[0..3], 0..) |page, index| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 2), roots.len);
        const expected = try std.fmt.allocPrint(testing.allocator, "frame-{d}.png", .{index + 1});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(roots[0]).?));
        try testing.expectEqual(index >= 1, state.isDrawn(roots[1]));
    }
    for (state.graph.page_order.items[3..], [_][]const u8{ "7", "5", "3", "1" }) |page, value| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqualStrings("42", core.nodeDisplayContent(state.getNode(roots[0]).?));
        try testing.expectEqualStrings(value, core.nodeDisplayContent(state.getNode(roots[1]).?));
    }
}

test "staging: numeric values survive captures, record updates, branches, and lexical shadowing" {
    var state = try document(
        \\type Sample { value: Number }
        \\page Example
        \\  stages i { -3:2:3 8 }
        \\  let captured = (() |-> i)
        \\  let sample = Sample { value = i }
        \\  let updated = sample with { value = i + 10 }
        \\  let offset = ((i: Number) |-> i + 1)(40)
        \\  if i < 0
        \\    let i = i + 100
        \\    text!(to_string(i))
        \\  else
        \\    text!(to_string(i))
        \\  end
        \\  text!(to_string(captured()))
        \\  text!(to_string(sample.value))
        \\  text!(to_string(updated.value))
        \\  text!(to_string(offset))
        \\  let adjusted = i + 20
        \\  text!(to_string(adjusted))
        \\  text!(to_string(captured()))
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    try testing.expectEqual(@as(usize, 5), state.graph.page_order.items.len);
    for (state.graph.page_order.items, [_]i32{ -3, -1, 1, 3, 8 }) |page, value| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 7), roots.len);
        const expected = [_]i32{ if (value < 0) value + 100 else value, value, value, value + 10, 41, value + 20, value };
        for (roots, expected) |node, number| {
            const text = try std.fmt.allocPrint(testing.allocator, "{d}", .{number});
            defer testing.allocator.free(text);
            try testing.expectEqualStrings(text, core.nodeDisplayContent(state.getNode(node).?));
        }
    }
}

test "staging: descending signed ranges drive nested drawing predicates by value" {
    var state = try document(
        \\page Example
        \\  stages i { 3:-1:-3 }
        \\  text!(to_string(i))
        \\  show i >= 0
        \\    text! "Nonnegative"
        \\    show i <= 2
        \\      text! "Small"
        \\    end
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    try testing.expectEqual(@as(usize, 7), state.graph.page_order.items.len);
    for (state.graph.page_order.items, [_]i32{ 3, 2, 1, 0, -1, -2, -3 }) |page, value| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 3), roots.len);
        try testing.expect(state.isDrawn(roots[0]));
        try testing.expectEqual(value >= 0, state.isDrawn(roots[1]));
        try testing.expectEqual(value >= 0 and value <= 2, state.isDrawn(roots[2]));
    }
}

test "staging: bindings from separate show blocks compose outside the blocks" {
    var state = try document(
        \\page Demo
        \\  show s >= s.first
        \\    let t1 = text! "First"
        \\  end
        \\  show s >= s.second
        \\    let t2 = text! "Second"
        \\  end
        \\  show s >= s.third
        \\    let t3 = text! "Third"
        \\  end
        \\  (t1 // t2) || t3
        \\  stages s { first second third }
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    var layouts = try compiler.lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(testing.allocator);
    try layouts.validate();
    var expected: [3]core.Frame = undefined;
    for (state.graph.page_order.items, 0..) |page, stage| {
        var texts: usize = 0;
        for (state.placementRootsOf(page)) |id| {
            const node = state.getNode(id).?;
            const content = core.nodeDisplayContent(node);
            if (content.len == 0) continue;
            try testing.expect(texts < 3);
            try testing.expectEqual(texts <= stage, state.isDrawn(id));
            const frame = layouts.nodeFrame(id).?;
            if (stage == 0) expected[texts] = frame else try testing.expectEqualDeep(expected[texts], frame);
            texts += 1;
        }
        try testing.expectEqual(@as(usize, 3), texts);
    }
}

test "staging: flattened scopes preserve stage predicates and captured values" {
    var state = try document(
        \\fn draw_when!() -> Placed<Text> = text!("Shadowed")
        \\fn content!(enabled: Bool) -> Placed<Text>
        \\  show enabled
        \\    let result = text! "Captured"
        \\    let local = 42
        \\  end
        \\  ~ result.width == local
        \\  return result
        \\end
        \\page Demo
        \\  stages s { first second }
        \\  show s == s.second
        \\    let value = 42
        \\    text!(to_string(value))
        \\  end
        \\  text!(to_string(value))
        \\  content!(false)
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    var layouts = try compiler.lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(testing.allocator);
    try layouts.validate();
    for (state.graph.page_order.items, 0..) |page, stage| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 3), roots.len);
        try testing.expectEqualStrings("42", core.nodeDisplayContent(state.getNode(roots[0]).?));
        try testing.expectEqualStrings("42", core.nodeDisplayContent(state.getNode(roots[1]).?));
        try testing.expectEqual(stage == 1, state.isDrawn(roots[0]));
        try testing.expect(state.isDrawn(roots[1]));
        try testing.expect(!state.isDrawn(roots[2]));
        try testing.expectApproxEqAbs(@as(f32, 42), layouts.nodeFrame(roots[2]).?.width, 0.01);
    }
}

test "staging: arbitrary expressions and lambda shadowing preserve lexical bindings" {
    var state = try document(
        \\fn advance(value: Number) -> Number = value + 1
        \\page Intro
        \\  text! "Before"
        \\end
        \\page Demo
        \\  stages s { first second third }
        \\  let identity = (s: Number) |-> s
        \\  text!(to_string(identity(42)))
        \\  text!(to_string(advance(s)))
        \\  show advance(s) >= advance(s.second)
        \\    text! "Reveal"
        \\  end
        \\end
        \\page End
        \\  text! "After"
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    try testing.expectEqual(@as(usize, 5), state.graph.page_order.items.len);
    for (state.graph.page_order.items[1..4], 0..) |page, index| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 3), roots.len);
        try testing.expectEqualStrings("42", core.nodeDisplayContent(state.getNode(roots[0]).?));
        try testing.expectEqual(index >= 1, state.isDrawn(roots[2]));
    }
}

test "staging: a predicate can query its body and late display descendants" {
    var state = try document(
        \\type Badge { title: String }
        \\fn display(self: Placed<Badge>) -> Group<Text, Text>
        \\  return text(self.value.title) // text("Detail")
        \\end
        \\page Demo
        \\  show count(select<Text>(current_page())) == 2
        \\    place!(Badge { title = "Title" })
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expect(state.isDrawn(roots[0]));
}

test "staging: nested predicates capture function parameters and hide descendants" {
    var state = try document(
        \\fn notes!(enabled: Bool) -> Void
        \\  show enabled
        \\    text! "Outer"
        \\    show true
        \\      text! "Inner"
        \\    end
        \\  end
        \\end
        \\page Demo
        \\  notes!(false)
        \\  notes!(true)
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 4), roots.len);
    for (roots, 0..) |id, index| try testing.expectEqual(index >= 2, state.isDrawn(id));
}

test "staging: ordinary Void calls retain all placements and return control" {
    var state = try document(
        \\fn pair!() -> Void
        \\  text! "First"
        \\  text! "Second"
        \\end
        \\fn body!(enabled: Bool) -> Void
        \\  show enabled
        \\    if true
        \\      pair!()
        \\      return
        \\    end
        \\    text! "Unreachable"
        \\  end
        \\end
        \\page Demo
        \\  show count(select<Text>(current_page())) == 4
        \\    body!(false)
        \\    body!(true)
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 4), roots.len);
    for (roots, 0..) |id, index| try testing.expectEqual(index >= 2, state.isDrawn(id));
}

test "staging: false predicates retain query membership and layout constraints" {
    var state = try document(
        \\page Demo
        \\  show false
        \\    let hidden = text! "Hidden"
        \\    ~ hidden.width == 220
        \\    ~ hidden.left == page.left + 30
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expect(!state.isDrawn(roots[0]));
    const input_type = state.getNode(roots[0]).?.placement.?.value.record.ty;
    var selection = try state.selectTypedPlacements(testing.allocator, .{ .page = state.graph.page_order.items[0] }, input_type);
    defer selection.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), selection.ids.items.len);
    var layouts = try compiler.lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(testing.allocator);
    try layouts.validate();
    const frame = layouts.nodeFrame(roots[0]).?;
    try testing.expectApproxEqAbs(@as(f32, 220), frame.width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 30), frame.x, 0.01);
}

test "staging: invalid declarations and unknown stage names point to source" {
    const cases = [_]struct { source: []const u8, expected: anyerror, token: []const u8 }{
        .{ .source = "page Demo\nstages s {}\nend\n", .expected = error.EmptyStages, .token = "stages" },
        .{ .source = "page Demo\nstages s { one one }\nend\n", .expected = error.DuplicateStageName, .token = "one" },
        .{ .source = "page Demo\nstages s { one }\nshow s == s.missing\nend\nend\n", .expected = error.UnknownStage, .token = "missing" },
        .{ .source = "page Demo\nstages s { one }\ntext! \"First\"\nstages t { two }\nend\n", .expected = error.DuplicateStagesDeclaration, .token = "stages" },
        .{ .source = "page Demo\nshow true\nstages s { one }\nend\nend\n", .expected = error.InvalidStagesLocation, .token = "stages" },
        .{ .source = "page Demo\nif true\nstages s { one }\nend\nend\n", .expected = error.InvalidStagesLocation, .token = "stages" },
        .{ .source = "fn content!() -> Void\nstages s { one }\nend\n", .expected = error.InvalidStagesLocation, .token = "stages" },
    };
    for (cases) |case| {
        var failure = compiler.syntax.ParseFailure{};
        try testing.expectError(case.expected, compiler.syntax.parseWithOptions(testing.allocator, case.source, "staging-spec.ss", .{ .failure = &failure }));
        const span = failure.diagnostic.?.span;
        try testing.expect(std.mem.startsWith(u8, case.source[span.start..], case.token));
    }
}

test "staging: conditions require Bool and reject document mutations" {
    const cases = [_]struct { source: []const u8, code: []const u8 }{
        .{ .source = "page Demo\nshow 1\ntext! \"Body\"\nend\nend\n", .code = "DrawingConditionTypeMismatch" },
        .{ .source = "fn create!() -> Bool\ntext! \"Unexpected\"\nreturn true\nend\npage Demo\nshow create!()\ntext! \"Body\"\nend\nend\n", .code = "DrawingConditionHasEffects" },
        .{ .source = "page Demo\nshow false\ntext!(unknown)\nend\nend\n", .code = "UnknownIdentifier" },
        .{ .source = "fn invalid() -> Number\nshow true\nend\nreturn 1\nend\npage Demo\ntext!(to_string(invalid()))\nend\n", .code = "PlacementEffect" },
    };
    for (cases) |case| {
        var state = try document(case.source);
        defer state.deinit();
        if (compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &state, .evaluation)) |maybe_graph| {
            var graph = maybe_graph orelse return error.ExpectedDiagnostic;
            graph.deinit();
            return error.ExpectedDiagnostic;
        } else |_| {}
        var found = false;
        for (state.diagnostics.entries.items) |entry| if (std.mem.eql(u8, entry.code(), case.code)) {
            found = true;
        };
        if (!found) for (state.diagnostics.entries.items) |entry| std.debug.print("Expected {s}, got {s}\n", .{ case.code, entry.code() });
        try testing.expect(found);
    }
}

test "staging: default arguments, local computations, and return use ordinary function semantics" {
    var state = try document(
        \\fn enough(value: Number, threshold: Number = 1) -> Bool
        \\  let next = value + 1
        \\  return next > threshold
        \\end
        \\fn details!(enabled: Bool = false) -> Number
        \\  show enabled
        \\    text! "Detail"
        \\    return 7
        \\  end
        \\end
        \\page Demo
        \\  stages s { first second }
        \\  show enough(s)
        \\    text! "Computed"
        \\  end
        \\  text!(to_string(details!()))
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    for (state.graph.page_order.items, 0..) |page, index| {
        const roots = state.placementRootsOf(page);
        try testing.expectEqual(@as(usize, 3), roots.len);
        try testing.expectEqual(index == 1, state.isDrawn(roots[0]));
        try testing.expect(!state.isDrawn(roots[1]));
        try testing.expect(state.isDrawn(roots[2]));
        try testing.expectEqualStrings("7", core.nodeDisplayContent(state.getNode(roots[2]).?));
    }
}

test "staging: a hidden adopted group suppresses existing children" {
    var state = try document(
        \\page Demo
        \\  let first = text! "First"
        \\  let second = text! "Second"
        \\  show false
        \\    enclose!(first, second)
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 3), roots.len);
    for (roots) |id| try testing.expect(!state.isDrawn(id));
}

test "staging: hidden custom display children remain hidden after expansion" {
    var state = try document(
        \\type Badge { title: String }
        \\fn display(self: Placed<Badge>) -> Group<Text, Text>
        \\  return text(self.value.title) // text("Detail")
        \\end
        \\page Demo
        \\  show false
        \\    place!(Badge { title = "Title" })
        \\  end
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    var objects: usize = 0;
    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        objects += 1;
        try testing.expect(!state.isDrawn(node.id));
    }
    try testing.expectEqual(@as(usize, 4), objects);
}

fn evaluateAllocation(allocator: std.mem.Allocator) !void {
    var source = try allocator.dupe(u8,
        \\page Demo
        \\  stages s { first second }
        \\  let enabled = s == s.second
        \\  show enabled
        \\    show true
        \\      let local = 1
        \\    end
        \\  end
        \\end
    );
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "staging-spec.ss");
    defer syntax.deinit(allocator);
    var index = compiler.analysis.ModuleIndex{
        .module_graph = .{ .allocator = allocator, .modules = .empty, .module_order = .empty, .project_implicit_import_ids = .empty, .project_import_ids = .empty },
        .constants = core.ConstMap.init(allocator),
        .functions = core.FunctionMap.init(allocator),
    };
    defer index.deinit();
    var state = try compiler.analysis.buildDocumentState(allocator, "staging-spec.ss", ".", &source, &syntax, &index);
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
}

test "staging: deferred environments and graph summaries clean up after allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, evaluateAllocation, .{});
}

test "staging: generated labels do not change source page name uniqueness" {
    var state = try document(
        \\page Demo
        \\  stages s { first second }
        \\  text! "Staged"
        \\end
        \\page "Demo / first"
        \\  text! "Ordinary"
        \\end
    );
    defer state.deinit();
    try evaluate(&state);
    try testing.expectEqual(@as(usize, 3), state.graph.page_order.items.len);
    var duplicate = try document(
        \\page Demo
        \\  stages s { first }
        \\end
        \\page Demo
        \\  stages t { second }
        \\end
    );
    defer duplicate.deinit();
    try testing.expectError(error.DuplicatePage, compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &duplicate, .evaluation));
}
