const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const Type = compiler.language.Type;
const testing = std.testing;
const allocation_testing = @import("allocation_testing");

fn document(source: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var text = try allocator.dupe(u8, source);
    defer allocator.free(text);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, text, "execution.ss");
    defer syntax.deinit(allocator);
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer modules.deinit();
    return compiler.analysis.buildDocumentState(allocator, "execution.ss", ".", &text, &syntax, &modules);
}

const CancelRootAnalysis = struct {
    checks: usize = 0,
    limit: usize,

    fn canceled(context: *const anyopaque) bool {
        const self: *CancelRootAnalysis = @ptrCast(@alignCast(@constCast(context)));
        self.checks += 1;
        return self.checks >= self.limit;
    }
};

fn buildGraph(allocator: std.mem.Allocator, state: *core.DocumentState) !void {
    var graph = try compiler.analysis.ExecutionGraph.build(allocator, state, state.declaration_index);
    defer graph.deinit();
    try testing.expect(graph.units.items.len != 0);
}

fn unitReads(unit: compiler.analysis.execution.ExecutionUnit, owner: std.meta.Tag(compiler.analysis.resources.PropertyOwner), key: []const u8) bool {
    for (unit.summary.reads.items) |read| {
        if (read != .property or read.property.owner != owner) continue;
        if (std.mem.eql(u8, read.property.key.displayName() orelse continue, key)) return true;
    }
    return false;
}

const function_source =
    \\fn increment(argument: Number) -> Number
    \\  return argument + 1
    \\end
    \\fn twice(argument: Number) -> Number
    \\  return increment(increment(argument))
    \\end
    \\document
    \\  let seed = 1
    \\  let result = twice(seed)
    \\end
;

test "canceled root analysis releases its storage and can be repeated" {
    var state = try document(function_source);
    defer state.deinit();
    for ([_]usize{ 1, 8, 24 }) |limit| {
        var cancellation = CancelRootAnalysis{ .limit = limit };
        state.runtime.analysis_cancellation = .{ .context = &cancellation, .is_canceled = CancelRootAnalysis.canceled };
        defer state.runtime.analysis_cancellation = null;
        try testing.expectError(error.Canceled, buildGraph(testing.allocator, &state));
        state.runtime.analysis_cancellation = null;
        var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, state.declaration_index);
        defer graph.deinit();
        var found = false;
        for (graph.units.items[1].summary.reads.items) |read| {
            if (read == .variable and std.mem.eql(u8, read.variable.name, "seed")) found = true;
        }
        try testing.expect(found);
    }
}

test "root analysis owns every summary on allocation failure" {
    var state = try document(function_source);
    defer state.deinit();
    try allocation_testing.checkAllAllocationFailures(testing.allocator, buildGraph, .{&state});
}

test "diagnostic analysis leaves pages untouched while evaluation registers ordered pages and origins" {
    var state = try document(
        \\page first
        \\  text!("First")
        \\end
        \\page second
        \\  text!("Second")
        \\end
    );
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const node_count = state.graph.nodes.items.len;
    try testing.expect((try compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, .diagnostics_only)) == null);
    try testing.expectEqual(node_count, state.graph.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), state.graph.page_order.items.len);
    try testing.expectEqual(@as(usize, 0), state.source_map.pages.items.len);
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, .evaluation)).?;
    defer graph.deinit();
    try testing.expectEqual(@as(usize, 2), state.graph.page_order.items.len);
    try testing.expectEqual(@as(usize, 2), state.source_map.pages.items.len);
    for ([_][]const u8{ "first", "second" }, 0..) |name, index| {
        const page_id = state.graph.page_order.items[index];
        try testing.expectEqualStrings(name, state.getNode(page_id).?.name);
        const origin = state.source_map.pages.items[index];
        try testing.expectEqual(page_id, origin.page_id);
        try testing.expectEqualStrings("execution.ss", origin.path);
        try testing.expect(origin.span_end > origin.span_start);
        const unit = graph.units.items[index];
        try testing.expectEqual(page_id, graph.pageNode(unit.kind.page_statement.page));
        try testing.expectEqual(index * 2 + 1, unit.source_order);
    }
}

test "dependency cycle diagnostics retain source locations in both graph construction modes" {
    for ([_]compiler.analysis.AnalysisMode{ .diagnostics_only, .evaluation }) |mode| {
        var state = try document(
            \\page bad
            \\  let target = current_page()
            \\  target.horizontal_center_offset = target.vertical_center_offset + 1
            \\  target.vertical_center_offset = target.horizontal_center_offset + 1
            \\end
        );
        defer state.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.ExecutionDependencyCycle, compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, mode));
        // Building the graph does not change the document; pages are
        // registered only for a graph that can be evaluated.
        try testing.expectEqual(@as(usize, 0), state.graph.page_order.items.len);
        const diagnostic = state.diagnostics.entries.items[state.diagnostics.entries.items.len - 1];
        try testing.expectEqualStrings("ExecutionDependencyCycle", diagnostic.code());
        const origin = diagnostic.origin.?.location().?;
        try testing.expectEqualStrings("execution.ss", origin.path.?);
        try testing.expect(origin.span.end > origin.span.start);
    }
}

test "display expansion cycles retain structural edge reasons after graph teardown" {
    const source =
        \\type Count<T> { amount: Number = count(select<Text>(current_document())) }
        \\page first
        \\  let count = Count<Number> {}
        \\  heading!(to_string(count.amount))
        \\end
        \\page second
        \\  text!("Body")
        \\end
    ;
    for ([_]compiler.analysis.AnalysisMode{ .diagnostics_only, .evaluation }) |mode| {
        var state = try document(source);
        defer state.deinit();
        {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try testing.expectError(error.ExecutionDependencyCycle, compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, mode));
        }
        const diagnostic = state.diagnostics.entries.items[state.diagnostics.entries.items.len - 1];
        try testing.expectEqualStrings("ExecutionDependencyCycle", diagnostic.code());
        const location = diagnostic.origin.?.location().?;
        try testing.expectEqualStrings("execution.ss", location.path.?);
        const message = diagnostic.data.report.message;
        try testing.expect(std.mem.indexOf(u8, message, "via display expansion input") != null);
        try testing.expect(std.mem.indexOf(u8, message, "Placements(") != null);
        try testing.expect(std.mem.indexOf(u8, message, "Variable(") != null);
    }
}

/// `keys` name document settings on the cycle; `resources` are other
/// resource descriptions that each label one edge of it.
fn expectCyclePath(source: []const u8, statements: []const []const u8, keys: []const []const u8) !void {
    return expectCycleResources(source, statements, keys, &.{});
}

fn expectCycleResources(source: []const u8, statements: []const []const u8, keys: []const []const u8, resources: []const []const u8) !void {
    for ([_]compiler.analysis.AnalysisMode{ .diagnostics_only, .evaluation }) |mode| {
        var state = try document(source);
        defer state.deinit();
        {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try testing.expectError(error.ExecutionDependencyCycle, compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, mode));
        }
        // The diagnostic and its complete witness must survive graph storage.
        const diagnostic = state.diagnostics.entries.items[state.diagnostics.entries.items.len - 1];
        try testing.expectEqualStrings("ExecutionDependencyCycle", diagnostic.code());
        const location = diagnostic.origin.?.location().?;
        try testing.expectEqualStrings(statements[0], source[location.span.start..location.span.end]);
        const message = diagnostic.data.report.message;
        try testing.expectEqual(statements.len, std.mem.count(u8, message, " via "));
        for (statements) |statement| {
            const start = std.mem.indexOf(u8, source, statement).?;
            const span = try std.fmt.allocPrint(testing.allocator, "execution.ss:bytes:{d}-{d}", .{ start, start + statement.len });
            defer testing.allocator.free(span);
            // Every member occurs once as a writer and once as a reader.
            try testing.expectEqual(@as(usize, 2), std.mem.count(u8, message, span));
        }
        for (keys) |key| {
            const reason = try std.fmt.allocPrint(testing.allocator, "Property(owner=document, key={s})", .{key});
            defer testing.allocator.free(reason);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, message, reason));
        }
        for (resources) |resource| {
            const reason = try std.fmt.allocPrint(testing.allocator, "via {s}", .{resource});
            defer testing.allocator.free(reason);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, message, reason));
        }
    }
}

test "cycle diagnostics identify the cycle instead of an earlier downstream statement" {
    try expectCyclePath(
        \\document
        \\  let downstream = current_document().horizontal_center_offset
        \\  current_document().horizontal_center_offset = current_document().vertical_center_offset
        \\  current_document().vertical_center_offset = current_document().horizontal_center_offset
        \\end
    , &.{
        "current_document().horizontal_center_offset = current_document().vertical_center_offset",
        "current_document().vertical_center_offset = current_document().horizontal_center_offset",
    }, &.{ "horizontal_center_offset", "vertical_center_offset" });
}

// A setting read before the same unit writes it reads the earlier value, so
// a unit that places values while counting them is the self dependency.
test "cycle diagnostics include the resource of a self dependency" {
    try expectCycleResources(
        \\page main
        \\  let independent = 2
        \\  text!("A")
        \\  text!(to_string(count(select<Text>(current_page()))))
        \\end
    , &.{"text!(to_string(count(select<Text>(current_page()))))"}, &.{}, &.{"Placements(type=Text"});
}

test "cycle diagnostics retain every edge of a longer closed path" {
    try expectCyclePath(
        \\document
        \\  let downstream = current_document().horizontal_center_offset
        \\  let third = current_document().horizontal_center_offset
        \\  current_document().horizontal_center_offset = current_document().vertical_center_offset
        \\  current_document().vertical_center_offset = third
        \\end
    , &.{
        "let third = current_document().horizontal_center_offset",
        "current_document().horizontal_center_offset = current_document().vertical_center_offset",
        "current_document().vertical_center_offset = third",
    }, &.{ "horizontal_center_offset", "vertical_center_offset" });
}

test "nested record anchors depend on both immutable root bindings" {
    var state = try document(
        \\type Inner { item: Placed<Text> }
        \\type Outer { inner: Inner }
        \\page main
        \\  let target = Outer { inner = Inner { item = text!(to_string(current_document().horizontal_center_offset)) } }
        \\  let source = Outer { inner = Inner { item = text!(to_string(current_document().vertical_center_offset)) } }
        \\  ~ target.inner.item.left == source.inner.item.right + 24
        \\end
        \\document
        \\  current_document().horizontal_center_offset = 42
        \\  current_document().vertical_center_offset = 84
        \\end
    );
    defer state.deinit();
    var declarations = try compiler.declarations.build(testing.allocator, &state);
    defer declarations.deinit();
    var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, &declarations);
    defer graph.deinit();
    try testing.expectEqual(@as(usize, 5), graph.units.items.len);
    for ([_][]const u8{ "target", "source" }) |name| {
        var found = false;
        for (graph.units.items[2].summary.reads.items) |read| {
            if (read == .variable and std.mem.eql(u8, read.variable.name, name)) found = true;
        }
        try testing.expect(found);
    }
    for ([_]compiler.analysis.DependencyEdge{
        .{ .from = 3, .to = 0 },
        .{ .from = 4, .to = 1 },
        .{ .from = 0, .to = 2 },
        .{ .from = 1, .to = 2 },
    }) |expected| {
        var found = false;
        for (graph.edges.items) |edge| {
            if (edge.from == expected.from and edge.to == expected.to) found = true;
        }
        try testing.expect(found);
    }
}

// Keep freed allocations mapped but overwrite them, so stale string references
// fail deterministically rather than depending on allocator reuse.
const PoisonAllocator = struct {
    arena: std.heap.ArenaAllocator,

    fn allocator(self: *PoisonAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PoisonAllocator = @ptrCast(@alignCast(ctx));
        return self.arena.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        @memset(memory, 0xa5);
    }
};

test "execution graph owns computed resource names after analyzers and cached summaries are destroyed" {
    var poison = PoisonAllocator{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer poison.arena.deinit();
    // The testing allocator also checks that the graph's string storage is freed.
    for ([_]std.mem.Allocator{ poison.allocator(), testing.allocator }) |allocator| {
        var state = try document(
            \\fn read_offset() -> Number = current_document().layout.center_offset
            \\document
            \\  let first = read_offset()
            \\end
            \\document
            \\  let second = read_offset()
            \\end
            \\document
            \\  current_document().layout.center_offset = 24
            \\end
        );
        defer state.deinit();
        // Synthetic nested paths allocate resource names in dependency analysis.
        // This tests graph ownership before surface field validation.
        var declarations = try compiler.declarations.build(testing.allocator, &state);
        defer declarations.deinit();
        var graph = try compiler.analysis.ExecutionGraph.build(allocator, &state, &declarations);
        defer graph.deinit();
        try testing.expectEqual(@as(usize, 3), graph.units.items.len);
        for (graph.units.items[0..2]) |unit| {
            var found = false;
            for (unit.summary.reads.items) |resource| {
                if (resource == .property and resource.property.owner == .document) {
                    if (resource.property.key.displayName()) |name| {
                        if (std.mem.eql(u8, name, "layout.center_offset")) found = true;
                    }
                }
            }
            try testing.expect(found);
        }
        for ([_]compiler.analysis.DependencyEdge{ .{ .from = 2, .to = 0 }, .{ .from = 2, .to = 1 } }) |expected| {
            var found = false;
            for (graph.edges.items) |edge| {
                if (edge.from == expected.from and edge.to == expected.to) found = true;
            }
            try testing.expect(found);
        }
    }
}

test "execution graph rejects recursion even when called without termination checking" {
    const cases = [_][]const u8{
        "fn recurse() -> Number = recurse()",
        "fn recurse() -> Number = indirect()\nfn indirect() -> Number = recurse()",
        "fn recurse() -> Number\n  let callback = () |-> recurse()\n  return callback()\nend",
        "fn recurse() -> Number = (() |-> recurse())()",
        "type Box { value: Number }\nfn recurse() -> Number\n  let box = Box { value = recurse() }\n  return box.value\nend",
        "fn empty() -> Number? = none\nfn recurse() -> Number = empty() ?? recurse()",
        "type Box { value: Number }\nfn recurse() -> Number\n  let box = Box { value = 0 } with { value = recurse() }\n  return box.value\nend",
    };
    for (cases) |functions| {
        const source = try std.fmt.allocPrint(testing.allocator, "{s}\npage main\n  let value = recurse()\nend", .{functions});
        defer testing.allocator.free(source);
        var state = try document(source);
        defer state.deinit();
        var declarations = try compiler.declarations.build(testing.allocator, &state);
        defer declarations.deinit();
        // The roots analysis finds the recursion even when the declarations
        // were not checked.
        try testing.expectError(error.RecursiveFunction, compiler.analysis.ExecutionGraph.build(testing.allocator, &state, &declarations));
        const diagnostic = state.diagnostics.entries.items[state.diagnostics.entries.items.len - 1];
        try testing.expectEqualStrings("RecursiveFunction", diagnostic.code());
        const location = diagnostic.origin.?.location().?;
        try testing.expectEqualStrings("execution.ss", location.path.?);
        try testing.expect(location.span.end > location.span.start);
    }
}

test "effect analysis preserves dependencies through a long finite call chain" {
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    for (0..100) |index| {
        try source.writer.print("fn helper{d}() -> Number = helper{d}()\n", .{ index, index + 1 });
    }
    try source.writer.writeAll("fn helper100() -> Number = current_document().width\npage main\n  let value = helper0()\nend");
    var state = try document(source.written());
    defer state.deinit();
    var declarations = try compiler.declarations.build(testing.allocator, &state);
    defer declarations.deinit();
    var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, &declarations);
    defer graph.deinit();
    for (graph.units.items) |unit| {
        for (unit.summary.reads.items) |read| {
            if (read == .property and read.property.owner == .document) {
                if (read.property.key.displayName()) |name| {
                    if (std.mem.eql(u8, name, "width")) return;
                }
            }
        }
    }
    return error.MissingDependency;
}

fn expectOwnedDiagnostic(source: []const u8, expected_code: []const u8, expected_message: []const u8) !void {
    var analysis_storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer analysis_storage.deinit();
    // Document diagnostics use a freeing allocator, independently of the
    // temporary analysis storage.
    var state = try document(source);
    defer state.deinit();
    if (compiler.analysis.analyzeDocumentStateWithMode(analysis_storage.allocator(), &state, .diagnostics_only)) |graph| {
        if (graph) |value| {
            var owned = value;
            owned.deinit();
        }
        return error.ExpectedDiagnostic;
    } else |_| {}
    for (state.diagnostics.entries.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.code(), expected_code)) continue;
        switch (diagnostic.data) {
            .report => |data| try testing.expectEqualStrings(expected_message, data.message),
            .recursive_function => |data| try testing.expectEqualStrings(expected_message, data.function_name),
            else => return error.UnexpectedDiagnosticPayload,
        }
        return;
    }
    return error.ExpectedDiagnostic;
}

test "validation diagnostics own messages independently of analysis storage" {
    try expectOwnedDiagnostic(
        \\import std:assets using { read_text }
        \\type Label {}
        \\fn display(self: Placed<Label>) -> Text = text(read_text("missing.txt"))
        \\page main
        \\  place!(Label {})
        \\end
    , "ImpureDisplayFunction", "display functions must be pure and read-only, including indirect calls");
    try expectOwnedDiagnostic(
        \\type Holder { title: String }
        \\page main
        \\  let item = Holder { title = "A" } with { missing = "B" }
        \\end
    , "UnknownField", "type 'Holder' has no field 'missing'");
    try expectOwnedDiagnostic(
        \\type Label {}
        \\fn label() -> String = label()
        \\fn display(self: Placed<Label>) -> Text = text(label())
        \\page main
        \\  place!(Label {})
        \\end
    , "RecursiveFunction", "label");
}

test "call analysis limit diagnostics survive temporary analysis storage" {
    var source = std.ArrayList(u8).empty;
    defer source.deinit(testing.allocator);
    for (0..130) |i| {
        const line = try std.fmt.allocPrint(testing.allocator, "fn f{d}() -> Number = f{d}()\n", .{ i, i + 1 });
        defer testing.allocator.free(line);
        try source.appendSlice(testing.allocator, line);
    }
    try source.appendSlice(testing.allocator, "fn f130() -> Number = 0\npage main\nlet value = f0()\nend\n");
    try expectOwnedDiagnostic(source.items, "FunctionAnalysisLimitExceeded", "cannot establish termination within the function analysis depth limit");
}

test "dependency summary deduplication preserves overlapping resources in either order" {
    const deps = compiler.analysis.interp.access;
    const text_type = Type.recordType("Text").inModule(1);
    const typed: deps.Resource = .{ .objects = .{ .input_type = text_type } };
    const placed: deps.Resource = .{ .objects = .{ .input_type = text_type, .placement = .exact(1, &.{}) } };
    const pairs = [_][2]deps.Resource{
        .{ deps.Resource.makeProperty(.{ .page = null }, "horizontal_center_offset"), deps.Resource.makeProperty(.any, "horizontal_center_offset") },
        .{ deps.Resource.makeProperty(.document, "horizontal_center_offset"), deps.Resource.makeProperty(.document, null) },
        .{ typed, .{ .objects = .{} } },
        .{ placed, typed },
        .{ deps.Resource.makePages(1), deps.Resource.makePages(null) },
        .{ deps.Resource.makeVariable(.{ .page = 1 }, "item"), deps.Resource.makeVariable(.any, "item") },
    };
    for (pairs) |pair| for ([_]bool{ false, true }) |reverse| {
        const first = pair[@intFromBool(reverse)];
        const second = pair[1 - @as(usize, @intFromBool(reverse))];
        try testing.expect(first.intersects(second));
        try testing.expect(!first.eql(second));
        var summary = deps.AccessSummary.init(testing.allocator);
        defer summary.deinit();
        try summary.addSelectionRead(first);
        try summary.addSelectionRead(second);
        try summary.addSelectionRead(first);
        try summary.addWrite(first);
        try summary.addWrite(second);
        try summary.addWrite(second);
        try testing.expectEqual(@as(usize, 2), summary.reads.items.len);
        try testing.expectEqual(@as(usize, 2), summary.writes.items.len);
        try testing.expectEqual(@as(usize, 2), summary.selection_reads.items.len);
    };
    const name = try testing.allocator.dupe(u8, "Text");
    defer testing.allocator.free(name);
    const allocated: deps.Resource = .{ .objects = .{ .input_type = Type.recordType(name).inModule(1) } };
    try testing.expect(allocated.eql(typed));
    const other_module: deps.Resource = .{ .objects = .{ .input_type = Type.recordType("Text").inModule(2) } };
    try testing.expect(!allocated.intersects(other_module));
}

test "execution graph owns typed display summaries after temporary analysis storage is destroyed" {
    var poison = PoisonAllocator{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer poison.arena.deinit();
    for ([_]std.mem.Allocator{ poison.allocator(), testing.allocator }) |allocator| {
        var state = try document(
            \\type Label {}
            \\fn display(self: Placed<Label>) -> Text
            \\  return text(to_string(self.document.horizontal_center_offset))
            \\end
            \\page main
            \\  place!(Label {})
            \\end
            \\document
            \\  current_document().horizontal_center_offset = 42
            \\end
        );
        defer state.deinit();
        // Build display plans first, then inspect a graph whose temporary
        // summary allocations have already been freed and overwritten.
        try compiler.analysis.analyzeDocumentState(testing.allocator, &state);
        var graph = try compiler.analysis.ExecutionGraph.build(allocator, &state, state.declaration_index);
        defer graph.deinit();
        var found = false;
        for (graph.units.items, 0..) |unit, index| {
            if (unit.kind != .display) continue;
            for (unit.summary.reads.items) |resource| {
                if (resource != .property) continue;
                const name = resource.property.key.displayName() orelse continue;
                if (!std.mem.eql(u8, name, "horizontal_center_offset")) continue;
                found = true;
                var found_edge = false;
                for (graph.edges.items) |edge| {
                    if (edge.to == index and graph.units.items[edge.from].kind == .document_statement) found_edge = true;
                }
                try testing.expect(found_edge);
            }
        }
        try testing.expect(found);
    }
}

const closure_source =
    \\type Action { target: Document read: () -> Number }
    \\fn make(argument: Document, seed: Number = argument.horizontal_center_offset) -> Action
    \\  let reader = () |-> seed
    \\  if true
    \\    return Action { target = argument, read = reader }
    \\  else
    \\    return Action { target = argument, read = () |-> argument.horizontal_center_offset }
    \\  end
    \\end
    \\fn invoke(action: Action) -> Number = action.read()
    \\document
    \\  let action = make(current_document())
    \\  let value = invoke(action)
    \\end
;

test "defaults, records and closures read their captured settings at every allocation failure" {
    var state = try document(closure_source);
    defer state.deinit();
    {
        var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, state.declaration_index);
        defer graph.deinit();
        // The default argument reads the setting where the action is made.
        try testing.expect(unitReads(graph.units.items[0], .document, "horizontal_center_offset"));
    }
    try allocation_testing.checkAllAllocationFailures(testing.allocator, buildGraph, .{&state});
}

test "constant closures and their captured records keep their facts in every activation" {
    var state = try document(
        \\type Choice { enabled: Bool = true }
        \\type Captured { choice: Choice = Choice {} }
        \\fn make(value: Captured) -> () -> Bool = () |-> value.choice.enabled
        \\const choose: () -> Bool = make(Captured {})
        \\fn apply!() -> Void
        \\  if choose()
        \\    current_document().horizontal_center_offset = 12
        \\  end
        \\end
        \\document
        \\  apply!()
        \\  apply!()
        \\end
    );
    defer state.deinit();
    var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, state.declaration_index);
    defer graph.deinit();
    for (graph.units.items[0..2]) |unit| {
        var found = false;
        for (unit.summary.writes.items) |write| {
            if (write == .property and write.property.owner == .document) found = true;
        }
        try testing.expect(found);
    }
    try allocation_testing.checkAllAllocationFailures(testing.allocator, buildGraph, .{&state});
}

test "recursive constants terminate without a value" {
    var state = try document(
        \\type Choice { enabled: Bool }
        \\const choice: Choice = choice
        \\document
        \\  let a = choice.enabled
        \\end
    );
    defer state.deinit();
    for (0..2) |_| try buildGraph(testing.allocator, &state);
}

test "a closure applied on another page reads the variables of the page that made it" {
    var state = try document(
        \\type Action { run: () -> String }
        \\fn display(self: Placed<Action>) -> Text = text("Action")
        \\page first
        \\  let title = "A"
        \\  place!(Action { run = () |-> title })
        \\end
        \\page second
        \\  let label = first(select<Action>(current_document())).value.run()
        \\end
    );
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, .evaluation)).?;
    defer graph.deinit();
    var reader: ?usize = null;
    var writer: ?usize = null;
    for (graph.units.items, 0..) |unit, index| {
        if (unit.kind != .page_statement) continue;
        const page = unit.kind.page_statement.page;
        if (page == 0 and unit.kind.page_statement.index == 0) writer = index;
        if (page == 1) reader = index;
    }
    var found = false;
    for (graph.units.items[reader.?].summary.reads.items) |read| {
        if (read == .variable and std.mem.eql(u8, read.variable.name, "title")) {
            try testing.expect(read.variable.scope.eql(.{ .page = 0 }));
            found = true;
        }
    }
    try testing.expect(found);
    for (graph.edges.items) |edge| {
        if (edge.from == writer.? and edge.to == reader.?) return;
    }
    return error.MissingDependency;
}

test "a function and a constant that select placements see those of later pages" {
    var state = try document(
        \\type Action { run: () -> String }
        \\fn display(self: Placed<Action>) -> Text = text("Action")
        \\fn chosen() -> String = first(select<Action>(current_document())).value.run()
        \\const reader: () -> String = () |-> chosen()
        \\page first
        \\  let direct = chosen()
        \\  let indirect = reader()
        \\end
        \\page second
        \\  let title = "A"
        \\  place!(Action { run = () |-> title })
        \\end
    );
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(arena.allocator(), &state, .evaluation)).?;
    defer graph.deinit();
    var readers: usize = 0;
    for (graph.units.items) |unit| {
        if (unit.kind != .page_statement or unit.kind.page_statement.page != 0) continue;
        for (unit.summary.reads.items) |read| {
            if (read != .variable or !std.mem.eql(u8, read.variable.name, "title")) continue;
            try testing.expect(read.variable.scope.eql(.{ .page = 1 }));
            readers += 1;
            break;
        }
    }
    try testing.expectEqual(2, readers);
}

test "a record that sets a field leaves the defaults of its type alone" {
    var state = try document(
        \\type Choice { enabled: Bool = true name: String = "choice" }
        \\type Captured { choice: Choice = Choice {} }
        \\fn apply!(value: Captured) -> Void
        \\  if value.choice.enabled
        \\    current_document().horizontal_center_offset = 12
        \\  end
        \\end
        \\document
        \\  apply!(Captured {})
        \\  apply!(Captured { choice = Choice { enabled = false } })
        \\  apply!(Captured { choice = Choice { name = "named" } })
        \\  apply!(Captured {})
        \\end
    );
    defer state.deinit();
    var graph = try compiler.analysis.ExecutionGraph.build(testing.allocator, &state, state.declaration_index);
    defer graph.deinit();
    for (graph.units.items[0..4], [_]bool{ true, false, true, true }) |unit, expected| {
        var writes = false;
        for (unit.summary.writes.items) |write| {
            if (write == .property and write.property.owner == .document) writes = true;
        }
        try testing.expectEqual(expected, writes);
    }
}
