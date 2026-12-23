const document_testing = @import("document_testing");
const std = @import("std");
const allocation_testing = @import("allocation_testing");
const ast = @import("ast");
const core = @import("core");
const utils = @import("utils");

const testing = std.testing;

test "constraint sources distinguish page anchors node identifiers and node anchors" {
    const sources = [_]core.ConstraintSource{
        .{ .page = .left },
        .{ .page = .right },
        .{ .node = .{ .node_id = 0, .anchor = .left } },
        .{ .node = .{ .node_id = 0, .anchor = .right } },
        .{ .node = .{ .node_id = 1, .anchor = .left } },
    };
    for (sources, 0..) |left, left_index| {
        for (sources, 0..) |right, right_index| {
            try testing.expectEqual(left_index == right_index, left.eql(right));
        }
    }
}

fn initEmptyDocumentState() !core.DocumentState {
    return initEmptyDocumentStateWithAllocator(testing.allocator);
}

fn initEmptyDocumentStateWithAllocator(allocator: std.mem.Allocator) !core.DocumentState {
    const asset_base_dir = try allocator.dupe(u8, ".");
    errdefer allocator.free(asset_base_dir);
    const project_path = try allocator.dupe(u8, "unit-test.ss");
    errdefer allocator.free(project_path);
    const project_source = try allocator.dupe(u8, "");
    errdefer allocator.free(project_source);
    return try core.DocumentState.init(allocator, asset_base_dir, project_path, project_source, ast.Module.init());
}

test "document state spec: initialization preserves ownership on allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var state = try initEmptyDocumentStateWithAllocator(allocator);
            defer state.deinit();
        }
    }.run, .{});
}

fn appendSparseSourceModule(state: *core.DocumentState, id: core.SourceModuleId) !void {
    const spec = try testing.allocator.dupe(u8, "sparse-module");
    errdefer testing.allocator.free(spec);
    const source = try testing.allocator.dupe(u8, "");
    errdefer testing.allocator.free(source);
    const line_index = try utils.source.LineIndex.init(testing.allocator, source);
    errdefer line_index.deinit(testing.allocator);
    try state.modules.entries.append(testing.allocator, .{
        .id = id,
        .kind = .library,
        .spec = spec,
        .path = null,
        .source = source,
        .line_index = line_index,
        .syntax = ast.Module.init(),
        .implicit_import_ids = .empty,
        .resolved_import_ids = .empty,
    });
}

fn expectConstraint(
    state: *const core.DocumentState,
    target_node: core.NodeId,
    target_anchor: core.Anchor,
    role: core.ConstraintRole,
    from_update: bool,
) !void {
    for (state.constraints.active.items) |constraint| {
        if (constraint.target_node != target_node or constraint.target_anchor != target_anchor) continue;
        if (constraint.role != role or constraint.from_update != from_update) continue;
        return;
    }
    return error.TestExpectedConstraint;
}

test "document state spec: module lookup supports indexed and sparse identifiers" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    try testing.expectEqual(state.modules.project_id, state.moduleById(state.modules.project_id).?.id);

    const sparse_id: core.SourceModuleId = 7;
    try appendSparseSourceModule(&state, sparse_id);

    try testing.expectEqual(sparse_id, state.moduleById(sparse_id).?.id);
    try testing.expectEqual(sparse_id, state.moduleByIdMutable(sparse_id).?.id);
    try testing.expectEqual(@as(?*const core.SourceModule, null), state.moduleById(1));
    try testing.expectEqual(@as(?*core.SourceModule, null), state.moduleByIdMutable(1));
}

test "document state spec: constraint failure recording preserves allocation failures" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });

    const constraint = core.Constraint{
        .target_node = state.graph.document_id,
        .target_anchor = .left,
        .source = .{ .page = .left },
        .offset = 0,
    };
    try testing.expectError(
        error.OutOfMemory,
        state.diagnostics.noteConstraintFailureDetailed(failing.allocator(), state.graph.document_id, constraint, null, .conflict, .anchor_value_conflict, null, null, null),
    );
    try testing.expectEqual(@as(usize, 0), state.diagnostics.constraint_failures.items.len);
}

test "document state spec: pages are ordered document children with one-based page indexes" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const first = try state.addPage("First");
    const second = try state.addPage("Second");

    try testing.expectEqual(@as(usize, 2), state.pageCount());
    try testing.expectEqual(first, state.graph.page_order.items[0]);
    try testing.expectEqual(second, state.graph.page_order.items[1]);
    try testing.expectEqual(@as(usize, 1), state.pageIndexOf(first));
    try testing.expectEqual(@as(usize, 2), state.pageIndexOf(second));

    const document_children = state.childrenOf(state.graph.document_id).?;
    try testing.expectEqual(@as(usize, 2), document_children.len);
    try testing.expectEqual(first, document_children[0]);
    try testing.expectEqual(second, document_children[1]);
}

fn placementInput(allocator: std.mem.Allocator) !core.Value {
    const ty = try ast.Type.recordType("Labeled").inModule(7).withArguments(allocator, &.{ast.Type.number});
    var record = core.RecordValue.init(ty);
    errdefer record.deinit(allocator);
    try record.append(allocator, .{ .name = "label", .value = .{ .string = "Count" } });
    try record.append(allocator, .{ .name = "value", .value = .{ .number = 3 } });
    return .{ .record = record };
}

test "document state spec: repeated input registration creates independent placements before display" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const first_page = try state.addPage("First");
    const second_page = try state.addPage("Second");
    const ids = blk: {
        var input = try placementInput(testing.allocator);
        defer input.deinit(testing.allocator);
        break :blk [_]core.NodeId{
            try state.registerPlacement(first_page, input, null),
            try state.registerPlacement(first_page, input, null),
            try state.registerPlacement(second_page, input, null),
        };
    };

    try testing.expect(ids[0] != ids[1] and ids[1] != ids[2]);
    try testing.expectEqualSlices(core.NodeId, ids[0..2], state.placementRootsOf(first_page));
    try testing.expectEqualSlices(core.NodeId, ids[2..], state.placementRootsOf(second_page));
    for (ids, [_]core.NodeId{ first_page, first_page, second_page }) |id, page_id| {
        const node = state.getNode(id).?;
        const input = node.placement.?.value.record;
        try testing.expectEqual(@as(?u32, 7), input.ty.nominal_module_id);
        try testing.expectEqualStrings("Labeled", input.ty.type_name.?);
        try testing.expectEqual(ast.Type.Kind.number, input.ty.arguments[0].kind);
        try testing.expectEqualStrings("Count", input.field("label").?.string);
        try testing.expectEqual(@as(f32, 3), input.field("value").?.number);
        try testing.expectEqual(page_id, node.placement.?.parent_id);
        try testing.expectEqual(page_id, state.parentPageOf(id).?);
        try testing.expectEqual(page_id, state.layoutPageOf(id).?);
        try testing.expect(core.nodePayloadKind(node) == null);
        try testing.expect(core.nodeContent(node) == null);
    }
}

test "document state spec: placement children have one direct parent and inherit page ownership" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    const parent = try state.registerPlacement(page, input, null);
    const first = try state.registerPlacement(parent, input, null);
    const second = try state.registerPlacement(parent, input, null);
    const grandchild = try state.registerPlacement(first, input, null);

    try testing.expectEqualSlices(core.NodeId, &.{parent}, state.childrenOf(page).?);
    try testing.expectEqualSlices(core.NodeId, &.{parent}, state.placementRootsOf(page));
    try testing.expectEqualSlices(core.NodeId, &.{ first, second }, state.childrenOf(parent).?);
    try testing.expectEqualSlices(core.NodeId, &.{grandchild}, state.childrenOf(first).?);
    for ([_]core.NodeId{ parent, first, second, grandchild }) |id| {
        try testing.expectEqual(page, state.parentPageOf(id).?);
        try testing.expectEqual(page, state.layoutPageOf(id).?);
    }
    try testing.expectEqual(first, state.getNode(grandchild).?.placement.?.parent_id);
    try state.validatePageLocalLayout();
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);

    try state.addContainment(parent, first);
    try testing.expectEqualSlices(core.NodeId, &.{ first, second }, state.childrenOf(parent).?);
    try testing.expectError(error.DuplicateObjectParent, state.addContainment(second, first));
    try testing.expectError(error.DuplicateObjectParent, state.addContainment(page, first));
}

test "document state spec: registration order does not reorder authored placement roots or display children" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    state.graph.composition_cursor = .{ .source_order = 30 };
    const last = try state.registerPlacement(page, input, null);
    state.graph.composition_cursor = .{ .source_order = 10 };
    const first = try state.registerPlacement(page, input, null);
    const next = try state.registerPlacement(page, input, null);
    try testing.expectEqualSlices(core.NodeId, &.{ first, next, last }, state.placementRootsOf(page));
    try testing.expectEqualSlices(core.NodeId, &.{ first, next, last }, state.childrenOf(page).?);

    state.graph.composition_cursor = .{ .source_order = 90 };
    const first_child = try state.registerPlacement(first, input, null);
    state.graph.composition_cursor = .{ .source_order = 5 };
    const next_child = try state.registerPlacement(first, input, null);
    try testing.expectEqualSlices(core.NodeId, &.{ first_child, next_child }, state.childrenOf(first).?);
    try testing.expectEqual(@as(usize, 0), state.graph.composition_cursor.?.sequence);
}

test "document state spec: registration rejects invalid parents without allocating a placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const count = state.nodeCount();
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    try testing.expectError(error.UnknownNode, state.registerPlacement(999, input, null));
    try testing.expectError(error.InvalidPlacementParent, state.registerPlacement(state.graph.document_id, input, null));
    try testing.expectError(error.InvalidValueTag, state.registerPlacement(page, .void, null));
    try testing.expectEqual(count, state.nodeCount());
}

fn exercisePlacementRegistration(allocator: std.mem.Allocator) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(allocator);
    defer input.deinit(allocator);
    var parent = page;
    for (0..4) |index| {
        state.graph.composition_cursor = .{ .source_order = index };
        const count = state.nodeCount();
        const next_id = state.graph.next_id;
        const ownership_count = state.graph.direct_page_ownership.items.len;
        const children_count = if (state.childrenOf(parent)) |children| children.len else 0;
        const roots_count = state.placementRootsOf(page).len;
        const id = state.registerPlacement(parent, input, .{ .path = "input.ss", .label = "item" }) catch |err| {
            try testing.expectEqual(count, state.nodeCount());
            try testing.expectEqual(next_id, state.graph.next_id);
            try testing.expectEqual(ownership_count, state.graph.direct_page_ownership.items.len);
            try testing.expectEqual(children_count, if (state.childrenOf(parent)) |children| children.len else @as(usize, 0));
            try testing.expectEqual(roots_count, state.placementRootsOf(page).len);
            try testing.expectEqual(@as(usize, 0), state.graph.composition_cursor.?.sequence);
            return err;
        };
        try testing.expectEqualStrings("input.ss", state.getNode(id).?.origin.?.path.?);
        if (index == 1) parent = id;
    }
}

test "document state spec: placement registration preserves ownership and graph on allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exercisePlacementRegistration, .{});
}

fn exerciseGroupAdoption(allocator: std.mem.Allocator) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(allocator);
    defer input.deinit(allocator);
    const a = try state.registerPlacement(page, input, null);
    const b = try state.registerPlacement(page, input, null);
    state.graph.composition_cursor = .{ .source_order = 10 };
    const next_id = state.graph.next_id;
    const ownership_count = state.graph.direct_page_ownership.items.len;
    const g = state.adoptGroup(page, &.{ b, a }, .horizontal, 48, .{ .path = "group.ss" }) catch |err| {
        try testing.expectEqual(next_id, state.graph.next_id);
        try testing.expectEqual(ownership_count, state.graph.direct_page_ownership.items.len);
        try testing.expectEqualSlices(core.NodeId, &.{ a, b }, state.childrenOf(page).?);
        try testing.expectEqualSlices(core.NodeId, &.{ a, b }, state.placementRootsOf(page));
        try testing.expectEqual(page, state.getNode(a).?.placement.?.parent_id);
        try testing.expectEqual(page, state.getNode(b).?.placement.?.parent_id);
        try testing.expectEqual(@as(usize, 0), state.graph.composition_cursor.?.sequence);
        return err;
    };
    try testing.expectEqual(next_id, g);
    try testing.expectEqual(@as(f32, 48), state.getNode(g).?.placement.?.value.group.gap);
    try testing.expectEqualSlices(core.NodeId, &.{ b, a }, state.childrenOf(g).?);
    try testing.expectEqualSlices(core.NodeId, &.{g}, state.childrenOf(page).?);
    try testing.expectEqualSlices(core.NodeId, &.{ a, b, g }, state.placementRootsOf(page));
    try testing.expectEqual(g, state.getNode(a).?.placement.?.parent_id);
    try testing.expectEqual(g, state.getNode(b).?.placement.?.parent_id);
    try testing.expectEqual(page, state.getNode(a).?.placement.?.page_id);
}

test "document state spec: group adoption publishes structure atomically on allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseGroupAdoption, .{});
}

test "document state spec: group adoption rejects aliases, existing parents and cross-page children" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const other = try state.addPage("Other");
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    const a = try state.registerPlacement(page, input, null);
    const b = try state.registerPlacement(other, input, null);
    const next_id = state.graph.next_id;
    try testing.expectError(error.InvalidGroupSplit, state.adoptGroup(page, &.{a}, .horizontal, -1, null));
    try testing.expectError(error.InvalidGroupSplit, state.adoptGroup(page, &.{a}, .horizontal, std.math.inf(f32), null));
    try testing.expectError(error.DuplicateGroupChild, state.adoptGroup(page, &.{ a, a }, .overlay, 32, null));
    try testing.expectError(error.CrossPageGroup, state.adoptGroup(page, &.{ a, b }, .overlay, 32, null));
    try testing.expectEqual(next_id, state.graph.next_id);
    const group = try state.adoptGroup(page, &.{a}, .overlay, 32, null);
    try testing.expectError(error.DuplicatePlacementParent, state.adoptGroup(page, &.{a}, .overlay, 32, null));
    const outer = try state.adoptGroup(page, &.{group}, .overlay, 32, null);
    try testing.expectEqual(outer, state.getNode(group).?.placement.?.parent_id);
    const empty = try state.adoptGroup(page, &.{}, .overlay, 32, null);
    try testing.expectEqual(@as(usize, 0), state.childrenOf(empty).?.len);
}

test "document state spec: containment is idempotent for the same parent-child pair" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "title", .text, "Hello");
    try state.addContainment(page, object);
    try state.addContainment(page, object);

    const children = state.childrenOf(page).?;
    try testing.expectEqual(@as(usize, 1), children.len);
    try testing.expectEqual(object, children[0]);
    try testing.expectEqual(page, state.parentPageOf(object).?);
    try testing.expectEqual(page, state.layoutPageOf(object).?);
}

test "document state spec: page-local validation reports cross-page constraints" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const first = try state.addPage("First");
    const second = try state.addPage("Second");
    const target = try document_testing.native(&state, first, "target", .text, "Target");
    const source = try document_testing.native(&state, second, "source", .text, "Source");

    try state.constraints.addAnchor(state.allocator, target, .top, .{ .node = .{ .node_id = source, .anchor = .top } }, 0, .{ .label = "cross-page" });
    try state.validatePageLocalLayout();

    try expectDiagnosticCode(&state, "ConstraintAcrossPages:");
}

test "document state spec: constraints entering layout have finite offsets" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try testing.expectError(error.NonFiniteConstraintOffset, state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, std.math.inf(f32), null));
    try testing.expectError(error.NonFiniteConstraintOffset, state.constraints.addUpdate(state.allocator, object, .left, .position, 0, .{ .page = .left }, std.math.nan(f32), null));
    try state.constraints.active.append(state.allocator, .{ .target_node = object, .target_anchor = .left, .source = .{ .page = .left }, .offset = std.math.nan(f32) });
    try state.validatePageLocalLayout();
    try expectDiagnosticCode(&state, "NonFiniteNumber:");
}

test "document state spec: position updates replace deeper constraints across anchors on the same axis" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addAnchorAtScope(state.allocator, object, .center_x, .{ .page = .center_x }, 0, .{ .label = "component-center" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, 240, .{ .label = "component-width" }, 1);
    try state.constraints.addUpdate(state.allocator, object, .left, .position, 0, .{ .page = .left }, 80, .{ .label = "page-left" });

    try core.constraint_updates.resolve(&state);

    try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
    try testing.expectEqual(@as(usize, 1), state.constraints.overridden.items.len);
    try testing.expectEqual(core.Anchor.center_x, state.constraints.overridden.items[0].target_anchor);
    try testing.expectEqual(core.ConstraintRole.size, state.constraints.active.items[0].role);
    try testing.expectEqual(core.Anchor.left, state.constraints.active.items[1].target_anchor);
    try testing.expect(state.constraints.active.items[1].from_update);
}

test "document state spec: group position updates replace external placement of descendants" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const rule = try document_testing.native(&state, page, "rule", .text, "");
    const inner = try document_testing.group(&state, page, &.{ title, rule }, .{ .label = "inner-group" });
    const root = try document_testing.group(&state, page, &.{inner}, .{ .label = "root-group" });

    try state.constraints.addAnchorAtScope(state.allocator, title, .left, .{ .page = .left }, 72, .{ .label = "component-left" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, title, .top, .{ .page = .top }, -100, .{ .label = "component-top" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, title, .right, .{ .node = .{ .node_id = title, .anchor = .left } }, 240, .{ .label = "component-width" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, rule, .left, .{ .node = .{ .node_id = title, .anchor = .left } }, 0, .{ .label = "component-align" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, rule, .top, .{ .node = .{ .node_id = title, .anchor = .bottom } }, -30, .{ .label = "component-rule" }, 1);
    try state.constraints.addUpdate(state.allocator, root, .left, .position, 0, .{ .page = .left }, 180, .{ .label = "caller-left" });
    try state.constraints.addUpdate(state.allocator, root, .top, .position, 0, .{ .page = .top }, -140, .{ .label = "caller-top" });

    try core.constraint_updates.resolve(&state);

    try testing.expectEqual(@as(usize, 5), state.constraints.active.items.len);
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
    try testing.expectEqualStrings("component-left", state.constraints.overridden.items[0].origin.?.label.?);
    try testing.expectEqualStrings("component-top", state.constraints.overridden.items[1].origin.?.label.?);
    try expectConstraint(&state, title, .right, .size, false);
    try expectConstraint(&state, rule, .left, .position, false);
    try expectConstraint(&state, rule, .top, .position, false);
    try expectConstraint(&state, root, .left, .position, true);
    try expectConstraint(&state, root, .top, .position, true);
}

test "document state spec: overlapping group and descendant updates use scope and source order" {
    var later_descendant = try initEmptyDocumentState();
    defer later_descendant.deinit();

    const first_page = try later_descendant.addPage("Page");
    const first_child = try document_testing.native(&later_descendant, first_page, "child", .text, "Child");
    const first_group = try document_testing.group(&later_descendant, first_page, &.{first_child}, .{ .label = "group" });
    try later_descendant.constraints.addUpdate(later_descendant.allocator, first_group, .left, .position, 0, .{ .page = .left }, 100, .{ .label = "group-first" });
    try later_descendant.constraints.addUpdate(later_descendant.allocator, first_child, .left, .position, 0, .{ .page = .left }, 160, .{ .label = "child-last" });

    try core.constraint_updates.resolve(&later_descendant);

    try testing.expect(!later_descendant.constraints.updates.items[0].active);
    try testing.expect(later_descendant.constraints.updates.items[1].active);
    try testing.expectEqual(@as(usize, 1), later_descendant.constraints.active.items.len);
    try testing.expectEqual(first_child, later_descendant.constraints.active.items[0].target_node);
    try testing.expectEqual(@as(usize, 1), later_descendant.constraints.overridden.items.len);

    var shallower_group = try initEmptyDocumentState();
    defer shallower_group.deinit();

    const second_page = try shallower_group.addPage("Page");
    const second_child = try document_testing.native(&shallower_group, second_page, "child", .text, "Child");
    const second_group = try document_testing.group(&shallower_group, second_page, &.{second_child}, .{ .label = "group" });
    try shallower_group.constraints.addUpdate(shallower_group.allocator, second_group, .left, .position, 0, .{ .page = .left }, 100, .{ .label = "caller-group" });
    try shallower_group.constraints.addUpdate(shallower_group.allocator, second_child, .left, .position, 1, .{ .page = .left }, 160, .{ .label = "component-child" });

    try core.constraint_updates.resolve(&shallower_group);

    try testing.expect(shallower_group.constraints.updates.items[0].active);
    try testing.expect(!shallower_group.constraints.updates.items[1].active);
    try testing.expectEqual(@as(usize, 1), shallower_group.constraints.active.items.len);
    try testing.expectEqual(second_group, shallower_group.constraints.active.items[0].target_node);
    try testing.expectEqual(@as(usize, 1), shallower_group.constraints.overridden.items.len);
}

test "document state spec: size updates preserve position constraints" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addAnchorAtScope(state.allocator, object, .center_x, .{ .page = .center_x }, 0, .{ .label = "component-center" }, 1);
    try state.constraints.addAnchorAtScope(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, 240, .{ .label = "component-width" }, 1);
    try state.constraints.addUpdate(
        state.allocator,
        object,
        .right,
        .size,
        0,
        .{ .node = .{ .node_id = object, .anchor = .left } },
        320,
        .{ .label = "page-width" },
    );

    try core.constraint_updates.resolve(&state);

    try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
    try testing.expectEqual(core.ConstraintRole.position, state.constraints.active.items[0].role);
    try testing.expectEqual(core.ConstraintRole.size, state.constraints.active.items[1].role);
    try testing.expectEqual(@as(f32, 320), state.constraints.active.items[1].offset);
    try testing.expect(state.constraints.active.items[1].from_update);
    try testing.expectEqual(@as(usize, 1), state.constraints.overridden.items.len);
    try testing.expectEqual(@as(f32, 240), state.constraints.overridden.items[0].offset);
}

test "document state spec: pure updates suppress inherited constraints without adding a replacement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addAnchorAtScope(state.allocator, object, .top, .{ .page = .top }, -40, .{ .label = "component-top" }, 1);
    try state.constraints.addUpdate(state.allocator, object, .top, .position, 0, null, 0, .{ .label = "page-top" });

    try core.constraint_updates.resolve(&state);

    try testing.expectEqual(@as(usize, 0), state.constraints.active.items.len);
    try testing.expectEqual(@as(usize, 1), state.constraints.overridden.items.len);
    try testing.expect(state.constraints.updates.items[0].active);
}

test "document state spec: suppressed cross-page constraints are not diagnosed" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const first = try state.addPage("First");
    const second = try state.addPage("Second");
    const target = try document_testing.native(&state, first, "target", .text, "Target");
    const source = try document_testing.native(&state, second, "source", .text, "Source");
    try state.constraints.addAnchorAtScope(state.allocator, target, .left, .{ .node = .{ .node_id = source, .anchor = .left } }, 0, .{ .label = "component-left" }, 1);
    try state.constraints.addUpdate(state.allocator, target, .left, .position, 0, null, 0, .{ .label = "page-left" });

    try core.constraint_updates.resolve(&state);
    try state.validatePageLocalLayout();

    for (state.diagnostics.entries.items) |diagnostic| {
        switch (diagnostic.data) {
            .report => |data| try testing.expect(data.code != .ConstraintAcrossPages),
            else => {},
        }
    }
}

test "document state spec: caller updates have authority over deeper updates" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addUpdate(state.allocator, object, .left, .position, 2, .{ .page = .left }, 20, .{ .label = "nested-left" });
    try state.constraints.addUpdate(state.allocator, object, .right, .position, 0, .{ .page = .right }, -60, .{ .label = "page-right" });
    try state.constraints.addUpdate(state.allocator, object, .center_x, .position, 1, .{ .page = .center_x }, 10, .{ .label = "component-center" });

    try core.constraint_updates.resolve(&state);

    try testing.expect(!state.constraints.updates.items[0].active);
    try testing.expect(state.constraints.updates.items[1].active);
    try testing.expect(!state.constraints.updates.items[2].active);
    try testing.expectEqual(@as(usize, 1), state.constraints.active.items.len);
    try testing.expectEqual(core.Anchor.right, state.constraints.active.items[0].target_anchor);
    try testing.expectEqual(@as(f32, -60), state.constraints.active.items[0].offset);
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
}

test "document state spec: later updates replace earlier updates in the same scope" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addAnchorAtScope(state.allocator, object, .center_x, .{ .page = .center_x }, 0, .{ .label = "component-center" }, 1);
    try state.constraints.addUpdate(state.allocator, object, .left, .position, 0, null, 0, .{ .label = "first" });
    try state.constraints.addUpdate(state.allocator, object, .right, .position, 0, .{ .page = .right }, -40, .{ .label = "second" });

    try core.constraint_updates.resolve(&state);

    try testing.expect(!state.constraints.updates.items[0].active);
    try testing.expect(state.constraints.updates.items[1].active);
    try testing.expectEqual(@as(usize, 1), state.constraints.active.items.len);
    try testing.expectEqual(core.Anchor.right, state.constraints.active.items[0].target_anchor);
    try testing.expectEqual(@as(f32, -40), state.constraints.active.items[0].offset);
    try testing.expectEqual(@as(usize, 1), state.constraints.overridden.items.len);
}

test "document state spec: later pure updates suppress earlier replacements" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "item", .text, "Item");
    try state.constraints.addAnchorAtScope(state.allocator, object, .center_x, .{ .page = .center_x }, 0, .{ .label = "component-center" }, 1);
    try state.constraints.addUpdate(state.allocator, object, .left, .position, 0, .{ .page = .left }, 40, .{ .label = "first" });
    try state.constraints.addUpdate(state.allocator, object, .right, .position, 0, null, 0, .{ .label = "second" });

    try core.constraint_updates.resolve(&state);

    try testing.expect(!state.constraints.updates.items[0].active);
    try testing.expect(state.constraints.updates.items[1].active);
    try testing.expectEqual(@as(usize, 0), state.constraints.active.items.len);
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
    try testing.expect(state.constraints.overridden.items[1].from_update);
}

test "document state spec: prepared pages collect inline math asset dependencies" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    _ = try document_testing.native(&state, page, "body", .text, "value $x+y$");

    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), pages.pages.len);
    try testing.expectEqual(@as(usize, 1), pages.pages[0].objects.len);
    const object = pages.pages[0].objects[0];
    try testing.expectEqual(@as(usize, 1), object.asset_deps.len);
    try testing.expectEqual(core.prepared.AssetDependency.Kind.inline_math, object.asset_deps[0].kind);
    try testing.expectEqualStrings("x+y", object.asset_deps[0].source);
}

test "document state spec: prepared pages preserve explicit LaTeX body dependencies" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    _ = try document_testing.native(&state, page, "latex", .latex, "\\begin{center}$x+y$\\end{center}");

    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), pages.pages.len);
    try testing.expectEqual(@as(usize, 1), pages.pages[0].objects.len);
    const object = pages.pages[0].objects[0];
    try testing.expectEqual(@as(usize, 1), object.asset_deps.len);
    try testing.expectEqual(core.prepared.AssetDependency.Kind.latex_body, object.asset_deps[0].kind);
    try testing.expectEqualStrings("\\begin{center}$x+y$\\end{center}", object.asset_deps[0].source);
}

test "document state spec: layout results collect solved page frames" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "Hello");
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 40, .{ .label = "body-left" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .page = .top }, -80, .{ .label = "body-top" });

    var results = try core.layout.solveDocument(&state, null, .{});
    defer results.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), results.pages.len);
    try testing.expectEqual(page, results.pages[0].page_id);
    const result_frame = results.frameOf(page, object) orelse return error.MissingLayoutFrame;
    try testing.expect(result_frame.x_set);
    try testing.expect(result_frame.y_set);
    try testing.expectEqual(@as(f32, 40), result_frame.x);
    try testing.expectEqual(@as(f32, 640), result_frame.y + result_frame.height);
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
}

test "document state spec: layout results own page diagnostics" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "Hello");
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, -40, .{ .label = "body-left" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .page = .top }, -80, .{ .label = "body-top" });

    var results = try core.layout.solveDocument(&state, null, .{});
    defer results.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), results.pages.len);
    try testing.expect(results.pages[0].diagnostics.len > 0);
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
    try testing.expectEqual(core.DiagnosticPhase.layout, results.pages[0].diagnostics[0].phase);
}

test "document state spec: identical validation user reports are deduplicated" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    try addValidationReport(&state, .{ .path = "theme.ss", .span = .{ .start = 10, .end = 20 } }, "missing field");
    try addValidationReport(&state, .{ .path = "theme.ss", .span = .{ .start = 10, .end = 20 } }, "missing field");
    try addValidationReport(&state, .{ .path = "theme.ss", .span = .{ .start = 30, .end = 40 } }, "missing field");
    try addValidationReport(&state, .{ .path = "theme.ss", .span = .{ .start = 10, .end = 20 } }, "different field");

    try testing.expectEqual(@as(usize, 4), state.diagnostics.entries.items.len);
    state.diagnostics.deduplicateValidationUserReports(state.allocator);
    try testing.expectEqual(@as(usize, 3), state.diagnostics.entries.items.len);
    try testing.expect(state.diagnostics.entries.items[0].origin.?.eql(core.SourceOrigin.at("theme.ss", .{ .start = 10, .end = 20 })));
    try testing.expect(state.diagnostics.entries.items[1].origin.?.eql(core.SourceOrigin.at("theme.ss", .{ .start = 30, .end = 40 })));
    try testing.expect(state.diagnostics.entries.items[2].origin.?.eql(core.SourceOrigin.at("theme.ss", .{ .start = 10, .end = 20 })));
    try testing.expectEqualStrings("missing field", state.diagnostics.entries.items[0].data.report.message);
    try testing.expectEqualStrings("missing field", state.diagnostics.entries.items[1].data.report.message);
    try testing.expectEqualStrings("different field", state.diagnostics.entries.items[2].data.report.message);
}

test "document state spec: settings fields take later writes in source order" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");

    try state.setNodeFieldValue(page, "fill", .{ .string = "red" });
    try state.setNodeFieldValue(page, "stroke", .{ .string = "black" });
    try state.setNodeFieldValue(page, "fill", .{ .string = "blue" });

    const node = state.getNode(page).?;
    try testing.expectEqual(@as(usize, 2), node.fields.items.len);
    // The later write replaces the definition it overlaps.
    try testing.expectEqual(@as(usize, 2), node.property_definitions.items.len);
    try testing.expectEqualStrings("blue", state.getNodeField(page, "fill").?.string);
    try testing.expectEqualStrings("black", state.getNodeField(page, "stroke").?.string);
}

test "document state spec: node field writes retain their scope and origin" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const group = try document_testing.group(&state, try state.addPage("Page"), &.{}, null);
    const origin = core.SourceOrigin.at("group.ss", .{ .start = 12, .end = 14 });
    try state.setNodeFieldValueWithOrigin(group, "enabled", .{ .boolean = true }, 3, origin);
    const field = state.getNode(group).?.fields.items[0];
    try testing.expectEqual(@as(u32, 3), field.scope_depth);
    try testing.expect(field.origin.?.eql(origin));
    try testing.expectError(error.DuplicatePropertyDefinition, state.setNodeFieldValueWithOrigin(group, "enabled", .{ .boolean = false }, 0, null));
    try testing.expect(state.getNode(group).?.fields.items[0].origin.?.eql(origin));
    try testing.expectError(error.DuplicatePropertyDefinition, state.setNodeFieldValue(group, "enabled", .none));
    try testing.expectEqual(@as(u32, 3), state.getNode(group).?.fields.items[0].scope_depth);
    try testing.expect(state.getNode(group).?.fields.items[0].origin.?.eql(origin));
}

test "document state spec: selection ordering rejects nodes outside typed placements" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const a = page;
    const b = state.graph.document_id;
    var selection = core.Selection.init(.object, "invalid placements");
    defer selection.deinit(testing.allocator);
    try selection.ids.appendSlice(testing.allocator, &.{ b, a });
    try testing.expectError(error.InvalidSelectionScope, state.orderSelection(testing.allocator, &selection));
    try testing.expectEqualSlices(core.NodeId, &.{ b, a }, selection.ids.items);
    _ = selection.ids.pop();
    try testing.expectError(error.InvalidSelectionScope, state.orderSelection(testing.allocator, &selection));
}

fn compositionInput(allocator: std.mem.Allocator, inputs: []const core.Value, mode: ast.GroupComposition, gap: f32) !core.Value {
    const types = try allocator.alloc(ast.Type, inputs.len);
    defer allocator.free(types);
    for (inputs, types) |input, *ty| ty.* = input.presentationType().?;
    var result = core.Value{ .group = .{ .ty = try (ast.Type{ .kind = .group }).withArguments(allocator, types), .composition = mode, .gap = gap } };
    errdefer result.deinit(allocator);
    for (inputs) |input| {
        try result.group.children.ensureUnusedCapacity(allocator, 1);
        result.group.children.appendAssumeCapacity(try input.clone(allocator));
    }
    return result;
}

fn placeComposition(state: *core.DocumentState, page: core.NodeId, count: usize, mode: ast.GroupComposition, gap: f32, origin: ?core.SourceOrigin) !core.NodeId {
    var input = try placementInput(state.allocator);
    defer input.deinit(state.allocator);
    const inputs = try state.allocator.alloc(core.Value, count);
    defer state.allocator.free(inputs);
    @memset(inputs, input);
    var value = try compositionInput(state.allocator, inputs, mode, gap);
    defer value.deinit(state.allocator);
    return state.registerPlacement(page, value, origin);
}

test "document state spec: group alignments retain construction origin without adding placements" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const origin = core.SourceOrigin.at("group.ss", .{ .start = 12, .end = 14 });
    const group = try placeComposition(&state, page, 3, .horizontal, 32, origin);
    const children = state.childrenOf(group).?;
    const page_child_count = state.childrenOf(page).?.len;
    const node_count = state.nodeCount();
    try state.collectDefaultAlignments();
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 4), state.constraints.active.items.len);
    var index: usize = 0;
    for (state.constraints.active.items) |constraint| {
        if (!constraint.default_alignment) continue;
        try testing.expectEqual(children[index], constraint.source.node.node_id);
        try testing.expectEqual(children[index + 1], constraint.target_node);
        try testing.expectEqual(core.Anchor.top, constraint.target_anchor);
        try testing.expectEqual(core.Anchor.top, constraint.source.node.anchor);
        try testing.expectEqual(@as(f32, 0), constraint.offset);
        try testing.expectEqual(core.ConstraintRole.position, constraint.role);
        try testing.expectEqual(@as(u32, 0), constraint.scope_depth);
        try testing.expect(constraint.origin.?.eql(origin));
        try testing.expect(!constraint.from_update);
        index += 1;
    }
    try testing.expectEqual(@as(usize, 2), index);
    try testing.expectEqual(page_child_count, state.childrenOf(page).?.len);
    try testing.expectEqual(node_count, state.nodeCount());
}

test "document state spec: composition ignores overlay groups" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const active = try placeComposition(&state, page, 2, .horizontal, 32, null);
    const children = state.childrenOf(active).?;
    _ = try placeComposition(&state, page, 2, .overlay, 32, null);
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
    for (state.constraints.active.items) |constraint| {
        try testing.expectEqual(children[0], constraint.source.node.node_id);
        try testing.expectEqual(children[1], constraint.target_node);
    }
}

test "document state spec: nested groups remain ordinary alignment endpoints" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    var nested = try compositionInput(testing.allocator, &.{ input, input }, .overlay, 32);
    defer nested.deinit(testing.allocator);
    var value = try compositionInput(testing.allocator, &.{ input, nested, input }, .horizontal, 32);
    defer value.deinit(testing.allocator);
    const group = try state.registerPlacement(page, value, null);
    const children = state.childrenOf(group).?;
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 4), state.constraints.active.items.len);
    var alignments: usize = 0;
    for (state.constraints.active.items) |constraint| {
        if (!constraint.default_alignment) continue;
        try testing.expect(constraint.source.node.node_id == children[1] or constraint.target_node == children[1]);
        alignments += 1;
    }
    try testing.expectEqual(@as(usize, 2), alignments);
}

test "document state spec: updates mask default alignments without recreating candidates" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const group = try placeComposition(&state, page, 2, .horizontal, 32, .{ .label = "group-default" });
    const b = state.childrenOf(group).?[1];
    try state.constraints.addUpdate(state.allocator, b, .center_y, .position, 0, .{ .page = .center_y }, 10, .{ .label = "caller-update" });
    try state.collectDefaultAlignments();
    try core.constraint_updates.resolve(&state);
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
    for (state.constraints.active.items) |constraint| try testing.expect(!constraint.default_alignment);
    try testing.expectEqual(@as(usize, 1), state.constraints.overridden.items.len);
    const overridden = state.constraints.overridden.items[0];
    try testing.expect(overridden.default_alignment);
    try testing.expectEqual(@as(u32, 0), overridden.scope_depth);
    try testing.expectEqualStrings("group-default", overridden.origin.?.label.?);
    try expectConstraint(&state, b, .left, .position, false);
    try expectConstraint(&state, b, .center_y, .position, true);
}

test "document state spec: default alignment collection is atomic on allocation failure" {
    for (0..2) |fail_index| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        const page = try state.addPage("Page");
        _ = try placeComposition(&state, page, 2, .horizontal, 32, null);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = blk: {
            state.allocator = failing.allocator();
            defer state.allocator = testing.allocator;
            break :blk state.collectDefaultAlignments();
        };
        try testing.expectError(error.OutOfMemory, result);
        try testing.expectEqual(@as(usize, 0), state.constraints.active.items.len);
        try testing.expect(!state.constraints.default_alignments_collected);
        try state.collectDefaultAlignments();
        try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
    }
}

test "document state spec: group split cuts retain origin and survive only unmasked axes" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const group = try placeComposition(&state, page, 2, .equal_horizontal, 20, .{ .label = "split" });
    const b = state.childrenOf(group).?[1];
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 7), state.constraints.active.items.len);
    const cut = state.constraints.active.items[2];
    try testing.expectEqual(core.Anchor.right, cut.target_anchor);
    try testing.expectEqual(core.Anchor.center_x, cut.source.node.anchor);
    try testing.expectEqual(@as(f32, -10), cut.offset);
    for (state.constraints.active.items) |constraint| {
        if (!constraint.group_split) continue;
        try testing.expectEqual(group, constraint.source.node.node_id);
        try testing.expectEqual(@as(u32, 0), constraint.scope_depth);
        try testing.expectEqualStrings("split", constraint.origin.?.label.?);
    }
    try state.constraints.addUpdate(state.allocator, b, .left, .position, 0, .{ .page = .left }, 200, null);
    try core.constraint_updates.resolve(&state);
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
    for (state.constraints.overridden.items) |constraint| {
        try testing.expect(constraint.group_split);
        try testing.expectEqual(b, constraint.target_node);
    }
    for (state.constraints.active.items) |constraint| {
        if (constraint.target_node == b and constraint.group_split) try testing.expect(constraint.default_alignment);
    }
}

test "document state spec: n-ary cuts preserve fractional extents before update normalization" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const group = try placeComposition(&state, page, 3, .equal_horizontal, 30, .{ .label = "ternary" });
    const b = state.childrenOf(group).?[1];
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 11), state.constraints.active.items.len);
    const cut = state.constraints.active.items[3];
    try testing.expectEqual(core.Anchor.right, cut.target_anchor);
    try testing.expectEqual(core.Anchor.left, cut.source.node.anchor);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), cut.source_extent_factor, core.layout.graph.ConstraintTolerance);
    try testing.expectApproxEqAbs(@as(f32, -20), cut.offset, core.layout.graph.ConstraintTolerance);
    try testing.expectEqual(@as(u32, 0), cut.scope_depth);
    try state.constraints.addUpdate(state.allocator, b, .left, .position, 0, .{ .page = .left }, 200, null);
    try core.constraint_updates.resolve(&state);
    try state.collectDefaultAlignments();
    try testing.expectEqual(@as(usize, 2), state.constraints.overridden.items.len);
    for (state.constraints.overridden.items) |constraint| {
        try testing.expect(constraint.source_extent_factor != 0);
        try testing.expectEqual(b, constraint.target_node);
    }
}

test "document state spec: group split collection is atomic on allocation failure" {
    for (0..2) |fail_index| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        const page = try state.addPage("Page");
        _ = try placeComposition(&state, page, 2, .equal_vertical, 32, null);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = blk: {
            state.allocator = failing.allocator();
            defer state.allocator = testing.allocator;
            break :blk state.collectDefaultAlignments();
        };
        try testing.expectError(error.OutOfMemory, result);
        try testing.expectEqual(@as(usize, 0), state.constraints.active.items.len);
        try testing.expect(!state.constraints.default_alignments_collected);
        try state.collectDefaultAlignments();
        try testing.expectEqual(@as(usize, 6), state.constraints.active.items.len);
    }
}

test "document state spec: invalid split settings report their group origin" {
    for ([_]f32{ -1, std.math.inf(f32), std.math.nan(f32) }) |gap| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        const page = try state.addPage("Page");
        _ = try placeComposition(&state, page, 2, .equal_horizontal, gap, .{ .label = "split" });
        try testing.expectError(error.InvalidGroupSplit, state.collectDefaultAlignments());
        try testing.expectEqual(@as(usize, 0), state.constraints.active.items.len);
        try testing.expectEqual(core.catalog.Code.InvalidGroupSplit, state.diagnostics.entries.items[0].data.report.code);
        try testing.expectEqualStrings("split", state.diagnostics.entries.items[0].origin.?.label.?);
    }
}

test "document state spec: field writes release partial allocations before publication" {
    for (0..3) |fail_index| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        const group = try document_testing.group(&state, try state.addPage("Page"), &.{}, null);
        var value = core.ConstraintSet.init();
        defer value.deinit(testing.allocator);
        try value.items.append(testing.allocator, .{
            .target_node = group,
            .target_anchor = .top,
            .source = .{ .page = .top },
            .offset = 0,
        });
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = blk: {
            state.allocator = failing.allocator();
            defer state.allocator = testing.allocator;
            break :blk state.setNodeFieldValueWithOrigin(group, "relations", .{ .constraints = value }, 2, .{ .label = "write" });
        };
        try testing.expectError(error.OutOfMemory, result);
        try testing.expectEqual(@as(usize, 0), state.getNode(group).?.fields.items.len);
        try state.setNodeFieldValue(group, "relations", .{ .constraints = value });
    }
}

fn addValidationReport(state: *core.DocumentState, origin: core.SourceOrigin, message: []const u8) !void {
    const owned_message = try testing.allocator.dupe(u8, message);
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .report = .{ .code = .UnknownField, .message = owned_message },
    });
}

fn expectDiagnosticCode(state: *core.DocumentState, code: []const u8) !void {
    for (state.diagnostics.entries.items) |diagnostic| {
        switch (diagnostic.data) {
            .report => |data| {
                if (std.mem.eql(u8, @tagName(data.code), std.mem.trimEnd(u8, code, ":"))) return;
            },
            else => {},
        }
    }
    return error.ExpectedDiagnosticMissing;
}

test "document state spec: explicit field reads ignore shared settings defaults" {
    var state = try initDocumentStateWithLayoutSettingsDefaults();
    defer state.deinit();

    const page = try state.addPage("Page");
    const page_node = state.getNode(page).?;

    try testing.expectEqualStrings("top", core.fields.read(state.allocator, &state, page_node, "vertical_flow", &.{}, .text).?);
    try testing.expect(core.fields.readExplicit(page_node, "vertical_flow", &.{}, .text) == null);

    const default_offset = core.fields.read(state.allocator, &state, page_node, "vertical_center_offset", &.{}, .number).?;
    try testing.expectApproxEqAbs(@as(f32, 0), default_offset, 0.0001);
    try testing.expect(core.fields.readExplicit(page_node, "vertical_center_offset", &.{}, .number) == null);

    try state.setNodeFieldValue(page, "vertical_flow", .{ .enum_case = .{ .enum_name = "VerticalFlow", .case_name = "center" } });
    try state.setNodeFieldValue(page, "vertical_center_offset", .{ .number = 40 });
    const explicit_page_node = state.getNode(page).?;

    try testing.expectEqualStrings("center", core.fields.readExplicit(explicit_page_node, "vertical_flow", &.{}, .text).?);
    const explicit_offset = core.fields.readExplicit(explicit_page_node, "vertical_center_offset", &.{}, .number).?;
    try testing.expectApproxEqAbs(@as(f32, 40), explicit_offset, 0.0001);
}

fn initDocumentStateWithLayoutSettingsDefaults() !core.DocumentState {
    const allocator = testing.allocator;
    const asset_base_dir = try allocator.dupe(u8, ".");
    errdefer allocator.free(asset_base_dir);
    const project_path = try allocator.dupe(u8, "layout-settings.ss");
    errdefer allocator.free(project_path);
    const project_source = try allocator.dupe(u8, "");
    errdefer allocator.free(project_source);

    var program = ast.Module.init();
    errdefer program.deinit(allocator);

    try program.types.append(allocator, .{
        .name = try allocator.dupe(u8, "PageSettings"),
        .fields = .empty,
        .span = zeroSpan(),
    });
    try program.types.items[0].fields.append(allocator, .{
        .name = try allocator.dupe(u8, "vertical_flow"),
        .value_type = ast.Type.enumType("VerticalFlow"),
        .span = zeroSpan(),
    });
    try program.types.items[0].fields.append(allocator, .{
        .name = try allocator.dupe(u8, "vertical_center_offset"),
        .value_type = ast.Type.number,
        .span = zeroSpan(),
    });

    var state = try core.DocumentState.init(allocator, asset_base_dir, project_path, project_source, program);
    program = ast.Module.init();
    errdefer state.deinit();
    try state.modules.order.append(allocator, state.modules.project_id);
    state.declaration_index.settings_module_id = state.modules.project_id;
    // Evaluation supplies the defaults before any setting is read.
    try state.putSettingsDefault("vertical_flow", .{ .enum_case = .{ .enum_name = "VerticalFlow", .case_name = "top" } });
    try state.putSettingsDefault("vertical_center_offset", .{ .number = 0 });
    return state;
}

fn zeroSpan() ast.Span {
    return .{ .start = 0, .end = 0 };
}

test "diagnostic codes survive rewording cloning and duplicate detection" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const cases = [_]struct { code: []const u8, message: []const u8 }{
        .{ .code = "TypeMismatch", .message = "the same wording" },
        .{ .code = "UnknownField", .message = "the same wording" },
        .{ .code = "UserReport", .message = "TypeMismatch: user-authored text" },
    };
    for (cases) |case| {
        const message = try testing.allocator.dupe(u8, case.message);
        try state.addValidationDiagnostic(.@"error", null, null, .{ .label = "origin" }, if (core.catalog.parse(case.code)) |code|
            .{ .report = .{ .code = code, .message = message } }
        else
            .{ .user_report = .{ .message = message } });
    }
    state.diagnostics.deduplicateValidationUserReports(state.allocator);
    try testing.expectEqual(cases.len, state.diagnostics.entries.items.len);
    for (state.diagnostics.entries.items, cases) |*diagnostic, case| {
        try testing.expectEqualStrings(case.code, diagnostic.code());
        var cloned = try diagnostic.clone(testing.allocator);
        defer cloned.deinit(testing.allocator);
        try testing.expectEqualStrings(case.code, cloned.code());
        const reworded = try testing.allocator.dupe(u8, "reworded: text");
        const message = switch (diagnostic.data) {
            .report => |*data| &data.message,
            .user_report => |*data| &data.message,
            else => unreachable,
        };
        testing.allocator.free(message.*);
        message.* = reworded;
        try testing.expectEqualStrings(case.code, diagnostic.code());
    }
}

fn cloneSourceOrigins(allocator: std.mem.Allocator) !void {
    const origin: core.SourceOrigin = .{
        .path = "directory:bytes:12-34/slide.ss",
        .span = .{ .start = 7, .end = 13 },
        .label = "path:label:bytes:0-1",
    };
    const copied = try origin.clone(allocator);
    defer copied.deinit(allocator);
    try testing.expect(origin.eql(copied));
    try testing.expect(origin.path.?.ptr != copied.path.?.ptr);
    try testing.expect(origin.label.?.ptr != copied.label.?.ptr);
    try testing.expectEqual(origin.span.?, copied.location().?.span);
    try testing.expect(!origin.eql(.{ .label = origin.path, .span = origin.span }));

    const provenance = core.ContentProvenance{ .content_start = 4, .content_end = 10, .origin = origin };
    var shifted = try provenance.cloneWithOffset(allocator, 20);
    defer shifted.deinit(allocator);
    const resolved = core.ContentProvenance.originForSpan(&.{shifted}, 25, 29).?;
    try testing.expect(resolved.eql(origin.withSpan(.{ .start = 8, .end = 12 })));
    try testing.expectEqual(@as(?core.SourceOrigin, null), core.ContentProvenance.originForSpan(&.{shifted}, 23, 25));
    try testing.expectEqual(@as(?core.SourceOrigin, null), core.ContentProvenance.originForSpan(&.{shifted}, 29, 31));

    const borrowed = core.Diagnostic{
        .phase = .validation,
        .severity = .@"error",
        .origin = resolved,
        .data = .{ .user_report = .{ .message = "body" } },
    };
    var diagnostic = try borrowed.clone(allocator);
    defer diagnostic.deinit(allocator);
    try testing.expect(diagnostic.origin.?.eql(resolved));

    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(allocator);
    var object = try utils.json.Object.beginBuffer(allocator, &buffer);
    try core.SourceOrigin.writeJsonField(&object, "origin", diagnostic.origin);
    try object.end();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, buffer.items, .{});
    defer parsed.deinit();
    const fields = parsed.value.object.get("origin").?.object;
    try testing.expectEqualStrings(origin.path.?, fields.get("path").?.string);
    try testing.expectEqualStrings(origin.label.?, fields.get("label").?.string);
    try testing.expectEqual(@as(i64, 8), fields.get("start").?.integer);
    try testing.expectEqual(@as(i64, 12), fields.get("end").?.integer);
}

test "structured origins preserve paths labels spans and independent ownership" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, cloneSourceOrigins, .{});
}

test "diagnostic constructors release message ownership when origin cloning fails" {
    for ([_]core.DiagnosticPhase{ .validation, .render }) |phase| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        const origin = core.SourceOrigin.at("origin.ss", .{ .start = 1, .end = 4 });
        state.getNode(state.graph.document_id).?.origin = origin;
        const data: core.Diagnostic.Data = .{
            .user_report = .{ .message = try testing.allocator.dupe(u8, "owned before origin cloning") },
        };
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const original_allocator = state.allocator;
        state.allocator = failing.allocator();
        defer state.allocator = original_allocator;
        const result = if (phase == .validation)
            state.addValidationDiagnostic(.@"error", null, null, origin, data)
        else
            state.addRenderDiagnostic(.@"error", null, null, origin, data);
        try testing.expectError(error.OutOfMemory, result);
        try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
    }
}

fn exercisePropertyPathDefinitions(allocator: std.mem.Allocator) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const object = try document_testing.group(&state, try state.addPage("Page"), &.{}, null);
    var record = core.RecordValue.init(ast.Type.recordType("LayoutStyle"));
    defer record.deinit(allocator);
    try record.append(allocator, .{ .name = "x", .value = .{ .number = 12 } });
    try state.defineNodeFieldPath(object, "layout", "layout.x", .{ .record = record }, 0, null);
    try record.append(allocator, .{ .name = "right_inset", .value = .{ .number = 99 } });
    state.defineNodeFieldPath(object, "layout", "layout.right_inset", .{ .record = record }, 0, null) catch |err| {
        const original = state.getNodeField(object, "layout").?.record;
        try testing.expectEqual(@as(f32, 12), original.field("x").?.number);
        try testing.expect(original.field("right_inset") == null);
        try testing.expectEqual(@as(usize, 1), state.getNode(object).?.property_definitions.items.len);
        return err;
    };
    try testing.expectEqual(@as(f32, 99), state.getNodeField(object, "layout").?.record.field("right_inset").?.number);
    try testing.expectError(error.DuplicatePropertyDefinition, state.setNodeFieldValue(object, "layout", .{ .record = record }));
    try testing.expectError(error.DuplicatePropertyDefinition, state.defineNodeFieldPath(object, "layout", "layout.x", .{ .record = record }, 0, null));
}

test "document state spec: property path definitions are atomic on allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exercisePropertyPathDefinitions, .{});
}

test "document state spec: composition order preserves page indices and explicit group children" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    state.graph.composition_cursor = .{ .source_order = 30 };
    const last_page = try state.addPage("Last");
    state.graph.composition_cursor = .{ .source_order = 10 };
    const first_page = try state.addPage("First");
    state.graph.composition_cursor = .{ .source_order = 20 };
    const middle_page = try state.addPage("Middle");
    try testing.expectEqualSlices(core.NodeId, &.{ first_page, middle_page, last_page }, state.graph.page_order.items);
    try testing.expectEqualSlices(core.NodeId, &.{ first_page, middle_page, last_page }, state.childrenOf(state.graph.document_id).?);
    for (state.graph.page_order.items, 1..) |id, index| try testing.expectEqual(index, state.getNode(id).?.page_index.?);

    state.graph.composition_cursor = .{ .source_order = 50 };
    const c = try document_testing.native(&state, first_page, "c", .text, "C");
    state.graph.composition_cursor = .{ .source_order = 40 };
    var input = try placementInput(testing.allocator);
    defer input.deinit(testing.allocator);
    var value = try compositionInput(testing.allocator, &.{ input, input }, .overlay, 0);
    defer value.deinit(testing.allocator);
    const group = try state.registerPlacement(first_page, value, null);
    const children = state.childrenOf(group).?;
    try testing.expectEqualSlices(core.NodeId, &.{ group, c }, state.placementRootsOf(first_page));
    try testing.expectEqualSlices(core.NodeId, &.{ group, c }, state.childrenOf(first_page).?);
    try testing.expectEqual(@as(usize, 2), children.len);
    for (children) |child| try testing.expectEqual(group, state.getNode(child).?.placement.?.parent_id);
}

fn exerciseFunctionInstanceStore(allocator: std.mem.Allocator) !void {
    var store = core.function_instances.Store.init(allocator);
    defer store.deinit();
    var optional = try ast.Type.optional(allocator, ast.Type.number);
    defer optional.deinit(allocator);
    const arguments = [_]ast.Type{optional};
    const key = core.function_instances.Key{ .definition = core.functionKey(7, "identity"), .arguments = &arguments };
    var declaration = ast.FunctionDecl{
        .name = try allocator.dupe(u8, "identity"),
        .span = .{ .start = 0, .end = 1 },
        .params = .empty,
        .result_type = ast.Type.number,
        .statements = .empty,
    };
    var owned = true;
    defer if (owned) declaration.deinit(allocator);
    const instance = try store.add(key, declaration);
    owned = false;
    try testing.expect(store.find(key).? == instance);
    try testing.expect(store.isChecking(key.definition));
    instance.status = .checked;
    try testing.expect(!store.isChecking(key.definition));
    const other_arguments = [_]ast.Type{ast.Type.string};
    try testing.expect(store.find(.{ .definition = key.definition, .arguments = &other_arguments }) == null);
    try testing.expect(store.find(.{ .definition = core.functionKey(8, "identity"), .arguments = &arguments }) == null);
    try store.call_targets.put(3, .{ .module_id = 7, .name = instance.declaration.name, .instance_id = instance.declaration.instance_id });
    try testing.expectEqual(@as(?u32, 0), store.call_targets.get(3).?.instance_id);
}

test "document state spec: concrete function instances own declarations and type arguments" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseFunctionInstanceStore, .{});
}

fn exerciseTypeInstanceStore(allocator: std.mem.Allocator) !void {
    var store = core.type_instances.Store.init(allocator);
    defer store.deinit();
    var nested = try ast.Type.optional(allocator, ast.Type.recordType("Item").inModule(4));
    defer nested.deinit(allocator);
    var ty = try ast.Type.recordType("Box").inModule(7).withArguments(allocator, &.{nested});
    defer ty.deinit(allocator);
    var declaration = ast.TypeDecl{
        .name = try allocator.dupe(u8, "Box"),
        .span = .{ .start = 10, .end = 20 },
        .fields = .empty,
    };
    var owned = true;
    defer if (owned) declaration.deinit(allocator);
    const instance = try store.add(ty, declaration);
    owned = false;
    try testing.expect(store.find(ty).? == instance);
    try testing.expect(store.isChecking(ty.nominalId().?));
    instance.status = .checked;
    try testing.expect(!store.isChecking(ty.nominalId().?));
    try testing.expect(store.find(ty.inModule(8)) == null);
    try testing.expect(store.find(ast.Type.recordType("Box").inModule(7)) == null);
    var other = try ast.Type.recordType("Box").inModule(7).withArguments(allocator, &.{ast.Type.number});
    defer other.deinit(allocator);
    try testing.expect(store.find(other) == null);
    try store.construction_targets.put(5, instance);
    try testing.expect(store.construction(.{ .analysis_id = 5, .type_name = "Box", .fields = .empty }).? == instance);
}

test "document state spec: concrete type instances own declarations and nested arguments" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseTypeInstanceStore, .{});
}

fn exercisePlacementChildren(allocator: std.mem.Allocator) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(allocator);
    defer input.deinit(allocator);
    const parent = try state.registerPlacement(page, input, null);
    const count = state.nodeCount();
    const next = state.graph.next_id;
    const ownership = state.graph.direct_page_ownership.items.len;
    const children = state.registerPlacementChildren(parent, &.{ input, input, input }, .{ .path = "group.ss", .label = "children" }) catch |err| {
        try testing.expectEqual(count, state.nodeCount());
        try testing.expectEqual(next, state.graph.next_id);
        try testing.expectEqual(ownership, state.graph.direct_page_ownership.items.len);
        try testing.expectEqual(@as(usize, 0), if (state.childrenOf(parent)) |items| items.len else 0);
        return err;
    };
    try testing.expectEqual(@as(usize, 3), children.len);
    for (children, 0..) |id, offset| {
        try testing.expectEqual(next + offset, id);
        const node = state.getNode(id).?;
        try testing.expectEqual(parent, node.placement.?.parent_id);
        try testing.expectEqual(page, node.placement.?.page_id);
        try testing.expectEqualStrings("group.ss", node.origin.?.path.?);
    }
    try testing.expectError(error.InvalidPlacementParent, state.registerPlacementChildren(parent, &.{input}, null));
}

test "document state spec: display children publish atomically under allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exercisePlacementChildren, .{});
}

fn exerciseGroupClone(allocator: std.mem.Allocator) !void {
    var input = try placementInput(allocator);
    defer input.deinit(allocator);
    var group = core.Value{ .group = .{ .ty = try (ast.Type{ .kind = .group }).withArguments(allocator, &.{ input.record.ty, input.record.ty }) } };
    defer group.deinit(allocator);
    try group.group.children.ensureTotalCapacity(allocator, 2);
    group.group.children.appendAssumeCapacity(try input.clone(allocator));
    group.group.children.appendAssumeCapacity(try input.clone(allocator));
    var copy = try group.clone(allocator);
    defer copy.deinit(allocator);
    try testing.expect(ast.Type.eql(copy.group.ty, group.group.ty));
    try testing.expectEqual(@as(usize, 2), copy.group.children.items.len);
    try testing.expect(copy.group.children.items.ptr != group.group.children.items.ptr);
    try copy.group.children.items[0].record.put(allocator, "value", .{ .number = 4 }, null);
    try testing.expectEqual(@as(f32, 4), copy.group.children.items[0].record.field("value").?.number);
    for ([_]core.Value{ copy.group.children.items[1], group.group.children.items[0], input }) |other| {
        try testing.expectEqual(@as(f32, 3), other.record.field("value").?.number);
    }
}

fn exerciseRecordSharing(allocator: std.mem.Allocator) !void {
    var inner = try placementInput(allocator);
    var outer = core.RecordValue.init(ast.Type.recordType("Outer"));
    defer outer.deinit(allocator);
    try outer.put(allocator, "inner", inner, true);
    inner = undefined;
    var copy = try outer.clone(allocator);
    defer copy.deinit(allocator);
    // Copies share their fields until one of them changes.
    try testing.expectEqual(outer.items().ptr, copy.items().ptr);
    const nested = &(try copy.mutableItems(allocator))[0].value.record;
    try testing.expect(outer.items().ptr != copy.items().ptr);
    try nested.append(allocator, .{ .name = "added", .value = .{ .boolean = true } });
    try testing.expect(outer.field("inner").?.record.field("added") == null);
    try testing.expect(copy.field("inner").?.record.field("added").?.boolean);
    try outer.put(allocator, "inner", .{ .number = 1 }, false);
    try testing.expect(!outer.items()[0].explicit);
    try testing.expect(copy.items()[0].explicit);
    // A copy in another allocator owns its storage.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const separate = try copy.clone(arena.allocator());
    try testing.expect(separate.items().ptr != copy.items().ptr);
}

test "document state spec: record copies share fields until one of them changes" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseRecordSharing, .{});
}

test "document state spec: group values clone independently under allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseGroupClone, .{});
}

fn exerciseGroupRegistration(allocator: std.mem.Allocator, display_child: bool) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const page = try state.addPage("Page");
    var input = try placementInput(allocator);
    defer input.deinit(allocator);
    var inner = core.Value{ .group = .{ .ty = try (ast.Type{ .kind = .group }).withArguments(allocator, &.{ input.record.ty, input.record.ty }) } };
    defer inner.deinit(allocator);
    try inner.group.children.ensureTotalCapacity(allocator, 2);
    inner.group.children.appendAssumeCapacity(try input.clone(allocator));
    inner.group.children.appendAssumeCapacity(try input.clone(allocator));
    var outer = core.Value{ .group = .{ .ty = try (ast.Type{ .kind = .group }).withArguments(allocator, &.{ input.record.ty, inner.group.ty }) } };
    defer outer.deinit(allocator);
    try outer.group.children.ensureTotalCapacity(allocator, 2);
    outer.group.children.appendAssumeCapacity(try input.clone(allocator));
    outer.group.children.appendAssumeCapacity(try inner.clone(allocator));
    const parent = if (display_child) try state.registerPlacement(page, input, null) else page;
    state.graph.composition_cursor = .{ .source_order = 17 };
    const count = state.nodeCount();
    const next = state.graph.next_id;
    const ownership = state.graph.direct_page_ownership.items.len;
    const containment = state.graph.contains.count();
    const roots = state.placementRootsOf(page).len;
    const registered: anyerror!core.NodeId = if (display_child) blk: {
        const children = state.registerPlacementChildren(parent, &.{outer}, null) catch |err| break :blk err;
        break :blk children[0];
    } else state.registerPlacement(page, outer, null);
    const id = registered catch |err| {
        try testing.expectEqual(count, state.nodeCount());
        try testing.expectEqual(next, state.graph.next_id);
        try testing.expectEqual(ownership, state.graph.direct_page_ownership.items.len);
        try testing.expectEqual(containment, state.graph.contains.count());
        try testing.expectEqual(roots, state.placementRootsOf(page).len);
        try testing.expectEqual(@as(usize, 0), state.graph.composition_cursor.?.sequence);
        return err;
    };
    try testing.expectEqual(next, id);
    try testing.expectEqual(count + 5, state.nodeCount());
    try testing.expectEqual(next + 5, state.graph.next_id);
    try testing.expectEqual(roots + @intFromBool(!display_child), state.placementRootsOf(page).len);
    try testing.expectEqual(@as(usize, @intFromBool(!display_child)), state.graph.composition_cursor.?.sequence);
    const children = state.childrenOf(id).?;
    try testing.expectEqual(@as(usize, 2), children.len);
    const nested = state.childrenOf(children[1]).?;
    try testing.expectEqual(@as(usize, 2), nested.len);
    for ([_]core.NodeId{ id, children[0], children[1], nested[0], nested[1] }) |node_id| {
        try testing.expectEqual(page, state.getNode(node_id).?.placement.?.page_id);
        try testing.expectEqual(page, state.parentPageOf(node_id).?);
    }
    for (nested) |node_id| try testing.expectEqual(children[1], state.getNode(node_id).?.placement.?.parent_id);
}

test "document state spec: group structure registers atomically without evaluating displays" {
    for ([_]bool{ false, true }) |display_child| {
        try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseGroupRegistration, .{display_child});
    }
}
