const std = @import("std");
const layout_testing = @import("layout_testing");
const compiler = @import("compiler");
const allocation_testing = @import("allocation_testing");
const core = compiler.core;
const Type = compiler.language.Type;
const testing = std.testing;

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try allocator.dupe(u8, text);
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "typed-query-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "typed-query-spec.ss", ".", &source, &syntax, &index);
}

fn analyzeGraph(state: *core.DocumentState) !void {
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, state, .evaluation)).?;
    defer graph.deinit();
}

fn checkedGraph(state: *core.DocumentState) !compiler.analysis.ExecutionGraph {
    const graph = compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, state, .evaluation) catch |err| {
        for (state.diagnostics.entries.items) |entry| {
            std.debug.print("{s}\n", .{entry.code()});
            if (entry.data == .user_report) std.debug.print("{s}\n", .{entry.data.user_report.message});
        }
        return err;
    };
    return graph.?;
}

fn queryWithAllocator(allocator: std.mem.Allocator, state: *core.DocumentState, input: Type) !void {
    var selection = try state.selectTypedPlacements(allocator, .{ .document = state.graph.document_id }, input);
    defer selection.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), selection.ids.items.len);
    std.mem.reverse(core.NodeId, selection.ids.items);
    try state.orderSelection(allocator, &selection);
    try testing.expectEqualStrings("First", state.getNode(selection.ids.items[0]).?.placement.?.value.record.field("title").?.string);
    var pages = core.Selection.init(.page, "reversed pages");
    defer pages.deinit(allocator);
    try pages.ids.appendSlice(allocator, state.graph.page_order.items);
    std.mem.reverse(core.NodeId, pages.ids.items);
    try state.orderSelection(allocator, &pages);
    try testing.expectEqualSlices(core.NodeId, state.graph.page_order.items, pages.ids.items);
}

test "typed queries: adopted subtrees keep their original display dependencies through helpers" {
    const cases = [_]struct { expression: []const u8, expected: []const u8 }{
        .{ .expression = "count(select<Text>(root))", .expected = "2" },
        .{ .expression = "count(select<Badge>(root))", .expected = "1" },
        .{ .expression = "count(select<Text>(first(select<Badge>(root))))", .expected = "2" },
        .{ .expression = "count(select<Group>(first(select<Badge>(root))))", .expected = "1" },
        .{ .expression = "count(select<Text>(first(select<Group>(root))))", .expected = "2" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(testing.allocator,
            \\type Badge {{ title: String }}
            \\fn display(self: Placed<Badge>) -> Group<Text, Text>
            \\  return text(self.value.title) // text("Detail")
            \\end
            \\fn wrap!<T>(item: Placed<T>) -> Placed<Group<T>> = enclose!(item)
            \\fn tally<T>(root: Placed<T>) -> Number = {s}
            \\page main
            \\  let badge = place!(Badge {{ title = "Title" }})
            \\  let root = wrap!(badge)
            \\  let report = text!(to_string(tally(root)))
            \\end
        , .{case.expression});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        var graph = try checkedGraph(&state);
        defer graph.deinit();
        try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
        const report = state.getNode(state.placementRootsOf(state.graph.page_order.items[0])[2]).?;
        try testing.expectEqualStrings(case.expected, core.nodeDisplayContent(report));
    }
}

test "typed queries: selected dynamic groups retain the adopted display origins" {
    var state = try document(
        \\type Badge { title: String }
        \\fn display(self: Placed<Badge>) -> Group<Text, Text>
        \\  return text(self.value.title) // text("Detail")
        \\end
        \\page main
        \\  let badges = select<Badge>(current_page())
        \\  let root = enclose!(badges)
        \\  let groups = select<Group<Badge>>(current_page())
        \\  let report = text!(to_string(count(select<Text>(first(groups)))))
        \\  let badge = place!(Badge { title = "Title" })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const report = state.getNode(state.placementRootsOf(state.graph.page_order.items[0])[1]).?;
    try testing.expectEqualStrings("2", core.nodeDisplayContent(report));
}

test "typed queries: selected dynamic groups follow nested adoption origins" {
    var state = try document(
        \\type Badge { title: String }
        \\fn display(self: Placed<Badge>) -> Group<Text, Text>
        \\  return text(self.value.title) // text("Detail")
        \\end
        \\page main
        \\  let badges = select<Badge>(current_page())
        \\  let inner = enclose!(first(badges))
        \\  let outer = enclose!(selection(inner))
        \\  let groups = select<Group<Group<Badge>>>(current_page())
        \\  let report = text!(to_string(count(select<Text>(first(groups)))))
        \\  let badge = place!(Badge { title = "Title" })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const report = state.getNode(state.placementRootsOf(state.graph.page_order.items[0])[2]).?;
    try testing.expectEqualStrings("2", core.nodeDisplayContent(report));
}

test "typed queries: placing functions can read the children of their own groups" {
    var state = try document(
        \\import std:prelude as *
        \\fn make_pair!(target: Page) -> Placed<Group<Text, Text>>
        \\  let root = place_on!(target, group(text("First"), text("Second")))
        \\  let total = count(select<Text>(root))
        \\  place_on!(target, text(to_string(total)))
        \\  return root
        \\end
        \\page main
        \\  make_pair!(current_page())
        \\  make_pair!(current_page())
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 4), roots.len);
    for ([_]usize{ 0, 2 }) |index| {
        const children = state.childrenOf(roots[index]).?;
        try testing.expectEqual(@as(usize, 2), children.len);
        for (children, [_][]const u8{ "First", "Second" }) |child, expected| {
            try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(child).?));
        }
        try testing.expectEqualStrings("2", core.nodeDisplayContent(state.getNode(roots[index + 1]).?));
    }
    try testing.expect(state.childrenOf(roots[0]).?[0] != state.childrenOf(roots[2]).?[0]);
}

test "typed queries: structural group reads compose through nested scopes and helpers" {
    const cases = [_]struct { expression: []const u8, expected: []const u8 }{
        .{ .expression = "count(select<Group>(root))", .expected = "1" },
        .{ .expression = "count(select<Group<Text, Text>>(root))", .expected = "1" },
        .{ .expression = "count(select<Text>(root))", .expected = "3" },
        .{ .expression = "count(select<Text>(first(select<Group<Text, Text>>(root))))", .expected = "2" },
        .{ .expression = "count(select<Text>(first(select<Text>(root))))", .expected = "0" },
        .{ .expression = "count_texts(root)", .expected = "3" },
        .{ .expression = "count_texts(first(select<Group<Text, Text>>(root)))", .expected = "2" },
        .{ .expression = "(() |-> count_texts(root))()", .expected = "3" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(testing.allocator,
            \\import std:prelude as *
            \\fn count_texts<T>(target: Placed<T>) -> Number = count(select<Text>(target))
            \\fn inspect!(target: Page) -> Placed<Text>
            \\  let root = place_on!(target, group(text("First"), group(text("Second"), text("Third"))))
            \\  return place_on!(target, text(to_string({s})))
            \\end
            \\page main
            \\  inspect!(current_page())
            \\  inspect!(current_page())
            \\end
        , .{case.expression});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        var graph = try checkedGraph(&state);
        defer graph.deinit();
        try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
        const roots = state.placementRootsOf(state.graph.page_order.items[0]);
        try testing.expectEqual(@as(usize, 4), roots.len);
        for ([_]usize{ 1, 3 }) |index| try testing.expectEqualStrings(case.expected, core.nodeDisplayContent(state.getNode(roots[index]).?));
    }
}

test "typed queries: inline group registration supplies children before querying them" {
    var state = try document(
        \\import std:prelude as *
        \\fn count!(target: Page) -> Placed<Text>
        \\  return place_on!(target, text(to_string(count(select<Text>(place_on!(target, group(text("First"), text("Second"))))))))
        \\end
        \\page main
        \\  count!(current_page())
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 2), roots.len);
    try testing.expectEqualStrings("2", core.nodeDisplayContent(state.getNode(roots[1]).?));
}

test "typed queries: a preceding table of contents waits for generated headings and preserves construction order" {
    const source = try std.Io.Dir.cwd().readFileAlloc(testing.io, "tests/fixtures/query/slide.ss", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(source);
    var state = try document(source);
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const toc = state.placementRootsOf(state.graph.page_order.items[0])[0];
    const text = state.getNode(state.childrenOf(toc).?[0]).?;
    try testing.expectEqualStrings("First, Second", core.nodeDisplayContent(text));
    const input = Type.recordType("Heading").inModule(0);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, queryWithAllocator, .{ &state, input });
    const body_page = state.graph.page_order.items[1];
    var page_items = try state.selectTypedPlacements(testing.allocator, .{ .page = body_page }, input);
    defer page_items.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), page_items.ids.items.len);
    const wrapper = state.placementRootsOf(body_page)[0];
    var subtree = try state.selectTypedPlacements(testing.allocator, .{ .object = wrapper }, input);
    defer subtree.deinit(testing.allocator);
    try testing.expectEqualSlices(core.NodeId, page_items.ids.items[0..1], subtree.ids.items);
    var excluding_self = try state.selectTypedPlacements(testing.allocator, .{ .object = subtree.ids.items[0] }, input);
    defer excluding_self.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), excluding_self.ids.items.len);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, childQueriesWithAllocator, .{ &state, wrapper });
    var other_module = try state.selectTypedPlacements(testing.allocator, .{ .document = state.graph.document_id }, Type.recordType("Heading").inModule(1));
    defer other_module.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), other_module.ids.items.len);
}

test "typed queries: exact generic input types and selection algebra keep typed results" {
    var state = try document(
        \\import std:text/content as native
        \\type Label<T> { value: T }
        \\fn display<T>(self: Placed<Label<T>>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = "Label" } }
        \\end
        \\fn/! label<T>(value: T) -> Label<T> = Label<T> { value = value }
        \\fn selection_union(left: Number, right: Number) -> Number = 99
        \\fn difference<T>(left: Selection<Placed<T>>, right: Selection<Placed<T>>) -> Selection<Placed<T>> = left - right
        \\page main
        \\  let sub = 7
        \\  let a = label!(1)
        \\  let b = label!("Second")
        \\  let numbers: Selection<Placed<Label<Number>>> = select<Label<Number>>(current_page())
        \\  let words = select<Label<String>>(current_page())
        \\  let mixed: Selection<Placed<Label<Number>>> = numbers | numbers
        \\  let remaining: Selection<Placed<Label<Number>>> = numbers - (numbers - numbers)
        \\  let common: Selection<Placed<Label<Number>>> = mixed & numbers
        \\  let first_item: Placed<Label<Number>> = first(mixed)
        \\  ~ first_item.left == page.left + 12
        \\  let empty = difference(numbers, numbers)
        \\  let unique = numbers | numbers
        \\  let result = to_string(count(mixed)) ++ ":" ++ to_string(count(remaining)) ++ ":" ++ to_string(count(common)) ++ ":" ++ to_string(count(empty)) ++ ":" ++ to_string(count(unique)) ++ ":" ++ to_string(5 - 2) ++ ":" ++ to_string(selection_union(1, 2))
        \\  place_on!(current_page(), native::Text { content = native::TextContent { source = result } })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    var number_type = try Type.recordType("Label").inModule(0).withArguments(testing.allocator, &.{Type.number});
    defer number_type.deinit(testing.allocator);
    var string_type = try Type.recordType("Label").inModule(0).withArguments(testing.allocator, &.{Type.string});
    defer string_type.deinit(testing.allocator);
    const page = state.graph.page_order.items[0];
    const roots = state.placementRootsOf(page);
    for ([_]Type{ number_type, string_type }, roots[0..2]) |ty, root| {
        var selection = try state.selectTypedPlacements(testing.allocator, .{ .page = page }, ty);
        defer selection.deinit(testing.allocator);
        try testing.expectEqualSlices(core.NodeId, &.{root}, selection.ids.items);
    }
    try testing.expectEqualStrings("1:1:1:0:1:3:99", core.nodeDisplayContent(state.getNode(roots[2]).?));
    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);
    var layout = try core.layout.solveDocument(&state, null, .{ .jobs = 1, .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layout.deinit(testing.allocator);
    try testing.expectApproxEqAbs(@as(f32, 12), layout.nodeFrame(roots[0]).?.x, core.layout.graph.ConstraintTolerance);
}

test "typed queries: querying the collection produced by the same display is a dependency cycle" {
    var state = try document(
        \\import std:text/content as native
        \\type Summary {}
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  let items = select<native::Text>(self.document)
        \\  return native::Text { content = native::TextContent { source = to_string(count(items)) } }
        \\end
        \\page main
        \\  place_on!(current_page(), Summary {})
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.ExecutionDependencyCycle, analyzeGraph(&state));
    try testing.expect(state.diagnostics.entries.items.len != 0);
    for (state.graph.page_order.items) |page| try testing.expectEqual(@as(usize, 0), state.placementRootsOf(page).len);
}

test "typed queries: shared display helpers retain each input subtree without depending on their own output" {
    var state = try document(
        \\import std:text/content as native
        \\type Label { title: String }
        \\type Reader { target: Placed<Label> }
        \\fn/! label(title: String) -> Label = Label { title = title }
        \\fn display(self: Placed<Label>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = self.value.title } }
        \\end
        \\fn texts<T>(scope: Placed<T>) -> Selection<Placed<native::Text>> = select<native::Text>(scope)
        \\fn display(self: Placed<Reader>) -> native::Text
        \\  let selected = texts(self.value.target)
        \\  return native::Text { content = native::TextContent { source = join(selected, ",", (t: Placed<native::Text>) |-> t.value.content.source) } }
        \\end
        \\page main
        \\  let first_target = label!("First")
        \\  let second_target = label!("Second")
        \\  place_on!(current_page(), Reader { target = first_target })
        \\  place_on!(current_page(), Reader { target = second_target })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 4), roots.len);
    for (roots[2..], [_][]const u8{ "First", "Second" }) |root, expected| {
        const reader_text = state.getNode(state.childrenOf(root).?[0]).?;
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(reader_text));
    }
}

test "typed queries: iterating a completed collection cannot add matching placements" {
    var state = try document(
        \\import std:text/content as native
        \\type Label { title: String }
        \\fn display(self: Placed<Label>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = self.value.title } }
        \\end
        \\fn/! label(title: String) -> Label = Label { title = title }
        \\page main
        \\  label!("Initial")
        \\  foreach(select<Label>(current_page()), (item: Placed<Label>) |-> label!(item.value.title))
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.InvalidSelectionMutation, analyzeGraph(&state));
}

test "typed queries: invalid types scopes and arities fail before evaluation" {
    for ([_]struct { expression: []const u8, code: []const u8 }{
        .{ .expression = "select<Number>(document)", .code = "InvalidSelectionType" },
        .{ .expression = "select<Heading>(Heading { title = \"Input\" })", .code = "InvalidSelectionScope" },
        .{ .expression = "select<Heading>(document, \"children\")", .code = "TooManyArguments" },
        .{ .expression = "select<Heading, Heading>(document)", .code = "InvalidTypeArity" },
        .{ .expression = "select(document)", .code = "MissingTypeArguments" },
    }) |case| {
        const source = try std.fmt.allocPrint(testing.allocator, "type Heading {{ title: String }}\npage main\n  let document = current_document()\n  let items = {s}\nend\n", .{case.expression});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        if (analyzeGraph(&state)) |_| return error.ExpectedInvalidQuery else |_| {}
        var found = false;
        for (state.diagnostics.entries.items) |entry| {
            if (std.mem.eql(u8, entry.code(), case.code)) found = true;
        }
        if (!found) std.debug.print("Expected diagnostic {s} for {s}\n", .{ case.code, case.expression });
        try testing.expect(found);
    }
}

test "typed queries: selection operators reject scalar operands before evaluation" {
    for ([_][]const u8{ "3 | 4", "3 & 4", "select<Heading>(current_document()) | 4", "select<Heading>(current_document()) - 4", "4 - select<Heading>(current_document())" }) |expression| {
        const source = try std.fmt.allocPrint(testing.allocator, "type Heading {{ title: String }}\npage Main\nlet result = {s}\nend\n", .{expression});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        if (analyzeGraph(&state)) |_| return error.ExpectedInvalidOperator else |_| {}
        var found = false;
        for (state.diagnostics.entries.items) |entry| {
            if (std.mem.eql(u8, entry.code(), "TypeMismatch")) found = true;
        }
        try testing.expect(found);
        for (state.graph.page_order.items) |page| try testing.expectEqual(@as(usize, 0), state.placementRootsOf(page).len);
    }
}

fn childQueriesWithAllocator(allocator: std.mem.Allocator, state: *core.DocumentState, root: core.NodeId) !void {
    var direct = try state.select(allocator, .{ .object = root }, core.Query.children());
    defer direct.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), direct.selection.ids.items.len);
    var all = try state.select(allocator, .{ .object = root }, core.Query.descendants());
    defer all.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), all.selection.ids.items.len);
    try testing.expectEqual(direct.selection.ids.items[0], all.selection.ids.items[0]);
    try testing.expectEqual(state.childrenOf(direct.selection.ids.items[0]).?[0], all.selection.ids.items[1]);
    var singleton = try state.select(allocator, .{ .object = root }, core.Query.selfPlacement());
    defer singleton.deinit(allocator);
    try testing.expectEqualSlices(core.NodeId, &.{root}, singleton.selection.ids.items);
    var leaf = try state.select(allocator, .{ .object = all.selection.ids.items[1] }, core.Query.children());
    defer leaf.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), leaf.selection.ids.items.len);
}

test "typed queries: previous pages are optional and page filtering keeps construction order" {
    var state = try document(
        \\import std:text/content as native
        \\type PageLabel {}
        \\fn display(self: Placed<PageLabel>) -> native::Text
        \\  let previous: Page? = previous_page(self.page)
        \\  let body: Selection<Page> = filter(pages(), (p: Page) |-> page_index(p) > 1)
        \\  let labels = join(body, ",", (p: Page) |-> to_string(page_index(p)))
        \\  return native::Text { content = native::TextContent { source = to_string(page_index(previous ?? self.page)) ++ ":" ++ labels } }
        \\end
        \\page cover
        \\  place_on!(current_page(), PageLabel {})
        \\end
        \\page first
        \\  place_on!(current_page(), PageLabel {})
        \\end
        \\page second
        \\  place_on!(current_page(), PageLabel {})
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    for (state.graph.page_order.items, [_][]const u8{ "1:2,3", "1:2,3", "2:2,3" }, 0..) |page, expected, index| {
        var previous = try state.select(testing.allocator, .{ .page = page }, core.Query.previousPage());
        defer previous.deinit(testing.allocator);
        if (index == 0) try testing.expect(previous == .none) else try testing.expectEqual(state.graph.page_order.items[index - 1], previous.page);
        const root = state.placementRootsOf(page)[0];
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(state.childrenOf(root).?[0]).?));
    }
}

test "typed queries: filtering evaluates each predicate once and leaves the input selection unchanged" {
    var state = try document(
        \\import std:text/content as native
        \\type Heading { title: String level: Number }
        \\fn/! heading(title: String, level: Number) -> Heading = Heading { title = title level = level }
        \\fn display(self: Placed<Heading>) -> native::Text = native::Text { content = native::TextContent { source = self.value.title } }
        \\fn visit!(item: Placed<Heading>) -> Bool
        \\  place_on!(current_page(), native::Text { content = native::TextContent { source = "Visit " ++ item.value.title } })
        \\  return item.value.level == 1
        \\end
        \\page main
        \\  heading!("First", 1)
        \\  heading!("Second", 2)
        \\  heading!("Third", 1)
        \\  let input = select<Heading>(current_page())
        \\  let selected: Selection<Placed<Heading>> = filter(input, (h: Placed<Heading>) |-> visit!(h))
        \\  let empty = filter(input, (h: Placed<Heading>) |-> false)
        \\  let still_empty = filter(empty, (h: Placed<Heading>) |-> visit!(h))
        \\  let titles = join(selected, ",", (h: Placed<Heading>) |-> h.value.title)
        \\  let result = titles ++ ":" ++ to_string(count(input)) ++ ":" ++ to_string(count(still_empty))
        \\  place_on!(current_page(), native::Text { content = native::TextContent { source = result } })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 7), roots.len);
    for (roots[3..], [_][]const u8{ "Visit First", "Visit Second", "Visit Third", "First,Third:3:0" }) |root, expected| {
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(root).?));
    }
}

test "typed queries: filtering preserves subtree facts for predicates and returned selections" {
    var state = try document(
        \\import std:text/content as native
        \\type Label { title: String }
        \\type Reader { target: Placed<Label> }
        \\fn/! label(title: String) -> Label = Label { title = title }
        \\fn display(self: Placed<Label>) -> native::Text = native::Text { content = native::TextContent { source = self.value.title } }
        \\fn display(self: Placed<Reader>) -> native::Text
        \\  let chosen: Selection<Placed<Label>> = filter(selection(self.value.target), (p: Placed<Label>) |-> count(select<native::Text>(p)) > 0)
        \\  let leaves = select<native::Text>(first(chosen))
        \\  return native::Text { content = native::TextContent { source = join(leaves, ",", (t: Placed<native::Text>) |-> t.value.content.source) } }
        \\end
        \\page main
        \\  let first_target = label!("First")
        \\  let second_target = label!("Second")
        \\  place_on!(current_page(), Reader { target = first_target })
        \\  place_on!(current_page(), Reader { target = second_target })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    for (roots[2..], [_][]const u8{ "First", "Second" }) |root, expected| {
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(state.childrenOf(root).?[0]).?));
    }
}

test "typed queries: predicates cannot grow their selected collection or mutate from displays" {
    const definitions =
        \\import std:text/content as native
        \\type Heading { title: String }
        \\type Summary {}
        \\fn/! heading(title: String) -> Heading = Heading { title = title }
        \\fn display(self: Placed<Heading>) -> native::Text = native::Text { content = native::TextContent { source = self.value.title } }
        \\fn mutate!(item: Placed<Heading>) -> Bool
        \\  heading!(item.value.title)
        \\  return true
        \\end
        \\
    ;
    for ([_]bool{ false, true }) |in_display| {
        const body = if (in_display)
            \\fn display(self: Placed<Summary>) -> native::Text
            \\  let items = filter(select<Heading>(self.document), (h: Placed<Heading>) |-> mutate!(h))
            \\  return native::Text { content = native::TextContent { source = to_string(count(items)) } }
            \\end
            \\page main
            \\  heading!("Initial")
            \\  place_on!(current_page(), Summary {})
            \\end
        else
            \\page main
            \\  heading!("Initial")
            \\  let items = filter(select<Heading>(current_page()), (h: Placed<Heading>) |-> mutate!(h))
            \\end
        ;
        const source = try std.mem.concat(testing.allocator, u8, &.{ definitions, body });
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        try testing.expectError(if (in_display) error.ImpureDisplayFunction else error.InvalidSelectionMutation, analyzeGraph(&state));
        for (state.graph.page_order.items) |page| try testing.expectEqual(@as(usize, 0), state.placementRootsOf(page).len);
    }
}

test "typed queries: filtering rejects invalid predicate types before evaluation" {
    for ([_][]const u8{"filter"}) |operation| {
        for ([_][]const u8{ "(p: Page) |-> 1", "() |-> true", "(n: Number) |-> true", "nothing" }) |predicate| {
            const source = try std.fmt.allocPrint(testing.allocator,
                \\fn nothing(page_value: Page) -> Void
                \\end
                \\page main
                \\  let selected = {s}(pages(), {s})
                \\end
            , .{ operation, predicate });
            defer testing.allocator.free(source);
            var state = try document(source);
            defer state.deinit();
            if (analyzeGraph(&state)) |_| return error.ExpectedInvalidPredicate else |_| {}
            try testing.expect(state.diagnostics.entries.items.len != 0);
        }
    }
}

test "typed queries: predicate failure releases its temporary selection" {
    var state = try document(
        \\type Missing {}
        \\fn fail(page_value: Page) -> Bool
        \\  if page_index(page_value) > 1
        \\    let item = first(select<Missing>(page_value))
        \\  end
        \\  return true
        \\end
        \\page main
        \\  filter(pages(), fail)
        \\end
        \\page later
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try testing.expectError(error.EmptySelection, compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io }));
}

test "typed queries: child helpers wait for displays and preserve each captured subtree" {
    var state = try document(
        \\import std:text/content as native
        \\type Heading { title: String }
        \\type Wrapped { content: Heading }
        \\type Reader<T> { target: Placed<T> }
        \\fn/! wrapped(title: String) -> Wrapped = Wrapped { content = Heading { title = title } }
        \\fn display(self: Placed<Heading>) -> native::Text = native::Text { content = native::TextContent { source = self.value.title } }
        \\fn display(self: Placed<Wrapped>) -> Heading = self.value.content
        \\fn child_count<T>(target: Placed<T>) -> Number = count(select<Heading>(target))
        \\fn display<T>(self: Placed<Reader<T>>) -> native::Text
        \\  let same: Placed<Reader<T>> = first(selection(self))
        \\  let target = same.value.target
        \\  let read = () |-> child_count(target)
        \\  let direct: Selection<Placed<Heading>> = select<Heading>(target)
        \\  let all: Selection<Placed<native::Text>> = select<native::Text>(target)
        \\  let result = to_string(read()) ++ ":" ++ to_string(count(all)) ++ ":" ++ to_string(count(selection(self)))
        \\  return native::Text { content = native::TextContent { source = result } }
        \\end
        \\page main
        \\  let first_target = wrapped!("First")
        \\  let second_target = place_on!(current_page(), native::Text { content = native::TextContent { source = "Second" } })
        \\  place_on!(current_page(), Reader { target = first_target })
        \\  place_on!(current_page(), Reader { target = second_target })
        \\  let child = first(select<Heading>(first_target))
        \\  let leaf = first(select<native::Text>(child))
        \\  ~ leaf.left == page.left + 24
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqual(@as(usize, 4), roots.len);
    for (roots[2..], [_][]const u8{ "1:1:1", "0:0:1" }) |root, expected| {
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(state.getNode(state.childrenOf(root).?[0]).?));
    }
    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);
    var layout = try core.layout.solveDocument(&state, null, .{ .jobs = 1, .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layout.deinit(testing.allocator);
    const leaf = state.childrenOf(state.childrenOf(roots[0]).?[0]).?[0];
    try testing.expectApproxEqAbs(@as(f32, 24), layout.nodeFrame(leaf).?.x, core.layout.graph.ConstraintTolerance);
}

test "typed queries: reading one's own children during display rejects a dependency cycle" {
    for ([_][]const u8{ "select<native::Text>", "texts" }) |query| {
        const source = try std.fmt.allocPrint(testing.allocator,
            \\import std:text/content as native
            \\type Reader {{}}
            \\fn texts<T>(target: Placed<T>) -> Selection<Placed<native::Text>> = select<native::Text>(target)
            \\fn display(self: Placed<Reader>) -> native::Text
            \\  return native::Text {{ content = native::TextContent {{ source = to_string(count({s}(self))) }} }}
            \\end
            \\page main
            \\  place_on!(current_page(), Reader {{}})
            \\end
        , .{query});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        try testing.expectError(error.ExecutionDependencyCycle, analyzeGraph(&state));
        for (state.graph.page_order.items) |page| try testing.expectEqual(@as(usize, 0), state.placementRootsOf(page).len);
    }
}

test "typed queries: singleton queries require a placed input" {
    for ([_][]const u8{"selection"}) |query| {
        for ([_][]const u8{ "7", "Heading { title = \"Value\" }", "current_page()", "text(\"Value\")" }) |input| {
            const source = try std.fmt.allocPrint(testing.allocator,
                \\type Heading {{ title: String }}
                \\page main
                \\  let result = {s}({s})
                \\end
            , .{ query, input });
            defer testing.allocator.free(source);
            var state = try document(source);
            defer state.deinit();
            if (analyzeGraph(&state)) |_| return error.ExpectedInvalidQuery else |_| {}
            try testing.expect(state.diagnostics.entries.items.len != 0);
            for (state.graph.page_order.items) |page| try testing.expectEqual(@as(usize, 0), state.placementRootsOf(page).len);
        }
    }
}

test "typed queries: a child display can count typed siblings but not its unfinished output" {
    for ([_][]const u8{ "select<Child>", "select<native::Text>" }) |query| {
        const source = try std.fmt.allocPrint(testing.allocator,
            \\import std:text/content as native
            \\type Parent {{}}
            \\type Child {{ parent: Placed<Parent> }}
            \\fn display(self: Placed<Parent>) -> Child = Child {{ parent = self }}
            \\fn display(self: Placed<Child>) -> native::Text
            \\  let peers = {s}(self.value.parent)
            \\  return native::Text {{ content = native::TextContent {{ source = to_string(count(peers)) }} }}
            \\end
            \\page main
            \\  place_on!(current_page(), Parent {{}})
            \\end
        , .{query});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        if (std.mem.eql(u8, query, "select<native::Text>")) {
            try testing.expectError(error.ExecutionDependencyCycle, analyzeGraph(&state));
            continue;
        }
        var graph = try checkedGraph(&state);
        defer graph.deinit();
        try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
        const parent = state.placementRootsOf(state.graph.page_order.items[0])[0];
        const child = state.childrenOf(parent).?[0];
        try testing.expectEqualStrings("1", core.nodeDisplayContent(state.getNode(state.childrenOf(child).?[0]).?));
    }
}

test "typed queries: shared typed subtree helpers preserve the receiver path and exclude it from results" {
    var state = try document(
        \\import std:text/content as native
        \\type Parent {}
        \\type Child { parent: Placed<Parent> }
        \\fn display(self: Placed<Parent>) -> Child = Child { parent = self }
        \\fn count_children<T>(target: Placed<T>) -> Number = count(select<Child>(target))
        \\fn display(self: Placed<Child>) -> native::Text
        \\  let peers = count_children(self.value.parent)
        \\  let nested = count_children(self)
        \\  return native::Text { content = native::TextContent { source = to_string(peers) ++ ":" ++ to_string(nested) } }
        \\end
        \\page main
        \\  place_on!(current_page(), Parent {})
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    var ancestor_reads: usize = 0;
    var nested_reads: usize = 0;
    const input = Type.recordType("Child").inModule(0);
    for (graph.units.items) |unit| {
        if (unit.kind != .display or unit.kind.display.step != 1) continue;
        for (unit.summary.selection_reads.items) |read| {
            if (read != .objects or read.objects.input_type == null or !Type.eql(input, read.objects.input_type.?)) continue;
            const scope = read.objects.placement;
            try testing.expect(scope.call != null);
            try testing.expect(scope.depth.max == null);
            if (scope.path.len == 0) {
                ancestor_reads += 1;
                try testing.expectEqual(@as(usize, 1), scope.depth.min);
            } else {
                nested_reads += 1;
                try testing.expectEqualSlices(usize, &.{0}, scope.path);
                try testing.expectEqual(@as(usize, 2), scope.depth.min);
            }
        }
    }
    try testing.expectEqual(@as(usize, 1), ancestor_reads);
    try testing.expectEqual(@as(usize, 1), nested_reads);
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const parent = state.placementRootsOf(state.graph.page_order.items[0])[0];
    const child = state.childrenOf(parent).?[0];
    const text = state.childrenOf(child).?[0];
    try testing.expectEqualStrings("1:0", core.nodeDisplayContent(state.getNode(text).?));
}

test "typed queries: generated compositions preserve dependency and document order" {
    var state = try document(
        \\import std:text/content as native
        \\type Heading { title: String }
        \\type Bundle {}
        \\type Toc {}
        \\fn display(self: Placed<Heading>) -> native::Text = native::Text { content = native::TextContent { source = self.value.title } }
        \\fn display(self: Placed<Bundle>) -> Group<Heading, Group<Heading, Heading>>
        \\  return (Heading { title = "First" } || (Heading { title = "Second" } // Heading { title = "Third" })) with { gap = 48 }
        \\end
        \\fn display(self: Placed<Toc>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = join(select<Heading>(self.document), ", ", (h: Placed<Heading>) |-> h.value.title) } }
        \\end
        \\page contents
        \\  place!(Toc {})
        \\end
        \\page body
        \\  let bundle = place!(Bundle {})
        \\  let groups = select<Group<Heading, Group<Heading, Heading>>>(bundle)
        \\  place!(native::Text { content = native::TextContent { source = to_string(count(groups)) } })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const toc = state.placementRootsOf(state.graph.page_order.items[0])[0];
    try testing.expectEqualStrings("First, Second, Third", core.nodeDisplayContent(state.getNode(state.childrenOf(toc).?[0]).?));
    const roots = state.placementRootsOf(state.graph.page_order.items[1]);
    try testing.expectEqualStrings("1", core.nodeDisplayContent(state.getNode(roots[1]).?));
    const outer = state.childrenOf(roots[0]).?[0];
    const children = state.childrenOf(outer).?;
    try testing.expectEqual(@as(usize, 2), children.len);
    try testing.expectEqual(@as(usize, 2), state.childrenOf(children[1]).?.len);
}

test "typed queries: group child captures distinguish dependency summaries" {
    var state = try document(
        \\import std:text/content as native
        \\type Pair {}
        \\type Reader { read: () -> String }
        \\fn display(self: Placed<Pair>) -> Group<native::Text, native::Text>
        \\  return group(native::Text { content = native::TextContent { source = "A" } }, native::Text { content = native::TextContent { source = "B" } })
        \\end
        \\fn display(self: Placed<Reader>) -> native::Text = native::Text { content = native::TextContent { source = self.value.read() } }
        \\fn reader<T>(target: Placed<T>) -> Reader
        \\  return Reader { read = () |-> to_string(count(select<native::Text>(target))) }
        \\end
        \\fn reuse(value: Group<Reader>) -> Group<Reader> = value
        \\page main
        \\  let leaf = place!(native::Text { content = native::TextContent { source = "Leaf" } })
        \\  let pair = place!(Pair {})
        \\  let empty = place!(reuse(group(reader(leaf))))
        \\  let full = place!(reuse(group(reader(pair))))
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    for (roots[2..], [_][]const u8{ "0", "2" }) |root, expected| {
        const reader = state.childrenOf(root).?[0];
        const text = state.getNode(state.childrenOf(reader).?[0]).?;
        try testing.expectEqualStrings(expected, core.nodeDisplayContent(text));
    }
}

test "typed queries: stored closures retain captures and wait for document property writes" {
    var state = try document(
        \\import std:text/content as native
        \\type Item { format: () -> String }
        \\type Summary {}
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  let items = select<Item>(self.document)
        \\  let last = fold(items, Item { format = () |-> "Initial" }, (acc: Item, item: Placed<Item>) |-> item.value)
        \\  return native::Text { content = native::TextContent { source = last.format() ++ ":" ++ join(items, ",", (item: Placed<Item>) |-> item.value.format()) } }
        \\end
        \\fn item(label: String, context: Document) -> Item
        \\  return Item { format = () |-> to_string(context.layout_h_center_offset) ++ label }
        \\end
        \\page summary
        \\  place_on!(current_page(), Summary {})
        \\end
        \\page body
        \\  place_on!(current_page(), group(item("A", current_document()), item("B", current_document())))
        \\  current_document().layout_h_center_offset = 42
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const summary = state.placementRootsOf(state.graph.page_order.items[0])[0];
    try testing.expectEqualStrings("42B:42A,42B", core.nodeDisplayContent(state.getNode(state.childrenOf(summary).?[0]).?));
}

test "typed queries: ordinary calls through filtered unions retain all function candidates" {
    var state = try document(
        \\import std:text/content as native
        \\type Item { format: () -> String }
        \\type Wrapped { value: Item }
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn display(self: Placed<Wrapped>) -> Item = self.value.value
        \\fn item(label: String) -> Item = Item { format = () |-> label }
        \\page main
        \\  let selected = select<Item>(current_page())
        \\  let filtered = filter((selected | selected) - select<Item>(first(selected)), (item: Placed<Item>) |-> true)
        \\  place_on!(current_page(), native::Text { content = native::TextContent { source = first(filtered).value.format() } })
        \\  place_on!(current_page(), Wrapped { value = item("First") })
        \\  place_on!(current_page(), item("Unused") with { format = () |-> "Second" })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const roots = state.placementRootsOf(state.graph.page_order.items[0]);
    try testing.expectEqualStrings("First", core.nodeDisplayContent(state.getNode(roots[0]).?));
}

test "typed queries: callback candidates respect exact generic input types" {
    var state = try document(
        \\import std:text/content as native
        \\type Item<T> { value: T format: () -> String }
        \\type Summary {}
        \\fn display<T>(self: Placed<Item<T>>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = first(select<Item<String>>(self.document)).value.format() } }
        \\end
        \\fn mutate() -> String
        \\  new_page("Unexpected")
        \\  return "Bad"
        \\end
        \\page main
        \\  place_on!(current_page(), Summary {})
        \\  place_on!(current_page(), Item<Number> { value = 1 format = mutate })
        \\  place_on!(current_page(), Item<String> { value = "Text" format = () |-> "Good" })
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const root = state.placementRootsOf(state.graph.page_order.items[0])[0];
    try testing.expectEqualStrings("Good", core.nodeDisplayContent(state.getNode(state.childrenOf(root).?[0]).?));
}

test "typed queries: display rejects an impure candidate reached through a selection" {
    var state = try document(
        \\import std:text/content as native
        \\type Item { format: () -> String }
        \\type Summary {}
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  return native::Text { content = native::TextContent { source = first(select<Item>(self.document)).value.format() } }
        \\end
        \\fn mutate() -> String
        \\  new_page("Unexpected")
        \\  return "Bad"
        \\end
        \\page main
        \\  place_on!(current_page(), Summary {})
        \\  place_on!(current_page(), Item { format = () |-> "Good" })
        \\  place_on!(current_page(), Item { format = mutate })
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.ImpureDisplayFunction, analyzeGraph(&state));
    try testing.expectEqual(@as(usize, 0), state.graph.page_order.items.len);
}

test "typed queries: recursion through an input callback is rejected before evaluation" {
    var state = try document(
        \\import std:text/content as native
        \\type Item { format: () -> String }
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn recursive() -> String = first(select<Item>(current_document())).value.format()
        \\page main
        \\  place_on!(current_page(), Item { format = recursive })
        \\  place_on!(current_page(), native::Text { content = native::TextContent { source = recursive() } })
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.RecursiveFunction, analyzeGraph(&state));
    try testing.expectEqual(@as(usize, 0), state.graph.page_order.items.len);
}

test "typed queries: captured selections cannot be mutated through stored callbacks" {
    var state = try document(
        \\import std:text/content as native
        \\type Item {}
        \\type Action { run: () -> Selection<Placed<Item>> }
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn display(self: Placed<Action>) -> native::Text = native::Text { content = native::TextContent { source = "Action" } }
        \\fn add!(item: Placed<Item>) -> Void
        \\  place_on!(current_page(), Item {})
        \\end
        \\page main
        \\  first(select<Action>(current_page())).value.run()
        \\  let items = select<Item>(current_page())
        \\  place_on!(current_page(), Action { run = () |-> foreach(items, (item: Placed<Item>) |-> add!(item)) })
        \\  place_on!(current_page(), Item {})
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.InvalidSelectionMutation, analyzeGraph(&state));
}

test "typed queries: fold checks callbacks obtained after the initial accumulator" {
    var state = try document(
        \\import std:text/content as native
        \\type Item { format: () -> String }
        \\type Summary {}
        \\fn display(self: Placed<Item>) -> native::Text = native::Text { content = native::TextContent { source = "Item" } }
        \\fn next(acc: Item, item: Placed<Item>) -> Item
        \\  acc.format()
        \\  return item.value
        \\end
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  let result = fold(select<Item>(self.document), Item { format = () |-> "Good" }, next)
        \\  return native::Text { content = native::TextContent { source = "Summary" } }
        \\end
        \\fn mutate() -> String
        \\  new_page("Unexpected")
        \\  return "Bad"
        \\end
        \\page main
        \\  place_on!(current_page(), Summary {})
        \\  place_on!(current_page(), Item { format = mutate })
        \\  place_on!(current_page(), Item { format = () |-> "Good" })
        \\end
    );
    defer state.deinit();
    try testing.expectError(error.ImpureDisplayFunction, analyzeGraph(&state));
    try testing.expectEqual(@as(usize, 0), state.graph.page_order.items.len);
}

test "typed queries: placement input joins retain late nested callback captures" {
    var state = try document(
        \\import std:text/content as native
        \\type Payload { format: () -> String }
        \\type Entry { payload: Payload }
        \\type Pair {
        \\  first: Entry
        \\  second: Entry
        \\}
        \\type Summary {}
        \\fn display(self: Placed<Entry>) -> native::Text = native::Text { content = native::TextContent { source = self.value.payload.format() } }
        \\fn display(self: Placed<Pair>) -> Group<Entry, Entry> = group(self.value.first, self.value.second)
        \\fn display(self: Placed<Summary>) -> native::Text
        \\  let entries = select<Entry>(self.document)
        \\  let last = fold(entries, Entry { payload = Payload { format = () |-> "Empty" } }, (acc: Entry, item: Placed<Entry>) |-> item.value)
        \\  return native::Text { content = native::TextContent { source = join(entries, ",", (item: Placed<Entry>) |-> item.value.payload.format()) ++ ":" ++ last.payload.format() } }
        \\end
        \\fn entry(label: String, context: Document) -> Entry
        \\  return Entry { payload = Payload { format = () |-> to_string(context.layout_h_center_offset) ++ label } }
        \\end
        \\page summary
        \\  place!(Summary {})
        \\end
        \\page body
        \\  place!(Pair { first = entry("A", current_document()), second = entry("B", current_document()) })
        \\  place!(entry("C", current_document()))
        \\  current_document().layout_h_center_offset = 42
        \\end
    );
    defer state.deinit();
    var graph = try checkedGraph(&state);
    defer graph.deinit();
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    const summary = state.placementRootsOf(state.graph.page_order.items[0])[0];
    const text = state.getNode(state.childrenOf(summary).?[0]).?;
    try testing.expectEqualStrings("42A,42B,42C:42C", core.nodeDisplayContent(text));
}
