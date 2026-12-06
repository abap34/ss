const std = @import("std");
const compiler = @import("compiler");
const layout_testing = @import("layout_testing");
const testing = std.testing;
const core = compiler.core;

fn evaluate(allocator: std.mem.Allocator, source: []const u8) !core.DocumentState {
    var text = try allocator.dupe(u8, source);
    defer allocator.free(text);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, text, "constraints.ss");
    defer syntax.deinit(allocator);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentState(allocator, "constraints.ss", ".", &text, &syntax, &modules);
    errdefer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    // Typed runtime diagnostics remain in the returned state for inspection.
    compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io }) catch |err| {
        if (err != error.DiagnosticsFailed) return err;
    };
    return state;
}

fn explicitRules(allocator: std.mem.Allocator, state: *const core.DocumentState) ![]core.Constraint {
    var rules = std.ArrayList(core.Constraint).empty;
    for (state.constraints.active.items) |rule| {
        if (!rule.default_alignment) try rules.append(allocator, rule);
    }
    return rules.toOwnedSlice(allocator);
}

fn solve(state: *core.DocumentState) !core.layout.Document {
    var pages = try core.prepared.prepare(state.allocator, state);
    defer pages.deinit(state.allocator);
    return core.layout.solveDocument(state, null, .{ .jobs = 1, .measurement_provider = .{ .context = state, .measure = layout_testing.fixedContentMeasurement } });
}

fn countExplicit(state: *const core.DocumentState) usize {
    var count: usize = 0;
    for (state.constraints.active.items) |rule| {
        if (!rule.default_alignment) count += 1;
    }
    return count;
}

fn hasDiagnostic(state: *const core.DocumentState, code: []const u8) bool {
    for (state.diagnostics.entries.items) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.code(), code)) return true;
    }
    return false;
}

test "constraint values that are returned or bound do not register themselves" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn relation(a: Placed<Text>, b: Placed<Text>) -> Constraints
        \\  return (a.left == b.right + 24)
        \\end
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  let f = relation
        \\  let first = f(a, b)
        \\  let rules = constraints(relation(a, b), (f)(a, b), first)
        \\end
    );
    defer state.deinit();
    try testing.expectEqual(@as(usize, 0), countExplicit(&state));
}

test "constraint registration is explicit and a bundle is reusable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn relation<A, B>(a: Placed<A>, b: Placed<B>) -> Constraints
        \\  return (a.left == b.right + 24)
        \\end
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  let rules = constraints(relation(a, b))
        \\  ~ rules
        \\  ~ rules
        \\  ~ constraints()
        \\end
    );
    defer state.deinit();
    try testing.expectEqual(@as(usize, 2), countExplicit(&state));
    for (state.constraints.active.items) |rule| {
        if (rule.default_alignment) continue;
        try testing.expectEqual(@as(f32, 24), rule.offset);
        try testing.expectEqual(state.graph.page_order.items[0], rule.page_id.?);
    }
}

test "the contextual page and current_page denote the same page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\page main
        \\  let item = text!("Item")
        \\  ~ item.left == page.left + 40
        \\  ~ (item.left == current_page().left + 40)
        \\end
    );
    defer state.deinit();
    var previous: ?core.Constraint = null;
    for (state.constraints.active.items) |rule| {
        if (rule.default_alignment) continue;
        if (previous) |other| {
            try testing.expectEqual(other.target_node, rule.target_node);
            try testing.expectEqual(other.target_anchor, rule.target_anchor);
            try testing.expectEqual(other.source.page, rule.source.page);
            try testing.expectEqual(other.offset, rule.offset);
            try testing.expectEqual(other.scope_depth, rule.scope_depth);
            try testing.expectEqual(other.page_id, rule.page_id);
        }
        previous = rule;
    }
    try testing.expectEqual(@as(usize, 2), countExplicit(&state));
}

test "registration infers the page of its placements in document scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\document
        \\  let p = first(pages())
        \\  let item = place!(text("Item"), target = p)
        \\  ~ item.left == p.left + 40
        \\end
        \\page main
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqual(state.graph.page_order.items[0], rules[0].page_id.?);
    try testing.expect(!hasDiagnostic(&state, "ConstraintAcrossPages"));
}

test "registration rejects endpoints on different pages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var page_anchor = try evaluate(arena.allocator(),
        \\document
        \\  let p = new_page("First")
        \\  let q = new_page("Second")
        \\  let item = place!(text("Item"), target = q)
        \\  ~ item.left == p.left + 40
        \\end
    );
    defer page_anchor.deinit();
    try testing.expect(hasDiagnostic(&page_anchor, "ConstraintAcrossPages"));
    try testing.expectEqual(@as(usize, 0), countExplicit(&page_anchor));

    var placements = try evaluate(arena.allocator(),
        \\document
        \\  let p = new_page("First")
        \\  let q = new_page("Second")
        \\  let a = place!(text("A"), target = p)
        \\  let b = place!(text("B"), target = q)
        \\  ~ b.width == a.width
        \\end
    );
    defer placements.deinit();
    try testing.expect(hasDiagnostic(&placements, "ConstraintAcrossPages"));
}

test "a helper called from document scope registers on the page of its placements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn add_page_number!(target: Page) -> Void
        \\  let number = place!(text(to_string(page_index(target))), target = target)
        \\  ~ number.right == target.right - 24
        \\end
        \\document
        \\  foreach(pages(), (p: Page) |-> add_page_number!(p))
        \\end
        \\page one
        \\end
        \\page two
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 2), rules.len);
    for (rules, state.graph.page_order.items) |rule, page| {
        try testing.expectEqual(page, rule.page_id.?);
        try testing.expectEqual(@as(f32, -24), rule.offset);
        try testing.expectEqual(core.ConstraintSource{ .page = .right }, rule.source);
    }
}

test "offsets in relations use left-associative arithmetic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\const gap: Number = 5
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  let c = text!("C")
        \\  let d = text!("D")
        \\  ~ a.left == page.left + 200
        \\  ~ b.left == a.left - 10 + 5
        \\  ~ c.left == a.left - 10 - 5
        \\  ~ d.left == a.left + (10 - gap)
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 4), rules.len);
    try testing.expectEqual(@as(f32, 200), rules[0].offset);
    try testing.expectEqual(@as(f32, -5), rules[1].offset);
    try testing.expectEqual(@as(f32, -15), rules[2].offset);
    try testing.expectEqual(@as(f32, 5), rules[3].offset);
    var layout = try solve(&state);
    defer layout.deinit(state.allocator);
    try testing.expectApproxEqAbs(@as(f32, 195), layout.nodeFrame(rules[1].target_node).?.x, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(@as(f32, 185), layout.nodeFrame(rules[2].target_node).?.x, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(@as(f32, 205), layout.nodeFrame(rules[3].target_node).?.x, core.layout.graph.ConstraintTolerance);
}

test "constraint endpoints are ordinary expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\const inset: Number = 12
        \\fn edge(item: Placed<Text>) -> Anchor = item.right
        \\fn beside(item: Placed<Text>, other: Placed<Text>) -> Void
        \\  let rule = item.left == edge(other) + inset
        \\  ~ rule
        \\end
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  beside(b, a)
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqual(@as(f32, 12), rules[0].offset);
    try testing.expectEqual(core.Anchor.right, rules[0].source.node.anchor);
}

test "a parameter named page shadows the current page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn pin(item: Placed<Text>, page: Page) -> Void
        \\  ~ item.left == page.left + 30
        \\end
        \\document
        \\  let p = first(pages())
        \\  pin(place!(text("Item"), target = p), p)
        \\end
        \\page main
        \\end
    );
    defer state.deinit();
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqual(@as(f32, 30), rules[0].offset);
}

test "width and height relate extents to numbers and to other extents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  ~ a.left == page.left + 40
        \\  ~ b.left == a.right + 20
        \\  ~ a.width == 200
        \\  ~ b.width == a.width * 0.5 + 10
        \\  ~ b.height == page.height / 4
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 5), rules.len);
    try testing.expectEqual(core.ConstraintRole.size, rules[2].role);
    try testing.expectEqual(@as(f32, 200), rules[2].offset);
    try testing.expectEqual(rules[2].target_node, rules[3].extent_node.?);
    try testing.expectEqual(@as(f32, 0.5), rules[3].source_extent_factor);
    try testing.expectEqual(@as(f32, 10), rules[3].offset);
    var layout = try solve(&state);
    defer layout.deinit(state.allocator);
    const a = layout.nodeFrame(rules[2].target_node).?;
    const b = layout.nodeFrame(rules[3].target_node).?;
    try testing.expectApproxEqAbs(@as(f32, 200), a.width, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(@as(f32, 110), b.width, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(@as(f32, 260), b.x, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(core.layout.document.pageFrame.height / 4, b.height, core.layout.graph.ConstraintTolerance);
}

test "constraint updates name a member and relate it like ==" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn card!() -> Placed<Text>
        \\  let item = text!("Card")
        \\  ~ item.left == page.left + 10
        \\  ~ item.width == 300
        \\  return item
        \\end
        \\page main
        \\  let item = card!()
        \\  let other = text!("Other")
        \\  ~!~ item.left == other.right - 10 + 4
        \\  ~!~item.width == other.width
        \\end
    );
    defer state.deinit();
    try testing.expectEqual(@as(usize, 2), state.constraints.updates.items.len);
    const position = state.constraints.updates.items[0];
    try testing.expectEqual(core.ConstraintRole.position, position.role);
    try testing.expectEqual(@as(f32, -6), position.replacement.?.offset);
    const width = state.constraints.updates.items[1];
    try testing.expectEqual(core.ConstraintRole.size, width.role);
    try testing.expectEqual(core.Anchor.right, width.target_anchor);
    try testing.expect(width.replacement.?.extent_node != null);
    for (state.constraints.overridden.items) |rule| try testing.expect(!rule.from_update);
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
}

test "constraint construction has no layout write effect but registration does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var text = try allocator.dupe(u8,
        \\page main
        \\  let item = text!("Item")
        \\  let rules = (item.left == current_page().left + 40)
        \\  ~ rules
        \\end
    );
    defer allocator.free(text);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, text, "effects.ss");
    defer syntax.deinit(allocator);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer modules.deinit();
    var state = try compiler.analysis.buildDocumentState(allocator, "effects.ss", ".", &text, &syntax, &modules);
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    var checked: usize = 0;
    for (graph.units.items) |unit| switch (unit.kind) {
        .page_statement => |statement| switch (statement.index) {
            1 => {
                try testing.expect(!unit.summary.writes_layout_input);
                try testing.expect(!unit.summary.places_objects);
                checked += 1;
            },
            2 => {
                try testing.expect(unit.summary.writes_layout_input);
                try testing.expect(!unit.summary.places_objects);
                checked += 1;
            },
            else => {},
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), checked);
}

test "anchor operators normalize offsets and preserve numeric equality" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\fn relation<A, B>(a: Placed<A>, b: Placed<B>) -> Constraints
        \\  return a.left + 4 == 30 + b.right - 2
        \\end
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  if 2 + 3 == 5
        \\    ~ relation(a, b)
        \\  end
        \\end
    );
    defer state.deinit();
    try testing.expectEqual(@as(usize, 1), countExplicit(&state));
    for (state.constraints.active.items) |rule| {
        if (!rule.default_alignment) try testing.expectEqual(@as(f32, 24), rule.offset);
    }
}

test "a relation value registers on a generated page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\document
        \\  let p = new_page("Generated")
        \\  let a = place!(text("A"), target = p)
        \\  let rule = a.left == p.left + 40
        \\  ~ rule
        \\end
    );
    defer state.deinit();
    const rules = try explicitRules(arena.allocator(), &state);
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqual(state.graph.page_order.items[0], rules[0].page_id.?);
    try testing.expect(!hasDiagnostic(&state, "ConstraintAcrossPages"));
}

fn expectSpanText(source: []const u8, span: ?@FieldType(core.ConstraintSyntax, "target"), expected: []const u8) !void {
    const value = span orelse return error.MissingSpan;
    try testing.expectEqualStrings(expected, source[value.start..value.end]);
}

test "constraint statements expose their written relation as plain source spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = try evaluate(arena.allocator(),
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  ~ a.left == b.right + 24
        \\  ~!~ a.top == page.top + 8
        \\end
    );
    defer state.deinit();
    const source = state.projectSource();
    var added = false;
    var updated = false;
    for (state.constraints.active.items) |rule| {
        if (rule.default_alignment) continue;
        const syntax = state.constraintSyntaxAt(rule.origin) orelse return error.MissingConstraintSyntax;
        switch (rule.target_anchor) {
            .left => {
                try testing.expectEqual(core.ConstraintSyntax.Action.add, syntax.action);
                try expectSpanText(source, syntax.target, "a.left");
                try expectSpanText(source, syntax.source, "b.right");
                try expectSpanText(source, syntax.offset, "+ 24");
                added = true;
            },
            .top => {
                try testing.expectEqual(core.ConstraintSyntax.Action.update, syntax.action);
                try expectSpanText(source, syntax.target, "a.top");
                try expectSpanText(source, syntax.source, "page.top");
                try expectSpanText(source, syntax.offset, "+ 8");
                updated = true;
            },
            else => {},
        }
    }
    try testing.expect(added and updated);
    try testing.expect(state.constraintSyntaxAt(null) == null);
}
