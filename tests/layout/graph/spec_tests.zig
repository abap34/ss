const document_testing = @import("document_testing");
const LayoutFixture = @import("layout_testing").Fixture;
const std = @import("std");
const allocation_testing = @import("allocation_testing");
const ast = @import("ast");
const core = @import("core");
const model = @import("model");
const diagnostic_report = @import("diagnostic").report;

const graph = core.layout.graph;
const metrics = core.layout.metrics;
const solver = core.layout.solver;

const testing = std.testing;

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

fn finalizeDocumentState(layout: *LayoutFixture) !void {
    try layout.solve(null, .{}, true);
}
fn solveDocumentState(layout: *LayoutFixture) !void {
    try layout.solve(null, .{}, false);
}
fn solveDocumentStateWithOptions(layout: *LayoutFixture, trace: ?solver.TraceOutput, options: graph.SolveOptions) !void {
    try layout.solve(trace, options, false);
}

/// Where flowed content starts: the page's top edge less the default margin.
const flow_top = core.layout.Defaults.height - core.settings.fallback_margin.top;

/// The width the solver measures without a renderer, as in these tests'
/// solves.
fn estimatedWidth(workspace: *core.layout.Workspace, node: *const model.Node) !f32 {
    var cache = metrics.MeasurementCache.init(testing.allocator, null);
    defer cache.deinit();
    return metrics.intrinsicWidth(workspace, node, &cache);
}

/// The height the solver measures without a renderer, as in these tests'
/// solves.
fn estimatedHeight(workspace: *core.layout.Workspace, node: *const model.Node, frame: model.Frame) !f32 {
    var cache = metrics.MeasurementCache.init(testing.allocator, null);
    defer cache.deinit();
    return metrics.intrinsicHeight(workspace, node, frame, &cache);
}

fn expectFloat(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, graph.ConstraintTolerance);
}

fn expectFrame(expected: model.Frame, actual: model.Frame) !void {
    try expectFloat(expected.x, actual.x);
    try expectFloat(expected.y, actual.y);
    try expectFloat(expected.width, actual.width);
    try expectFloat(expected.height, actual.height);
    try testing.expectEqual(expected.x_set, actual.x_set);
    try testing.expectEqual(expected.y_set, actual.y_set);
}

fn expectColor(expected_r: f32, expected_g: f32, expected_b: f32, actual: core.render_paint.Color) !void {
    try expectFloat(expected_r, actual.r);
    try expectFloat(expected_g, actual.g);
    try expectFloat(expected_b, actual.b);
}

fn setStringField(state: *core.DocumentState, node_id: model.NodeId, key: []const u8, value: []const u8) !void {
    try document_testing.setField(state, node_id, key, .{ .string = value });
}

fn setNumberField(state: *core.DocumentState, node_id: model.NodeId, key: []const u8, value: f32) !void {
    try document_testing.setField(state, node_id, key, .{ .number = value });
}

fn setEnumField(state: *core.DocumentState, node_id: model.NodeId, key: []const u8, enum_name: []const u8, case_name: []const u8) !void {
    try document_testing.setField(state, node_id, key, .{ .enum_case = .{
        .enum_name = enum_name,
        .case_name = case_name,
    } });
}

fn setRecordStringField(state: *core.DocumentState, node_id: model.NodeId, root_key: []const u8, field_name: []const u8, value: []const u8) !void {
    try setRecordFieldValue(state, node_id, root_key, field_name, .{ .string = value });
}

fn setRecordNumberField(state: *core.DocumentState, node_id: model.NodeId, root_key: []const u8, field_name: []const u8, value: f32) !void {
    try setRecordFieldValue(state, node_id, root_key, field_name, .{ .number = value });
}

fn setRecordEnumField(
    state: *core.DocumentState,
    node_id: model.NodeId,
    root_key: []const u8,
    field_name: []const u8,
    enum_name: []const u8,
    case_name: []const u8,
) !void {
    try setRecordFieldValue(state, node_id, root_key, field_name, .{ .enum_case = .{
        .enum_name = enum_name,
        .case_name = case_name,
    } });
}

fn setRecordFieldValue(state: *core.DocumentState, node_id: model.NodeId, root_key: []const u8, field_name: []const u8, value: core.Value) !void {
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(state.allocator);
    var iter = std.mem.splitScalar(u8, field_name, '.');
    while (iter.next()) |part| try parts.append(state.allocator, part);
    try setRecordPathValue(state, node_id, root_key, parts.items, value);
}

fn setRecordPathValue(state: *core.DocumentState, node_id: model.NodeId, root_key: []const u8, path: []const []const u8, value: core.Value) !void {
    try document_testing.setPath(state, node_id, root_key, path, value);
}

fn setVerticalFlow(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setEnumField(state, node_id, "vertical_flow", "VerticalFlow", case_name);
}

fn setLayoutCenterOffset(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStringField(state, node_id, "vertical_center_offset", value);
}

/// Code reads its layout and box from the Text record's `code` style, and
/// every other native input from its own style.
fn isCodeNode(state: *core.DocumentState, node_id: model.NodeId) bool {
    const node = state.getNode(node_id) orelse return false;
    const content = model.nodeTextContent(node) orelse return false;
    const kind = content.field("kind") orelse return false;
    return kind == .enum_case and std.mem.eql(u8, kind.enum_case.case_name, "code");
}

fn setStyleValue(state: *core.DocumentState, node_id: model.NodeId, field_name: []const u8, value: core.Value) !void {
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(state.allocator);
    var iter = std.mem.splitScalar(u8, field_name, '.');
    while (iter.next()) |part| try parts.append(state.allocator, part);
    if (isCodeNode(state, node_id)) return setRecordPathValue(state, node_id, "code", parts.items, value);
    if (parts.items.len == 1) return document_testing.setField(state, node_id, parts.items[0], value);
    try setRecordPathValue(state, node_id, parts.items[0], parts.items[1..], value);
}

fn setLayoutWrap(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setStyleValue(state, node_id, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = case_name } });
}

fn setLayoutSpacingAfter(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStyleValue(state, node_id, "spacing_after", .{ .string = value });
}

fn setTextParse(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setRecordEnumField(state, node_id, "content", "markup", "TextMarkup", case_name);
}

fn setTextSize(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStringField(state, node_id, "size", value);
}

fn setTextLineHeight(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStringField(state, node_id, "line_height", value);
}

fn setTextMathScale(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordStringField(state, node_id, "math", "scale", value);
}

fn setTextMarkdownBoldColor(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordStringField(state, node_id, "markdown", "bold.color", value);
}

fn setTextMarkdownBoldWeight(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordStringField(state, node_id, "markdown", "bold.weight", value);
}

fn setTextMarkdownItalicStyle(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setRecordEnumField(state, node_id, "markdown", "italic.style", "FontStyle", case_name);
}

fn setTextFontFamily(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordPathValue(state, node_id, "font", &.{"family"}, .{ .string = value });
}

fn setTextFontWeight(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordPathValue(state, node_id, "font", &.{"weight"}, .{ .string = value });
}

fn setTextFontStyle(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setRecordPathValue(state, node_id, "font", &.{"style"}, .{ .enum_case = .{ .enum_name = "FontStyle", .case_name = case_name } });
}

fn setTextFontStretch(state: *core.DocumentState, node_id: model.NodeId, case_name: []const u8) !void {
    try setRecordPathValue(state, node_id, "font", &.{"stretch"}, .{ .enum_case = .{ .enum_name = "FontStretch", .case_name = case_name } });
}

fn setTextCodeFontFamily(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordPathValue(state, node_id, "code", &.{ "font", "family" }, .{ .string = value });
}

fn setTextCodeFontWeight(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setRecordPathValue(state, node_id, "code", &.{ "font", "weight" }, .{ .string = value });
}

fn setChromePadX(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStyleValue(state, node_id, "box.padding_x", .{ .string = value });
}

fn setChromePadY(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStyleValue(state, node_id, "box.padding_y", .{ .string = value });
}

fn setChromeStrokeWidth(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStyleValue(state, node_id, "box.stroke.color", .{ .string = "0,0,0" });
    try setStyleValue(state, node_id, "box.stroke.width", .{ .string = value });
}

fn setBottomRuleWidth(state: *core.DocumentState, node_id: model.NodeId, value: []const u8) !void {
    try setStyleValue(state, node_id, "box.bottom_rule.stroke.color", .{ .string = "0,0,0" });
    try setStyleValue(state, node_id, "box.bottom_rule.stroke.width", .{ .string = value });
}

fn expectSelfConstraintSize(expected: f32, actual: graph.SelfConstraint) !void {
    switch (actual) {
        .size => |size| try expectFloat(expected, size),
        else => return error.ExpectedSelfConstraintSize,
    }
}

test "layout graph spec: anchors map to axes and frame coordinates" {
    try testing.expectEqual(model.Axis.horizontal, graph.anchorAxis(.left));
    try testing.expectEqual(model.Axis.horizontal, graph.anchorAxis(.right));
    try testing.expectEqual(model.Axis.horizontal, graph.anchorAxis(.center_x));
    try testing.expectEqual(model.Axis.vertical, graph.anchorAxis(.top));
    try testing.expectEqual(model.Axis.vertical, graph.anchorAxis(.bottom));
    try testing.expectEqual(model.Axis.vertical, graph.anchorAxis(.center_y));

    const frame = model.Frame{ .x = 10, .y = 20, .width = 100, .height = 50, .x_set = true, .y_set = true };
    try expectFloat(10, graph.anchorValue(frame, .left));
    try expectFloat(110, graph.anchorValue(frame, .right));
    try expectFloat(60, graph.anchorValue(frame, .center_x));
    try expectFloat(20, graph.anchorValue(frame, .bottom));
    try expectFloat(70, graph.anchorValue(frame, .top));
    try expectFloat(45, graph.anchorValue(frame, .center_y));
}

test "layout graph spec: axis reconciliation derives missing anchors from any two independent facts" {
    var from_edges = model.AxisState{ .start = 10, .end = 70 };
    try testing.expect(try graph.reconcileAxisState(&from_edges));
    try expectFloat(60, from_edges.size.?);
    try expectFloat(40, from_edges.center.?);
    try testing.expect(!try graph.reconcileAxisState(&from_edges));

    var from_center = model.AxisState{ .center = 50, .size = 20 };
    try testing.expect(try graph.reconcileAxisState(&from_center));
    try expectFloat(40, from_center.start.?);
    try expectFloat(60, from_center.end.?);
}

test "layout graph spec: reconciliation reports conflicts and negative sizes" {
    var conflict = model.AxisState{ .start = 0, .end = 10, .size = 9 };
    try testing.expectError(error.ConstraintConflict, graph.reconcileAxisState(&conflict));

    var negative = model.AxisState{ .start = 20, .end = 10 };
    try testing.expectError(error.NegativeFrameSize, graph.reconcileAxisState(&negative));
}

test "layout graph spec: self-referential anchor pairs define sizes when roles differ" {
    const width = model.Constraint{
        .target_node = 1,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = 1, .anchor = .left } },
        .offset = 120,
    };
    try expectSelfConstraintSize(120, graph.classifySelfConstraint(width, .horizontal));

    const centered = model.Constraint{
        .target_node = 1,
        .target_anchor = .center_x,
        .source = .{ .node = .{ .node_id = 1, .anchor = .left } },
        .offset = 35,
    };
    try expectSelfConstraintSize(70, graph.classifySelfConstraint(centered, .horizontal));

    const same_role = model.Constraint{
        .target_node = 1,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = 1, .anchor = .right } },
        .offset = 120,
    };
    switch (graph.classifySelfConstraint(same_role, .horizontal)) {
        .conflict => {},
        else => return error.ExpectedSelfConstraintConflict,
    }

    const tautology = model.Constraint{
        .target_node = 1,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = 1, .anchor = .right } },
        .offset = 0,
    };
    switch (graph.classifySelfConstraint(tautology, .horizontal)) {
        .tautology => {},
        else => return error.ExpectedSelfConstraintTautology,
    }

    const wrong_axis = model.Constraint{
        .target_node = 1,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = 1, .anchor = .top } },
        .offset = 120,
    };
    switch (graph.classifySelfConstraint(wrong_axis, .horizontal)) {
        .none => {},
        else => return error.ExpectedSelfConstraintNone,
    }
}

test "layout graph spec: shifting an axis moves anchors without changing size" {
    var state = model.AxisState{ .start = 10, .end = 30, .center = 20, .size = 20 };
    try testing.expect(graph.shiftAxisState(&state, 5));
    try expectFloat(15, state.start.?);
    try expectFloat(35, state.end.?);
    try expectFloat(25, state.center.?);
    try expectFloat(20, state.size.?);
    try testing.expect(!graph.shiftAxisState(&state, graph.ConstraintTolerance / 2));
}

test "layout graph spec: sourced anchor updates preserve default size" {
    const constraint = model.Constraint{
        .target_node = 2,
        .target_anchor = .left,
        .source = .{ .node = .{ .node_id = 1, .anchor = .right } },
        .offset = 20,
    };

    var state = model.AxisState{
        .start = 220,
        .end = 260,
        .center = 240,
        .size = 40,
        .start_source = constraint,
        .size_is_default = true,
    };

    try testing.expect(try graph.setAxisAnchor(&state, .left, 120, constraint));
    try expectFloat(120, state.start.?);
    try expectFloat(40, state.size.?);
    try testing.expect(state.end == null);
    try testing.expect(state.center == null);

    try testing.expect(try graph.reconcileAxisState(&state));
    try expectFloat(160, state.end.?);
    try expectFloat(140, state.center.?);

    const explicit_size = model.Constraint{
        .target_node = 2,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = 2, .anchor = .left } },
        .offset = 40,
    };
    var explicit = model.AxisState{
        .start = 220,
        .end = 260,
        .center = 240,
        .size = 40,
        .start_source = constraint,
        .size_source = explicit_size,
    };

    try testing.expect(try graph.setAxisAnchor(&explicit, .left, 120, constraint));
    try expectFloat(120, explicit.start.?);
    try expectFloat(40, explicit.size.?);
    try testing.expect(explicit.end == null);
    try testing.expect(explicit.center == null);

    try testing.expect(try graph.reconcileAxisState(&explicit));
    try expectFloat(160, explicit.end.?);
    try expectFloat(140, explicit.center.?);
}

test "layout graph spec: hard anchors move default-sized states" {
    const constraint = model.Constraint{
        .target_node = 2,
        .target_anchor = .center_y,
        .source = .{ .node = .{ .node_id = 1, .anchor = .center_y } },
        .offset = 0,
    };

    var state = model.AxisState{
        .start = 10,
        .end = 50,
        .center = 30,
        .size = 40,
        .size_is_default = true,
    };

    try testing.expect(try graph.moveDefaultSizedAnchor(&state, .center_y, 80, constraint));
    try expectFloat(80, state.center.?);
    try expectFloat(40, state.size.?);
    try testing.expect(state.start == null);
    try testing.expect(state.end == null);

    try testing.expect(try graph.reconcileAxisState(&state));
    try expectFloat(60, state.start.?);
    try expectFloat(100, state.end.?);
}

test "layout graph spec: page graph indexes direct page children and filters axis constraints" {
    var state = try initEmptyDocumentState();
    defer state.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    _ = try document_testing.group(&state, page, &.{ a, b }, .{ .label = "group" });

    try state.constraints.addAnchor(state.allocator, a, .left, .{ .page = .left }, 10, .{ .label = "a-left" });
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .page = .top }, -10, .{ .label = "a-top" });
    try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 20, .{ .label = "b-left" });

    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();

    try testing.expectEqual(@as(usize, 3), page_graph.len());
    try testing.expect(page_graph.indexOf(a) != null);
    try testing.expect(page_graph.indexOf(b) != null);
    try testing.expect(page_graph.hasTargetConstraint(a, .horizontal, &.{}));
    try testing.expect(page_graph.hasTargetConstraint(a, .vertical, &.{}));
    try testing.expect(!page_graph.hasTargetConstraint(b, .vertical, &.{}));

    try testing.expectEqual(@as(usize, 2), page_graph.constraintsOnAxis(.horizontal).len);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, page_graph.targetConstraintIndexes(a));
    try testing.expectEqualSlices(usize, &.{2}, page_graph.targetConstraintIndexes(b));
    try testing.expectEqual(a, page_graph.constraintTargetingAnchor(b, .left).?.source.node.node_id);
    try testing.expect(page_graph.constraintTargetingAnchor(b, .top) == null);
}

test "layout graph spec: implicit constraint objects stay page local" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const first_page = try state.addPage("First");
    const second_page = try state.addPage("Second");
    const placed = try document_testing.native(&state, first_page, "placed", .text, "placed");
    const helper = state.graph.document_id;
    const foreign = try document_testing.native(&state, second_page, "foreign", .text, "foreign");
    try state.constraints.addAnchor(state.allocator, placed, .top, .{ .node = .{ .node_id = helper, .anchor = .top } }, 10, .{ .label = "helper-top" });
    try state.constraints.addAnchor(state.allocator, placed, .left, .{ .node = .{ .node_id = foreign, .anchor = .left } }, 20, .{ .label = "foreign-left" });

    var first_graph = try initPageGraph(&state, first_page);
    defer first_graph.deinit();
    try testing.expect(first_graph.indexOf(placed) != null);
    try testing.expect(first_graph.indexOf(helper) == null);
    try testing.expect(first_graph.indexOf(foreign) == null);

    var second_graph = try initPageGraph(&state, second_page);
    defer second_graph.deinit();
    try testing.expect(second_graph.indexOf(foreign) != null);
    try testing.expect(second_graph.indexOf(placed) == null);
}

test "layout graph spec: constraint classification names layout dependency roles" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const group_id = try document_testing.group(&state, page, &.{ a, b }, .{ .label = "group" });

    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();

    try testing.expectEqual(graph.ConstraintClass.page_source, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = a,
        .target_anchor = .left,
        .source = .{ .page = .left },
        .offset = 10,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.normal, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = b,
        .target_anchor = .left,
        .source = .{ .node = .{ .node_id = a, .anchor = .right } },
        .offset = 20,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.self_size, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = a,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = a, .anchor = .left } },
        .offset = 120,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.self_anchor, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = a,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = a, .anchor = .right } },
        .offset = 120,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.group_target, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = group_id,
        .target_anchor = .left,
        .source = .{ .page = .left },
        .offset = 0,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.group_source, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = a,
        .target_anchor = .left,
        .source = .{ .node = .{ .node_id = group_id, .anchor = .right } },
        .offset = 0,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.wrong_axis, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = a,
        .target_anchor = .top,
        .source = .{ .page = .top },
        .offset = 0,
    }, .horizontal));

    try testing.expectEqual(graph.ConstraintClass.external_source, page_graph.constraintClass(try state_layout.work(), .{
        .target_node = 9999,
        .target_anchor = .left,
        .source = .{ .page = .left },
        .offset = 0,
    }, .horizontal));
}

test "layout graph spec: axis workspaces seed known frames only without target constraints" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const unconstrained = try document_testing.native(&state, page, "free", .text, "Free");
    const constrained = try document_testing.native(&state, page, "fixed", .text, "Fixed");

    (try state_layout.frame(unconstrained)).* = .{ .x = 10, .y = 20, .width = 30, .height = 40, .x_set = true, .y_set = true };
    (try state_layout.frame(constrained)).* = .{ .x = 100, .y = 200, .width = 50, .height = 60, .x_set = true, .y_set = true };
    try state.constraints.addAnchor(state.allocator, constrained, .left, .{ .page = .left }, 15, .{ .label = "fixed-left" });

    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();
    var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .horizontal);
    defer workspace.deinit();

    const free_state = workspace.stateOfConst(unconstrained).?;
    try expectFloat(10, free_state.start.?);
    try expectFloat(40, free_state.end.?);
    try expectFloat(25, free_state.center.?);
    try expectFloat(30, free_state.size.?);

    const fixed_state = workspace.stateOfConst(constrained).?;
    try testing.expect(fixed_state.start == null);
    try testing.expect(fixed_state.end == null);
    try testing.expect(fixed_state.center == null);
    try testing.expect(fixed_state.size == null);
}

test "axis propagation completes long dependency chains in either constraint order" {
    const count = 1100;
    for ([_]bool{ false, true }) |reversed| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Long chain");
        var nodes: [count]model.NodeId = undefined;
        for (&nodes) |*node| node.* = try document_testing.native(&state, page, "cell", .text, "x");
        for (1..count) |position| {
            const index = if (reversed) count - position else position;
            try state.constraints.addAnchor(state.allocator, nodes[index], .left, .{ .node = .{ .node_id = nodes[index - 1], .anchor = .right } }, 1, .{ .label = "chain" });
        }
        try state.constraints.addAnchor(state.allocator, nodes[0], .left, .{ .page = .left }, 0, .{ .label = "start" });
        var page_graph = try initPageGraph(&state, page);
        defer page_graph.deinit();
        var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .horizontal);
        defer workspace.deinit();
        for (workspace.states) |*axis_state| axis_state.size = 10;
        _ = try solver.runPageAxisPass(try state_layout.work(), &workspace, .{});
        for (nodes, 0..) |node, index| {
            const placed = workspace.stateOfConst(node).?;
            try testing.expect(placed.start != null and placed.end != null);
            try expectFloat(@as(f32, @floatFromInt(index * 11)), placed.start.?);
            try expectFloat(@as(f32, @floatFromInt(index * 11 + 10)), placed.end.?);
        }
        try testing.expectEqual(@as(usize, 0), (try state_layout.work()).diagnostics.constraint_failures.items.len);
        var cancellation = LayoutCancellationCounter{ .cancel_after = 20 };
        try testing.expectError(error.Canceled, solver.runPageAxisPass(try state_layout.work(), &workspace, .{
            .cancellation = .{ .context = &cancellation, .is_canceled = cancelLayoutAfterCheck },
        }));
    }
}

test "axis propagation resolves deep groups in either node order" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Deep groups");
    const leaf = try document_testing.native(&state, page, "leaf", .text, "x");
    var outer = leaf;
    for (0..128) |_| outer = try document_testing.group(&state, page, &.{outer}, .{ .label = "group" });
    try state.constraints.addAnchor(state.allocator, outer, .left, .{ .page = .left }, 100, .{ .label = "outer-left" });
    var inputs = try core.layout.partition.Document.init(testing.allocator, &state);
    defer inputs.deinit(testing.allocator);
    for (0..2) |_| {
        var page_graph = try graph.PageLayoutGraph.init(testing.allocator, try state_layout.work(), inputs.pages[0]);
        defer page_graph.deinit();
        var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .horizontal);
        defer workspace.deinit();
        workspace.stateOf(leaf).?.* = .{ .start = 10, .size = 20 };
        _ = try solver.runPageAxisPass(try state_layout.work(), &workspace, .{});
        for (workspace.states) |placed| {
            try testing.expect(placed.start != null and placed.end != null);
            try expectFloat(100, placed.start.?);
            try expectFloat(120, placed.end.?);
        }
        try testing.expect(!(try solver.runPageAxisPass(try state_layout.work(), &workspace, .{})));
        std.mem.reverse(model.NodeId, inputs.pages[0].node_ids);
    }
    try testing.expectEqual(@as(usize, 0), (try state_layout.work()).diagnostics.constraint_failures.items.len);
}

test "layout exhaustion survives isolated jobs and cannot be applied" {
    for ([_]usize{ 1, 2 }) |jobs| {
        for ([_]bool{ false, true }) |record_diagnostics| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            for (0..2) |_| {
                const page = try state.addPage("Unconverged group");
                const child = try document_testing.native(&state, page, "child", .text, "x");
                const group = try document_testing.group(&state, page, &.{child}, .{ .label = "group" });
                try state.constraints.addAnchor(state.allocator, child, .left, .{ .page = .left }, 0, .{ .label = "child-left" });
                try state.constraints.addAnchor(state.allocator, child, .right, .{ .node = .{ .node_id = child, .anchor = .left } }, 10, .{ .label = "child-width" });
                try state.constraints.addAnchor(state.allocator, group, .left, .{ .node = .{ .node_id = child, .anchor = .right } }, 10, .{ .label = "group-after-child" });
            }
            const options = graph.SolveOptions{ .jobs = jobs, .io = testing.io, .record_diagnostics = record_diagnostics };
            var result = try solver.solveDocument(&state, null, options);
            defer result.deinit(testing.allocator);
            for (result.pages) |*page| {
                try testing.expect(!page.converged);
                try testing.expectError(error.LayoutDidNotConverge, page.validate());
                var failures = page.constraintFailures();
                try testing.expect(failures.next() == null);
                try testing.expectEqual(@as(usize, if (record_diagnostics) 1 else 0), page.diagnostics.len);
                if (record_diagnostics) {
                    const diagnostic = page.diagnostics[0];
                    try testing.expectEqual(page.page_id, diagnostic.page_id.?);
                    try testing.expectEqual(model.DiagnosticSeverity.@"error", diagnostic.severity);
                    try testing.expectEqual(model.LayoutConvergenceStage.group_constraints, diagnostic.data.layout_nonconvergence.stage);
                    try testing.expectEqual(diagnostic.data.layout_nonconvergence.limit, diagnostic.data.layout_nonconvergence.iterations);
                    try testing.expectEqualStrings("group-after-child", diagnostic.origin.?.label.?);
                    try testing.expect(diagnostic.data.layout_nonconvergence.constraint != null);
                    const message = try diagnostic_report.formatDiagnosticLine(testing.allocator, diagnostic, &state);
                    defer testing.allocator.free(message);
                    try testing.expect(std.mem.indexOf(u8, message, "LayoutDidNotConverge: the horizontal layout did not settle while solving group constraints") != null);
                }
            }
            try testing.expectError(error.LayoutDidNotConverge, result.validate());
            var detailed = try solver.finalizeDocument(&state, null, options);
            defer detailed.deinit(testing.allocator);
            try testing.expectError(error.LayoutDidNotConverge, detailed.validate());
            try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
        }
    }
}

test "layout solver: final validation rejects unsatisfied hard constraints" {
    var self_conflict = try initEmptyDocumentState();
    defer self_conflict.deinit();
    var self_conflict_layout = LayoutFixture.init(&self_conflict);
    defer self_conflict_layout.deinit();

    const self_page = try self_conflict.addPage("Page");
    const object = try document_testing.native(&self_conflict, self_page, "body", .text, "A");
    try self_conflict.constraints.addAnchor(self_conflict.allocator, object, .top, .{ .node = .{ .node_id = object, .anchor = .top } }, 100, .{ .label = "self-top" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&self_conflict_layout));

    var cycle = try initEmptyDocumentState();
    defer cycle.deinit();
    var cycle_layout = LayoutFixture.init(&cycle);
    defer cycle_layout.deinit();

    const cycle_page = try cycle.addPage("Page");
    const a = try document_testing.native(&cycle, cycle_page, "a", .text, "A");
    const b = try document_testing.native(&cycle, cycle_page, "b", .text, "B");
    try cycle.constraints.addAnchor(cycle.allocator, a, .top, .{ .node = .{ .node_id = b, .anchor = .top } }, 10, .{ .label = "a-top" });
    try cycle.constraints.addAnchor(cycle.allocator, b, .top, .{ .node = .{ .node_id = a, .anchor = .top } }, 10, .{ .label = "b-top" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&cycle_layout));
}

test "layout solver: conflicting hard constraints on one anchor report only the conflict" {
    const Case = struct { anchor: model.Anchor, page_anchor: model.Anchor };
    const cases = [_]Case{
        .{ .anchor = .left, .page_anchor = .left },
        .{ .anchor = .top, .page_anchor = .top },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |record_diagnostics| {
            var state = try initEmptyDocumentState();
            defer state.deinit();

            const page = try state.addPage("Page");
            const object = try document_testing.native(&state, page, "body", .text, "A");
            const peer = try document_testing.native(&state, page, "peer", .text, "B");
            try state.constraints.addAnchor(state.allocator, object, case.anchor, .{ .page = case.page_anchor }, 10, .{ .label = "first" });
            try state.constraints.addAnchor(state.allocator, object, case.anchor, .{ .node = .{ .node_id = peer, .anchor = case.anchor } }, 0, .{ .label = "peer" });
            try state.constraints.addAnchor(state.allocator, peer, case.anchor, .{ .page = case.page_anchor }, 50, .{ .label = "peer-anchor" });
            try state.constraints.addAnchor(state.allocator, object, case.anchor, .{ .page = case.page_anchor }, 90, .{ .label = "second" });

            const options = graph.SolveOptions{ .io = testing.io, .record_diagnostics = record_diagnostics };
            var result = try solver.solveDocument(&state, null, options);
            defer result.deinit(testing.allocator);
            const solved = &result.pages[0];
            try testing.expect(solved.converged);
            try testing.expect(solved.failure == null);
            for (solved.diagnostics) |diagnostic| {
                try testing.expect(diagnostic.data != .layout_nonconvergence);
            }
            var failures = solved.constraintFailures();
            const failure = failures.next() orelse return error.ExpectedConstraintConflict;
            try testing.expectEqual(model.ConstraintFailureKind.conflict, failure.kind);
            try testing.expectError(error.ConstraintConflict, solved.validate());
        }
    }
}

test "layout solver: consistent constraint cycles are fixed by fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .node = .{ .node_id = b, .anchor = .top } }, 0, .{ .label = "a-top" });
    try state.constraints.addAnchor(state.allocator, b, .top, .{ .node = .{ .node_id = a, .anchor = .top } }, 0, .{ .label = "b-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(a)).*.y_set);
    try testing.expect((try state_layout.frame(b)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(b)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: tautological self-anchor constraints do not block fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "A");
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .node = .{ .node_id = object, .anchor = .top } }, 0, .{ .label = "self-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(object)).*.x_set);
    try testing.expect((try state_layout.frame(object)).*.y_set);
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: vertical fallback tries alternate roots in incomplete components" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const panel = try document_testing.native(&state, page, "panel", .text, "");
    const body = try document_testing.native(&state, page, "body", .text, "content");
    try state.constraints.addAnchor(state.allocator, panel, .left, .{ .page = .left }, 52, .{ .label = "panel-left" });
    try state.constraints.addAnchor(state.allocator, panel, .right, .{ .page = .right }, -52, .{ .label = "panel-right" });
    try state.constraints.addAnchor(state.allocator, body, .left, .{ .page = .left }, 72, .{ .label = "body-left" });
    try state.constraints.addAnchor(state.allocator, body, .right, .{ .page = .right }, -72, .{ .label = "body-right" });
    try state.constraints.addAnchor(state.allocator, panel, .top, .{ .node = .{ .node_id = body, .anchor = .top } }, 16, .{ .label = "panel-top" });
    try state.constraints.addAnchor(state.allocator, panel, .bottom, .{ .node = .{ .node_id = body, .anchor = .bottom } }, -16, .{ .label = "panel-bottom" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(panel)).*.y_set);
    try testing.expect((try state_layout.frame(body)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(body)).*, .top) + 16, graph.anchorValue((try state_layout.frame(panel)).*, .top));
    try expectFloat(graph.anchorValue((try state_layout.frame(body)).*, .bottom) - 16, graph.anchorValue((try state_layout.frame(panel)).*, .bottom));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: constraint-referenced objects participate in fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const placed = try document_testing.native(&state, page, "placed", .text, "placed");
    const referenced = try document_testing.native(&state, page, "referenced", .text, "referenced");
    try state.constraints.addAnchor(state.allocator, placed, .top, .{ .node = .{ .node_id = referenced, .anchor = .top } }, 10, .{ .label = "placed-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(placed)).*.y_set);
    try testing.expect((try state_layout.frame(referenced)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(referenced)).*, .top) + 10, graph.anchorValue((try state_layout.frame(placed)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: size-only constraints still receive fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "content");
    try state.constraints.addAnchor(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, 240, .{ .label = "object-width" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .node = .{ .node_id = object, .anchor = .bottom } }, 96, .{ .label = "object-height" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(object)).*.x_set);
    try testing.expect((try state_layout.frame(object)).*.y_set);
    try expectFloat(240, (try state_layout.frame(object)).*.width);
    try expectFloat(96, (try state_layout.frame(object)).*.height);
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: page-dependent group children receive local vertical fallback" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const ruler = try document_testing.native(&state, page, "rule", .text, "");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const body = try document_testing.native(&state, page, "body", .text, "Body");
    _ = try document_testing.group(&state, page, &.{ ruler, title }, .{ .label = "head" });
    try setTextLineHeight(&state, ruler, "4");
    try setLayoutSpacingAfter(&state, ruler, "12");
    try state.constraints.addAnchor(state.allocator, ruler, .top, .{ .page = .top }, -200, .{ .label = "rule-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(ruler)).*.y_set);
    try testing.expect((try state_layout.frame(title)).*.y_set);
    try testing.expect((try state_layout.frame(body)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(ruler)).*, .bottom) - 12, graph.anchorValue((try state_layout.frame(title)).*, .top));
    try expectFloat(flow_top, graph.anchorValue((try state_layout.frame(body)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: fallback does not conflict with a nested group target" {
    {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Nested group");
        const a = try document_testing.native(&state, page, "a", .text, "A");
        const b = try document_testing.native(&state, page, "b", .text, "B");
        const c = try document_testing.native(&state, page, "c", .text, "C");
        const inner = try document_testing.group(&state, page, &.{ b, c }, null);
        _ = try document_testing.group(&state, page, &.{ a, inner }, null);
        for ([_]model.NodeId{ a, b, c }, [_]f32{ 120, 180, 90 }, [_]f32{ 80, 60, 50 }) |node_id, width, height| {
            try state.constraints.addAnchor(state.allocator, node_id, .right, .{ .node = .{ .node_id = node_id, .anchor = .left } }, width, null);
            try state.constraints.addAnchor(state.allocator, node_id, .top, .{ .node = .{ .node_id = node_id, .anchor = .bottom } }, height, null);
        }
        try state.constraints.addAnchor(state.allocator, a, .left, .{ .page = .left }, 80, null);
        try state.constraints.addAnchor(state.allocator, a, .top, .{ .page = .top }, -80, null);
        try state.constraints.addAnchor(state.allocator, c, .left, .{ .node = .{ .node_id = b, .anchor = .left } }, 0, null);
        try state.constraints.addAnchor(state.allocator, c, .top, .{ .node = .{ .node_id = b, .anchor = .bottom } }, -32, null);
        try state.constraints.addAnchor(state.allocator, inner, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
        try state.constraints.addAnchor(state.allocator, inner, .top, .{ .node = .{ .node_id = a, .anchor = .top } }, 0, null);

        try solveDocumentState(&state_layout);

        try testing.expect(!(state_layout.result.failureCount() != 0));
        const a_frame = (try state_layout.frame(a)).*;
        const b_frame = (try state_layout.frame(b)).*;
        const c_frame = (try state_layout.frame(c)).*;
        try expectFloat(80, a_frame.x);
        try expectFloat(core.layout.Defaults.height - 80, graph.anchorValue(a_frame, .top));
        try expectFloat(a_frame.x + a_frame.width + 32, b_frame.x);
        try expectFloat(graph.anchorValue(a_frame, .top), graph.anchorValue(b_frame, .top));
        try expectFloat(b_frame.x, c_frame.x);
        try expectFloat(b_frame.y - 32, graph.anchorValue(c_frame, .top));
        try expectFloat(142, (try state_layout.frame(inner)).*.height);
    }
}

test "layout graph: affine cuts wait for and use the source axis extent" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Affine cuts");
    const child = try document_testing.native(&state, page, "body", .text, "A");
    const group = try document_testing.group(&state, page, &.{child}, null);
    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();
    var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .horizontal);
    defer workspace.deinit();
    const cut = model.Constraint{
        .target_node = child,
        .target_anchor = .right,
        .source = .{ .node = .{ .node_id = group, .anchor = .left } },
        .source_extent_factor = 1.0 / 3.0,
        .offset = -20,
        .group_split = true,
    };
    workspace.stateOf(group).?.* = .{ .start = 100 };
    try testing.expect((try graph.constraintAffineSourceValue(try state_layout.work(), &workspace, cut)) == null);
    workspace.stateOf(group).?.size = 900;
    try expectFloat(400, (try graph.constraintAffineSourceValue(try state_layout.work(), &workspace, cut)).?);
    workspace.stateOf(group).?.size = 1200;
    try expectFloat(500, (try graph.constraintAffineSourceValue(try state_layout.work(), &workspace, cut)).?);
}

test "layout groups: soft positions preserve hard anchors and tight sizes" {
    for ([_]model.Anchor{ .top, .bottom, .center_y }) |hard_anchor| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Group fallback");
        const child = try document_testing.native(&state, page, "body", .text, "A");
        const group = try document_testing.group(&state, page, &.{child}, null);
        try state.constraints.addAnchor(state.allocator, group, hard_anchor, .{ .page = .bottom }, 400, null);
        var page_graph = try initPageGraph(&state, page);
        defer page_graph.deinit();
        var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .vertical);
        defer workspace.deinit();
        workspace.stateOf(child).?.* = .{ .start = 0, .end = 80, .center = 40, .size = 80 };
        workspace.soft_constraints = &.{.{
            .target_node = group,
            .target_anchor = .top,
            .source = .{ .page = .bottom },
            .offset = 300,
        }};

        _ = try core.layout.groups.applyTargetConstraints(try state_layout.work(), &workspace, .{});

        try testing.expect(!(state_layout.result.failureCount() != 0));
        const group_state = workspace.stateOfConst(group).?.*;
        try expectFloat(400, graph.axisAnchorValue(group_state, hard_anchor).?);
        try expectFloat(80, group_state.size.?);
        try expectFloat(group_state.start.?, workspace.stateOfConst(child).?.start.?);
        try expectFloat(group_state.end.?, workspace.stateOfConst(child).?.end.?);
    }
}

test "layout solver: a page-positioned object does not affect page flow" {
    var baseline = try initEmptyDocumentState();
    defer baseline.deinit();
    var baseline_layout = LayoutFixture.init(&baseline);
    defer baseline_layout.deinit();

    const baseline_page = try baseline.addPage("Page");
    const baseline_title = try document_testing.native(&baseline, baseline_page, "title", .text, "Title");
    const baseline_rule = try document_testing.native(&baseline, baseline_page, "rule", .text, "");
    _ = try document_testing.group(&baseline, baseline_page, &.{ baseline_title, baseline_rule }, .{ .label = "head" });
    const baseline_body = try document_testing.native(&baseline, baseline_page, "body", .text, "Body");
    try setTextLineHeight(&baseline, baseline_title, "44");
    try setTextLineHeight(&baseline, baseline_rule, "2");
    try setLayoutSpacingAfter(&baseline, baseline_rule, "48");
    try setTextLineHeight(&baseline, baseline_body, "70");
    try baseline.constraints.addAnchor(baseline.allocator, baseline_title, .top, .{ .page = .top }, -56, .{ .label = "title-top" });
    try baseline.constraints.addAnchor(baseline.allocator, baseline_rule, .top, .{ .node = .{ .node_id = baseline_title, .anchor = .bottom } }, -14, .{ .label = "rule-below-title" });
    try solveDocumentState(&baseline_layout);

    var decorated = try initEmptyDocumentState();
    defer decorated.deinit();
    var decorated_layout = LayoutFixture.init(&decorated);
    defer decorated_layout.deinit();

    const decorated_page = try decorated.addPage("Page");
    const page_number = try document_testing.native(&decorated, decorated_page, "pageno", .text, "1");
    try setTextLineHeight(&decorated, page_number, "16");
    try setLayoutSpacingAfter(&decorated, page_number, "0");
    try decorated.constraints.addAnchor(decorated.allocator, page_number, .bottom, .{ .page = .bottom }, 20, .{ .label = "pageno-bottom" });

    const decorated_title = try document_testing.native(&decorated, decorated_page, "title", .text, "Title");
    const decorated_rule = try document_testing.native(&decorated, decorated_page, "rule", .text, "");
    const decorated_head = try document_testing.group(&decorated, decorated_page, &.{ decorated_title, decorated_rule }, .{ .label = "head" });
    const decorated_body = try document_testing.native(&decorated, decorated_page, "body", .text, "Body");
    try setTextLineHeight(&decorated, decorated_title, "44");
    try setTextLineHeight(&decorated, decorated_rule, "2");
    try setLayoutSpacingAfter(&decorated, decorated_rule, "48");
    try setTextLineHeight(&decorated, decorated_body, "70");
    try decorated.constraints.addAnchor(decorated.allocator, decorated_title, .top, .{ .page = .top }, -56, .{ .label = "title-top" });
    try decorated.constraints.addAnchor(decorated.allocator, decorated_rule, .top, .{ .node = .{ .node_id = decorated_title, .anchor = .bottom } }, -14, .{ .label = "rule-below-title" });
    try solveDocumentState(&decorated_layout);

    try testing.expectEqualSlices(model.NodeId, &.{ page_number, decorated_title, decorated_rule, decorated_head, decorated_body }, decorated.placementRootsOf(decorated_page));
    try expectFrame((try baseline_layout.frame(baseline_title)).*, (try decorated_layout.frame(decorated_title)).*);
    try expectFrame((try baseline_layout.frame(baseline_rule)).*, (try decorated_layout.frame(decorated_rule)).*);
    try expectFrame((try baseline_layout.frame(baseline_body)).*, (try decorated_layout.frame(decorated_body)).*);
    try expectFloat(20, graph.anchorValue((try decorated_layout.frame(page_number)).*, .bottom));
    try testing.expect(!(decorated_layout.result.failureCount() != 0));
}

test "layout solver: page-positioned components leave unrelated vertical flow unchanged" {
    for ([_][]const u8{ "top", "center" }) |policy| {
        for ([_]bool{ false, true }) |anchor_group| {
            {
                var state = try initEmptyDocumentState();
                defer state.deinit();
                var state_layout = LayoutFixture.init(&state);
                defer state_layout.deinit();
                const page = try state.addPage("Page anchors");
                try setVerticalFlow(&state, page, policy);

                const heading = try document_testing.native(&state, page, "heading", .text, "Heading");
                const note = try document_testing.native(&state, page, "note", .text, "Note");
                const fixed = if (anchor_group) try document_testing.group(&state, page, &.{ heading, note }, null) else heading;
                const first = try document_testing.native(&state, page, "body", .text, "First");
                const second = try document_testing.native(&state, page, "body", .text, "Second");

                try setTextLineHeight(&state, heading, "40");
                try setTextLineHeight(&state, note, "30");
                try setLayoutSpacingAfter(&state, note, "120");
                try setTextLineHeight(&state, first, "80");
                try setLayoutSpacingAfter(&state, first, "24");
                try setTextLineHeight(&state, second, "60");
                try setLayoutSpacingAfter(&state, second, "0");
                try addFixedSize(&state, heading, 100, 40);
                try addFixedSize(&state, note, 100, 30);
                try state.constraints.addAnchor(state.allocator, if (anchor_group) fixed else heading, .top, .{ .page = .bottom }, 400, null);
                try state.constraints.addAnchor(state.allocator, note, .top, .{ .node = .{ .node_id = heading, .anchor = .bottom } }, -16, null);
                // Horizontal page anchors leave vertical flow available.
                try state.constraints.addAnchor(state.allocator, first, .left, .{ .page = .left }, 180, null);
                try state.constraints.addAnchor(state.allocator, second, .right, .{ .page = .right }, -180, null);

                try solveDocumentState(&state_layout);

                try testing.expect(!(state_layout.result.failureCount() != 0));
                const first_frame = (try state_layout.frame(first)).*;
                const second_frame = (try state_layout.frame(second)).*;
                const expected_top = if (std.mem.eql(u8, policy, "center"))
                    (core.layout.Defaults.height + 80 + 24 + 60) / 2
                else
                    flow_top;
                try expectFloat(expected_top, graph.anchorValue(first_frame, .top));
                try expectFloat(expected_top - 80 - 24, graph.anchorValue(second_frame, .top));
                try expectFloat(180, graph.anchorValue(first_frame, .left));
                try expectFloat(core.layout.Defaults.width - 180, graph.anchorValue(second_frame, .right));
                try expectFloat(400, graph.anchorValue((try state_layout.frame(heading)).*, .top));
                try expectFloat(344, graph.anchorValue((try state_layout.frame(note)).*, .top));
            }
        }
    }
}

test "layout solver: page-dependent group children before fixed anchors receive fallback" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const ruler = try document_testing.native(&state, page, "rule", .text, "");
    _ = try document_testing.group(&state, page, &.{ title, ruler }, .{ .label = "head" });
    try setLayoutSpacingAfter(&state, title, "12");
    try setTextLineHeight(&state, ruler, "4");
    try state.constraints.addAnchor(state.allocator, ruler, .top, .{ .page = .top }, -200, .{ .label = "rule-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(title)).*.y_set);
    try testing.expect((try state_layout.frame(ruler)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(ruler)).*, .top) + 12, graph.anchorValue((try state_layout.frame(title)).*, .bottom));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: page-dependent vertical cycles receive fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const ruler = try document_testing.native(&state, page, "rule", .text, "");
    const first = try document_testing.native(&state, page, "first", .text, "A");
    const second = try document_testing.native(&state, page, "second", .text, "B");
    _ = try document_testing.group(&state, page, &.{ ruler, first, second }, .{ .label = "head" });
    try setTextLineHeight(&state, ruler, "4");
    try setLayoutSpacingAfter(&state, ruler, "12");
    try state.constraints.addAnchor(state.allocator, ruler, .top, .{ .page = .top }, -200, .{ .label = "rule-top" });
    try state.constraints.addAnchor(state.allocator, first, .top, .{ .node = .{ .node_id = second, .anchor = .top } }, 0, .{ .label = "first-cycle" });
    try state.constraints.addAnchor(state.allocator, second, .top, .{ .node = .{ .node_id = first, .anchor = .top } }, 0, .{ .label = "second-cycle" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(first)).*.y_set);
    try testing.expect((try state_layout.frame(second)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(ruler)).*, .bottom) - 12, graph.anchorValue((try state_layout.frame(first)).*, .top));
    try expectFloat(graph.anchorValue((try state_layout.frame(first)).*, .top), graph.anchorValue((try state_layout.frame(second)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: page-dependent horizontal cycles receive fallback placement" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const ruler = try document_testing.native(&state, page, "rule", .text, "");
    const first = try document_testing.native(&state, page, "first", .text, "A");
    const second = try document_testing.native(&state, page, "second", .text, "B");
    _ = try document_testing.group(&state, page, &.{ ruler, first, second }, .{ .label = "head" });
    try setTextLineHeight(&state, ruler, "4");
    try state.constraints.addAnchor(state.allocator, ruler, .left, .{ .page = .left }, 100, .{ .label = "rule-left" });
    try state.constraints.addAnchor(state.allocator, first, .left, .{ .node = .{ .node_id = second, .anchor = .left } }, 0, .{ .label = "first-cycle" });
    try state.constraints.addAnchor(state.allocator, second, .left, .{ .node = .{ .node_id = first, .anchor = .left } }, 0, .{ .label = "second-cycle" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(first)).*.x_set);
    try testing.expect((try state_layout.frame(second)).*.x_set);
    try expectFloat((try state_layout.frame(first)).*.x, (try state_layout.frame(second)).*.x);
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: centered page-dependent group children receive local vertical fallback" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");

    const page = try state.addPage("Page");
    const ruler = try document_testing.native(&state, page, "rule", .text, "");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const body = try document_testing.native(&state, page, "body", .text, "Body");
    _ = try document_testing.group(&state, page, &.{ ruler, title }, .{ .label = "head" });
    try setTextLineHeight(&state, ruler, "4");
    try setLayoutSpacingAfter(&state, ruler, "12");
    try setTextLineHeight(&state, body, "500");
    try state.constraints.addAnchor(state.allocator, ruler, .top, .{ .page = .top }, -200, .{ .label = "rule-top" });

    try finalizeDocumentState(&state_layout);

    try testing.expect((try state_layout.frame(ruler)).*.y_set);
    try testing.expect((try state_layout.frame(title)).*.y_set);
    try testing.expect((try state_layout.frame(body)).*.y_set);
    try expectFloat(graph.anchorValue((try state_layout.frame(ruler)).*, .bottom) - 12, graph.anchorValue((try state_layout.frame(title)).*, .top));
    try expectFloat(core.layout.Defaults.height / 2, graph.anchorValue((try state_layout.frame(body)).*, .center_y));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: horizontal alignment alone does not imply vertical row alignment" {
    var stacked = try initEmptyDocumentState();
    defer stacked.deinit();
    var stacked_layout = LayoutFixture.init(&stacked);
    defer stacked_layout.deinit();

    const stacked_page = try stacked.addPage("Page");
    const first = try document_testing.native(&stacked, stacked_page, "first", .text, "A");
    const second = try document_testing.native(&stacked, stacked_page, "second", .text, "B");
    try stacked.constraints.addAnchor(stacked.allocator, second, .left, .{ .node = .{ .node_id = first, .anchor = .left } }, 0, .{ .label = "same-left" });

    try solveDocumentState(&stacked_layout);

    const first_node = stacked.getNode(first).?;
    const first_spacing = core.layout.styleForNode(&stacked, first_node).spacing_after;
    try expectFloat((try stacked_layout.frame(first)).*.y - first_spacing, (try stacked_layout.frame(second)).*.y + (try stacked_layout.frame(second)).*.height);

    var row = try initEmptyDocumentState();
    defer row.deinit();
    var row_layout = LayoutFixture.init(&row);
    defer row_layout.deinit();

    const row_page = try row.addPage("Page");
    const left = try document_testing.native(&row, row_page, "left", .text, "A");
    const right = try document_testing.native(&row, row_page, "right", .text, "B");
    try setLayoutWrap(&row, left, "off");
    try setLayoutWrap(&row, right, "off");
    try row.constraints.addAnchor(row.allocator, right, .left, .{ .node = .{ .node_id = left, .anchor = .right } }, 30, .{ .label = "right-of-left" });
    try row.constraints.addAnchor(row.allocator, right, .center_y, .{ .node = .{ .node_id = left, .anchor = .center_y } }, 0, .{ .label = "same-center-y" });

    try solveDocumentState(&row_layout);

    try expectFloat((try row_layout.frame(left)).*.y + (try row_layout.frame(left)).*.height / 2, (try row_layout.frame(right)).*.y + (try row_layout.frame(right)).*.height / 2);
}

fn addDefaultAlignment(state: *core.DocumentState, target: model.NodeId, source: model.NodeId) !void {
    try state.constraints.addAnchor(state.allocator, target, .top, .{ .node = .{ .node_id = source, .anchor = .top } }, 0, null);
    state.constraints.active.items[state.constraints.active.items.len - 1].default_alignment = true;
}

fn addFixedSize(state: *core.DocumentState, node_id: model.NodeId, width: f32, height: f32) !void {
    try state.constraints.addAnchor(state.allocator, node_id, .right, .{ .node = .{ .node_id = node_id, .anchor = .left } }, width, null);
    try state.constraints.addAnchor(state.allocator, node_id, .top, .{ .node = .{ .node_id = node_id, .anchor = .bottom } }, height, null);
}

test "layout solver: row defaults follow effective page policy independently of declaration order" {
    const cases = [_]struct { document: []const u8, page: ?[]const u8, anchor: model.Anchor }{
        .{ .document = "top", .page = null, .anchor = .top },
        .{ .document = "center", .page = null, .anchor = .center_y },
        .{ .document = "center", .page = "top", .anchor = .top },
        .{ .document = "top", .page = "center", .anchor = .center_y },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |reverse| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            const page = try state.addPage("Row policy");
            try setVerticalFlow(&state, state.graph.document_id, case.document);
            if (case.page) |policy| try setVerticalFlow(&state, page, policy);
            const first = try document_testing.native(&state, page, "first", .text, "A");
            const second = try document_testing.native(&state, page, "second", .text, "B");
            const a = if (reverse) second else first;
            const b = if (reverse) first else second;
            try addFixedSize(&state, a, 120, 80);
            try addFixedSize(&state, b, 180, 160);
            try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
            try addDefaultAlignment(&state, b, a);

            try solveDocumentState(&state_layout);

            try testing.expect(!(state_layout.result.failureCount() != 0));
            const a_frame = (try state_layout.frame(a)).*;
            const b_frame = (try state_layout.frame(b)).*;
            try testing.expect(a_frame.y_set and b_frame.y_set);
            try expectFloat(80, a_frame.height);
            try expectFloat(160, b_frame.height);
            try expectFloat(graph.anchorValue(a_frame, case.anchor), graph.anchorValue(b_frame, case.anchor));
        }
    }
}

test "layout solver: explicit target anchors override row defaults without reverse alignment" {
    for ([_]model.Anchor{ .top, .bottom, .center_y }) |anchor| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Explicit target");
        const a = try document_testing.native(&state, page, "a", .text, "A");
        const b = try document_testing.native(&state, page, "b", .text, "B");
        try addFixedSize(&state, a, 120, 80);
        try addFixedSize(&state, b, 180, 160);
        try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
        try addDefaultAlignment(&state, b, a);
        try state.constraints.addAnchor(state.allocator, b, anchor, .{ .page = .bottom }, 300, null);

        try solveDocumentState(&state_layout);

        try testing.expect(!(state_layout.result.failureCount() != 0));
        const a_frame = (try state_layout.frame(a)).*;
        const b_frame = (try state_layout.frame(b)).*;
        try expectFloat(300, graph.anchorValue(b_frame, anchor));
        try expectFloat(flow_top, graph.anchorValue(a_frame, .top));
    }
}

test "layout solver: row defaults align nested column bounds with fixed or flowing sources" {
    for ([_][]const u8{ "top", "center" }) |policy| {
        {
            for ([_]bool{ false, true }) |anchor_source| {
                var state = try initEmptyDocumentState();
                defer state.deinit();
                var state_layout = LayoutFixture.init(&state);
                defer state_layout.deinit();
                const page = try state.addPage("Nested default alignment");
                try setVerticalFlow(&state, state.graph.document_id, policy);
                const a = try document_testing.native(&state, page, "a", .text, "A");
                const b = try document_testing.native(&state, page, "b", .text, "B");
                const c = try document_testing.native(&state, page, "c", .text, "C");
                const inner = try document_testing.group(&state, page, &.{ b, c }, null);
                _ = try document_testing.group(&state, page, &.{ a, inner }, null);
                try addFixedSize(&state, a, 120, 80);
                try addFixedSize(&state, b, 180, 60);
                try addFixedSize(&state, c, 90, 50);
                if (anchor_source) try state.constraints.addAnchor(state.allocator, a, .top, .{ .page = .top }, -80, null);
                try state.constraints.addAnchor(state.allocator, c, .left, .{ .node = .{ .node_id = b, .anchor = .left } }, 0, null);
                try state.constraints.addAnchor(state.allocator, c, .top, .{ .node = .{ .node_id = b, .anchor = .bottom } }, -32, null);
                try state.constraints.addAnchor(state.allocator, inner, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
                try addDefaultAlignment(&state, inner, a);

                try solveDocumentState(&state_layout);

                try testing.expect(!(state_layout.result.failureCount() != 0));
                const a_frame = (try state_layout.frame(a)).*;
                const b_frame = (try state_layout.frame(b)).*;
                const c_frame = (try state_layout.frame(c)).*;
                const inner_frame = (try state_layout.frame(inner)).*;
                const anchor: model.Anchor = if (std.mem.eql(u8, policy, "center")) .center_y else .top;
                try testing.expect(a_frame.y_set and b_frame.y_set and c_frame.y_set);
                try expectFloat(graph.anchorValue(a_frame, anchor), graph.anchorValue(inner_frame, anchor));
                if (!anchor_source and anchor == .center_y) try expectFloat(core.layout.Defaults.height / 2, graph.anchorValue(inner_frame, .center_y));
                try expectFloat(142, inner_frame.height);
                try expectFloat(60, b_frame.height);
                try expectFloat(50, c_frame.height);
                try expectFloat(b_frame.y - 32, graph.anchorValue(c_frame, .top));
            }
        }
    }
}

test "layout solver: row defaults do not translate explicitly positioned group descendants" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Positioned column");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const c = try document_testing.native(&state, page, "c", .text, "C");
    const column = try document_testing.group(&state, page, &.{ b, c }, null);
    try addFixedSize(&state, a, 120, 80);
    try addFixedSize(&state, b, 180, 60);
    try addFixedSize(&state, c, 90, 50);
    try state.constraints.addAnchor(state.allocator, b, .top, .{ .page = .bottom }, 300, null);
    try state.constraints.addAnchor(state.allocator, c, .top, .{ .node = .{ .node_id = b, .anchor = .bottom } }, -32, null);
    try state.constraints.addAnchor(state.allocator, column, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
    try addDefaultAlignment(&state, column, a);

    try solveDocumentState(&state_layout);

    try testing.expect(!(state_layout.result.failureCount() != 0));
    try expectFloat(300, graph.anchorValue((try state_layout.frame(b)).*, .top));
    try expectFloat(158, (try state_layout.frame(c)).*.y);
    try expectFloat(flow_top, graph.anchorValue((try state_layout.frame(a)).*, .top));
}

test "layout graph: row defaults choose the first eligible target candidate and reject dependency cycles" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Default selection");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const c = try document_testing.native(&state, page, "c", .text, "C");
    const d = try document_testing.native(&state, page, "d", .text, "D");
    try addDefaultAlignment(&state, b, a);
    try addDefaultAlignment(&state, b, c);
    try addDefaultAlignment(&state, a, b);
    try addDefaultAlignment(&state, c, c);
    try addDefaultAlignment(&state, c, a);
    try state.constraints.addAnchor(state.allocator, d, .top, .{ .node = .{ .node_id = c, .anchor = .bottom } }, -32, null);
    try addDefaultAlignment(&state, c, d);
    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();
    try testing.expectEqual(@as(usize, 1), page_graph.constraints.len);
    try testing.expectEqual(@as(usize, 6), page_graph.default_alignment_constraints.len);
    try testing.expectEqual(@as(usize, 0), page_graph.targetConstraintIndexes(b).len);
    try testing.expect(!page_graph.hasTargetConstraint(b, .vertical, &.{}));
    var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .vertical);
    defer workspace.deinit();
    var defaults = try core.layout.fallback.buildDefaultAlignmentConstraints(try state_layout.work(), &workspace);
    defer defaults.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), defaults.items.len);
    try testing.expectEqual(b, defaults.items[0].target_node);
    try testing.expectEqual(a, defaults.items[0].source.node.node_id);
    try testing.expectEqual(c, defaults.items[1].target_node);
    try testing.expectEqual(a, defaults.items[1].source.node.node_id);
}

test "layout solver: positioned nested groups preserve internal default alignment" {
    for ([_][]const u8{ "top", "center" }) |policy| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Nested positioned group");
        try setVerticalFlow(&state, page, policy);
        const a_leaf = try document_testing.native(&state, page, "a", .text, "A");
        const b_leaf = try document_testing.native(&state, page, "b", .text, "B");
        const c_leaf = try document_testing.native(&state, page, "c", .text, "C");
        try addFixedSize(&state, a_leaf, 120, 80);
        try addFixedSize(&state, b_leaf, 180, 60);
        try addFixedSize(&state, c_leaf, 90, 50);
        const a = try document_testing.group(&state, page, &.{a_leaf}, null);
        const b = try document_testing.group(&state, page, &.{b_leaf}, null);
        const c = try document_testing.group(&state, page, &.{c_leaf}, null);
        const inner = try document_testing.group(&state, page, &.{ a, b }, null);
        const outer = try document_testing.group(&state, page, &.{ inner, c }, null);
        try state.constraints.addAnchor(state.allocator, outer, .left, .{ .page = .left }, 80, null);
        try state.constraints.addAnchor(state.allocator, outer, .top, .{ .page = .top }, -80, null);
        try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
        try state.constraints.addAnchor(state.allocator, c, .left, .{ .node = .{ .node_id = inner, .anchor = .right } }, 32, null);
        try addDefaultAlignment(&state, b, a);
        try addDefaultAlignment(&state, c, inner);

        try finalizeDocumentState(&state_layout);

        const anchor: model.Anchor = if (std.mem.eql(u8, policy, "center")) .center_y else .top;
        const a_frame = (try state_layout.frame(a)).*;
        for ([_]model.NodeId{ b, c }) |id| {
            try expectFloat(graph.anchorValue(a_frame, anchor), graph.anchorValue((try state_layout.frame(id)).*, anchor));
        }
        try expectFloat(80, (try state_layout.frame(inner)).*.height);
        try expectFloat(80, (try state_layout.frame(outer)).*.height);
    }
}

test "layout solver: positioned ancestors preserve internal defaults but exclude external alignment" {
    for ([_]bool{ false, true }) |source_inside| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Positioned ancestor");
        const a = try document_testing.native(&state, page, "a", .text, "A");
        const b = try document_testing.native(&state, page, "b", .text, "B");
        const group = try document_testing.group(&state, page, if (source_inside) &.{ a, b } else &.{b}, null);
        try addFixedSize(&state, a, 120, 80);
        try addFixedSize(&state, b, 180, 160);
        try state.constraints.addAnchor(state.allocator, group, .top, .{ .page = .bottom }, 500, null);
        try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
        try addDefaultAlignment(&state, b, a);

        try solveDocumentState(&state_layout);

        try testing.expect(!(state_layout.result.failureCount() != 0));
        try expectFloat(500, graph.anchorValue((try state_layout.frame(b)).*, .top));
        if (source_inside) try expectFloat(500, graph.anchorValue((try state_layout.frame(a)).*, .top));
    }
}

test "layout graph: row defaults reject a cycle through an explicit vertical relation" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Hard dependency cycle");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .node = .{ .node_id = b, .anchor = .bottom } }, -32, null);
    try addDefaultAlignment(&state, b, a);
    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();
    var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .vertical);
    defer workspace.deinit();
    var defaults = try core.layout.fallback.buildDefaultAlignmentConstraints(try state_layout.work(), &workspace);
    defer defaults.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), defaults.items.len);

    try solveDocumentState(&state_layout);
    try testing.expect(!(state_layout.result.failureCount() != 0));
    try expectFloat((try state_layout.frame(b)).*.y - 32, graph.anchorValue((try state_layout.frame(a)).*, .top));
}

test "layout graph: row defaults reject cycles through ancestor group translation" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Group translation cycle");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const c = try document_testing.native(&state, page, "c", .text, "C");
    const group = try document_testing.group(&state, page, &.{ b, c }, null);
    try addFixedSize(&state, a, 120, 80);
    try addFixedSize(&state, b, 180, 60);
    try addFixedSize(&state, c, 90, 50);
    try state.constraints.addAnchor(state.allocator, c, .top, .{ .node = .{ .node_id = b, .anchor = .bottom } }, -32, null);
    try addDefaultAlignment(&state, group, a);
    try addDefaultAlignment(&state, a, c);
    var page_graph = try initPageGraph(&state, page);
    defer page_graph.deinit();
    var workspace = try graph.AxisWorkspace.init(testing.allocator, try state_layout.work(), &page_graph, .vertical);
    defer workspace.deinit();
    var defaults = try core.layout.fallback.buildDefaultAlignmentConstraints(try state_layout.work(), &workspace);
    defer defaults.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), defaults.items.len);
    try testing.expectEqual(group, defaults.items[0].target_node);

    try solveDocumentState(&state_layout);
    try testing.expect(!(state_layout.result.failureCount() != 0));
    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(group)).*, .top));
}

test "layout solver: horizontal fallback seeds unconstrained peer anchors" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const byline = try document_testing.native(&state, page, "byline", .text, "Byline");
    try state.constraints.addAnchor(state.allocator, title, .left, .{ .node = .{ .node_id = byline, .anchor = .left } }, 0, .{ .label = "same-left" });

    try finalizeDocumentState(&state_layout);

    try expectFloat((try state_layout.frame(title)).*.x, (try state_layout.frame(byline)).*.x);
}

test "layout solver: horizontal policy measures the complete row through display wrappers" {
    for ([_][]const u8{ "left", "center", "right" }) |policy| {
        for (0..3) |depth| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            const page = try state.addPage("Wrapped row");
            try setEnumField(&state, page, "horizontal_flow", "HorizontalFlow", policy);
            var a = try document_testing.native(&state, page, "a", .text, "A");
            var b = try document_testing.native(&state, page, "b", .text, "B");
            try addFixedSize(&state, a, 120, 80);
            try addFixedSize(&state, b, 240, 60);
            for (0..depth) |_| {
                a = try document_testing.group(&state, page, &.{a}, null);
                b = try document_testing.group(&state, page, &.{b}, null);
            }
            const row = try document_testing.group(&state, page, &.{ a, b }, null);
            try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 32, null);
            try addDefaultAlignment(&state, b, a);

            try finalizeDocumentState(&state_layout);

            const frame = (try state_layout.frame(row)).*;
            try expectFloat(392, frame.width);
            const margin = core.settings.fallback_margin;
            const expected: f32 = if (std.mem.eql(u8, policy, "center")) 640 - frame.width / 2 else if (std.mem.eql(u8, policy, "right")) core.layout.Defaults.width - margin.right - frame.width else margin.left;
            try expectFloat(expected, frame.x);
            try expectFloat(frame.x, (try state_layout.frame(a)).*.x);
            try expectFloat(frame.x + 152, (try state_layout.frame(b)).*.x);
        }
    }
}

test "layout solver: same-target peer equalities form one fallback unit" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const c = try document_testing.native(&state, page, "c", .text, "C");
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .node = .{ .node_id = b, .anchor = .top } }, 0, .{ .label = "a-is-b" });
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .node = .{ .node_id = c, .anchor = .top } }, 0, .{ .label = "a-is-c" });

    try finalizeDocumentState(&state_layout);

    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(b)).*, .top));
    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(c)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: chained peer equalities form one fallback unit" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "A");
    const b = try document_testing.native(&state, page, "b", .text, "B");
    const c = try document_testing.native(&state, page, "c", .text, "C");
    try state.constraints.addAnchor(state.allocator, a, .top, .{ .node = .{ .node_id = b, .anchor = .top } }, 0, .{ .label = "a-is-b" });
    try state.constraints.addAnchor(state.allocator, b, .top, .{ .node = .{ .node_id = c, .anchor = .top } }, 0, .{ .label = "b-is-c" });

    try finalizeDocumentState(&state_layout);

    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(b)).*, .top));
    try expectFloat(graph.anchorValue((try state_layout.frame(a)).*, .top), graph.anchorValue((try state_layout.frame(c)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: hard peer equality conflicts are independent of direction and chaining" {
    var forward = try initEmptyDocumentState();
    defer forward.deinit();
    var forward_layout = LayoutFixture.init(&forward);
    defer forward_layout.deinit();

    const forward_page = try forward.addPage("Page");
    const forward_a = try document_testing.native(&forward, forward_page, "a", .text, "A");
    const forward_b = try document_testing.native(&forward, forward_page, "b", .text, "B");
    try forward.constraints.addAnchor(forward.allocator, forward_a, .top, .{ .page = .top }, -100, .{ .label = "a-top" });
    try forward.constraints.addAnchor(forward.allocator, forward_b, .top, .{ .page = .top }, -200, .{ .label = "b-top" });
    try forward.constraints.addAnchor(forward.allocator, forward_a, .top, .{ .node = .{ .node_id = forward_b, .anchor = .top } }, 0, .{ .label = "a-is-b" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&forward_layout));

    var reverse = try initEmptyDocumentState();
    defer reverse.deinit();
    var reverse_layout = LayoutFixture.init(&reverse);
    defer reverse_layout.deinit();

    const reverse_page = try reverse.addPage("Page");
    const reverse_a = try document_testing.native(&reverse, reverse_page, "a", .text, "A");
    const reverse_b = try document_testing.native(&reverse, reverse_page, "b", .text, "B");
    try reverse.constraints.addAnchor(reverse.allocator, reverse_a, .top, .{ .page = .top }, -100, .{ .label = "a-top" });
    try reverse.constraints.addAnchor(reverse.allocator, reverse_b, .top, .{ .page = .top }, -200, .{ .label = "b-top" });
    try reverse.constraints.addAnchor(reverse.allocator, reverse_b, .top, .{ .node = .{ .node_id = reverse_a, .anchor = .top } }, 0, .{ .label = "b-is-a" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&reverse_layout));

    var chain = try initEmptyDocumentState();
    defer chain.deinit();
    var chain_layout = LayoutFixture.init(&chain);
    defer chain_layout.deinit();

    const chain_page = try chain.addPage("Page");
    const chain_a = try document_testing.native(&chain, chain_page, "a", .text, "A");
    const chain_b = try document_testing.native(&chain, chain_page, "b", .text, "B");
    const chain_c = try document_testing.native(&chain, chain_page, "c", .text, "C");
    try chain.constraints.addAnchor(chain.allocator, chain_a, .top, .{ .page = .top }, -100, .{ .label = "a-top" });
    try chain.constraints.addAnchor(chain.allocator, chain_c, .top, .{ .page = .top }, -200, .{ .label = "c-top" });
    try chain.constraints.addAnchor(chain.allocator, chain_a, .top, .{ .node = .{ .node_id = chain_b, .anchor = .top } }, 0, .{ .label = "a-is-b" });
    try chain.constraints.addAnchor(chain.allocator, chain_b, .top, .{ .node = .{ .node_id = chain_c, .anchor = .top } }, 0, .{ .label = "b-is-c" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&chain_layout));
}

test "layout solver: horizontal fallback does not seed inconsistent hard cycles" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const a = try document_testing.native(&state, page, "a", .text, "aa");
    const b = try document_testing.native(&state, page, "b", .text, "bb");
    try state.constraints.addAnchor(state.allocator, a, .left, .{ .node = .{ .node_id = b, .anchor = .left } }, 100, .{ .label = "a-left" });
    try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .left } }, 200, .{ .label = "b-left" });

    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&state_layout));
}

test "layout solver: constrained group source forms one fallback unit" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");

    const page = try state.addPage("Page");
    const left_title = try document_testing.native(&state, page, "left-title", .text, "Left");
    const left_body = try document_testing.native(&state, page, "left-body", .text, "Body");
    const right = try document_testing.native(&state, page, "right", .text, "Right");
    try setLayoutWrap(&state, left_title, "off");
    try setLayoutWrap(&state, left_body, "off");
    try setLayoutWrap(&state, right, "off");
    const left_group = try document_testing.group(&state, page, &.{ left_title, left_body }, .{ .label = "left-group" });

    try state.constraints.addAnchor(state.allocator, right, .left, .{ .node = .{ .node_id = left_group, .anchor = .right } }, 30, .{ .label = "right-of-group" });
    try state.constraints.addAnchor(state.allocator, right, .center_y, .{ .node = .{ .node_id = left_group, .anchor = .center_y } }, 0, .{ .label = "align-group-center" });

    try finalizeDocumentState(&state_layout);

    const left_title_node = state.getNode(left_title).?;
    try testing.expect((try state_layout.frame(left_group)).*.x_set);
    try testing.expect((try state_layout.frame(left_group)).*.y_set);
    try expectFloat((try state_layout.frame(left_group)).*.x + (try state_layout.frame(left_group)).*.width + 30, (try state_layout.frame(right)).*.x);
    try expectFloat((try state_layout.frame(left_group)).*.y + (try state_layout.frame(left_group)).*.height / 2, (try state_layout.frame(right)).*.y + (try state_layout.frame(right)).*.height / 2);

    const title_spacing = core.layout.styleForNode(&state, left_title_node).spacing_after;
    try expectFloat((try state_layout.frame(left_title)).*.y - title_spacing, (try state_layout.frame(left_body)).*.y + (try state_layout.frame(left_body)).*.height);
}

test "layout solver: centered vflow treats vertically aligned groups as one row" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");

    const page = try state.addPage("Page");
    const left_title = try document_testing.native(&state, page, "left-title", .text, "Left");
    const left_body = try document_testing.native(&state, page, "left-body", .text, "Body");
    const right_title = try document_testing.native(&state, page, "right-title", .text, "Right");
    const right_body = try document_testing.native(&state, page, "right-body", .text, "Body");
    try setLayoutWrap(&state, left_title, "off");
    try setLayoutWrap(&state, left_body, "off");
    try setLayoutWrap(&state, right_title, "off");
    try setLayoutWrap(&state, right_body, "off");
    const left_group = try document_testing.group(&state, page, &.{ left_title, left_body }, .{ .label = "left-group" });
    const right_group = try document_testing.group(&state, page, &.{ right_title, right_body }, .{ .label = "right-group" });

    try setTextLineHeight(&state, left_title, "40");
    try setTextLineHeight(&state, left_body, "200");
    try setTextLineHeight(&state, right_title, "40");
    try setTextLineHeight(&state, right_body, "200");
    try setLayoutSpacingAfter(&state, left_title, "20");
    try setLayoutSpacingAfter(&state, right_title, "20");
    try setLayoutSpacingAfter(&state, left_body, "0");
    try setLayoutSpacingAfter(&state, right_body, "0");

    try state.constraints.addAnchor(state.allocator, right_group, .left, .{ .node = .{ .node_id = left_group, .anchor = .right } }, 30, .{ .label = "right-of-left-group" });
    try state.constraints.addAnchor(state.allocator, right_group, .center_y, .{ .node = .{ .node_id = left_group, .anchor = .center_y } }, 0, .{ .label = "align-group-centers" });

    try finalizeDocumentState(&state_layout);

    const left_center = (try state_layout.frame(left_group)).*.y + (try state_layout.frame(left_group)).*.height / 2;
    const right_center = (try state_layout.frame(right_group)).*.y + (try state_layout.frame(right_group)).*.height / 2;
    try expectFloat(left_center, right_center);

    const row_top = @max((try state_layout.frame(left_group)).*.y + (try state_layout.frame(left_group)).*.height, (try state_layout.frame(right_group)).*.y + (try state_layout.frame(right_group)).*.height);
    const row_bottom = @min((try state_layout.frame(left_group)).*.y, (try state_layout.frame(right_group)).*.y);
    try expectFloat(core.layout.Defaults.height / 2, (row_top + row_bottom) / 2);
}

test "layout solver: centered vflow ignores the space occupied by fixed top components" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");

    const page = try state.addPage("Page");
    const header = try document_testing.native(&state, page, "title", .text, "Title");
    const body = try document_testing.native(&state, page, "body", .text, "Body");

    try setTextLineHeight(&state, header, "44");
    try setLayoutSpacingAfter(&state, header, "40");
    try setTextLineHeight(&state, body, "580");
    try state.constraints.addAnchor(state.allocator, header, .top, .{ .page = .top }, -56, .{ .label = "header-top" });

    try solveDocumentState(&state_layout);

    try expectFloat(core.layout.Defaults.height / 2, graph.anchorValue((try state_layout.frame(body)).*, .center_y));
    try expectFloat(core.layout.Defaults.height - 56, graph.anchorValue((try state_layout.frame(header)).*, .top));
    try testing.expect(!(state_layout.result.failureCount() != 0));
}

test "layout solver: document centered vflow is not shadowed by page default policy" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");
    try setLayoutCenterOffset(&state, state.graph.document_id, "40");

    const page = try state.addPage("Page");
    const pageno = try document_testing.native(&state, page, "pageno", .text, "1");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const subtitle = try document_testing.native(&state, page, "subtitle", .text, "Subtitle");

    try setTextLineHeight(&state, pageno, "16");
    try setLayoutSpacingAfter(&state, pageno, "0");
    try setTextLineHeight(&state, title, "94");
    try setLayoutSpacingAfter(&state, title, "42");
    try setTextLineHeight(&state, subtitle, "37");
    try setLayoutSpacingAfter(&state, subtitle, "0");
    try state.constraints.addAnchor(state.allocator, pageno, .bottom, .{ .page = .bottom }, 20, .{ .label = "pageno-bottom" });

    try solveDocumentState(&state_layout);

    const stack_top = graph.anchorValue((try state_layout.frame(title)).*, .top);
    const stack_bottom = graph.anchorValue((try state_layout.frame(subtitle)).*, .bottom);
    try expectFloat(core.layout.Defaults.height / 2 - 40, (stack_top + stack_bottom) / 2);
    try testing.expect(graph.anchorValue((try state_layout.frame(title)).*, .bottom) > graph.anchorValue((try state_layout.frame(pageno)).*, .top));
}

test "layout solver: centered vflow preserves page center for side-by-side rows" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try setVerticalFlow(&state, state.graph.document_id, "center");

    const page = try state.addPage("Page");
    const title = try document_testing.native(&state, page, "title", .text, "Title");
    const rule = try document_testing.native(&state, page, "rule", .text, "");
    const body = try document_testing.native(&state, page, "body", .text, "Body");
    const pipe_child = try document_testing.native(&state, page, "pipe", .text, "Pipe");
    const pipe = try document_testing.group(&state, page, &.{pipe_child}, .{ .label = "pipe-group" });

    try setTextLineHeight(&state, title, "44");
    try setTextLineHeight(&state, rule, "4");
    try setLayoutSpacingAfter(&state, rule, "48");
    try setTextLineHeight(&state, body, "360");
    try setTextLineHeight(&state, pipe_child, "360");
    try state.constraints.addAnchor(state.allocator, title, .top, .{ .page = .top }, -56, .{ .label = "title-top" });
    try state.constraints.addAnchor(state.allocator, rule, .top, .{ .node = .{ .node_id = title, .anchor = .bottom } }, -14, .{ .label = "rule-below-title" });
    try state.constraints.addAnchor(state.allocator, pipe, .right, .{ .page = .right }, -100, .{ .label = "pipe-right" });
    try state.constraints.addAnchor(state.allocator, pipe, .top, .{ .node = .{ .node_id = body, .anchor = .top } }, 0, .{ .label = "align-row-top" });

    try solveDocumentState(&state_layout);

    const body_center = (try state_layout.frame(body)).*.y + (try state_layout.frame(body)).*.height / 2;
    const pipe_center = (try state_layout.frame(pipe)).*.y + (try state_layout.frame(pipe)).*.height / 2;
    try expectFloat(body_center, pipe_center);
    try expectFloat(core.layout.Defaults.height / 2, body_center);
}

test "layout solver: explicit anchor conflicts and negative frame sizes are rejected" {
    var conflict = try initEmptyDocumentState();
    defer conflict.deinit();
    var conflict_layout = LayoutFixture.init(&conflict);
    defer conflict_layout.deinit();

    const conflict_page = try conflict.addPage("Page");
    const conflict_object = try document_testing.native(&conflict, conflict_page, "body", .text, "A");
    try conflict.constraints.addAnchor(conflict.allocator, conflict_object, .left, .{ .page = .left }, 100, .{ .label = "left-a" });
    try conflict.constraints.addAnchor(conflict.allocator, conflict_object, .left, .{ .page = .left }, 120, .{ .label = "left-b" });
    try testing.expectError(error.ConstraintConflict, finalizeDocumentState(&conflict_layout));

    var negative = try initEmptyDocumentState();
    defer negative.deinit();
    var negative_layout = LayoutFixture.init(&negative);
    defer negative_layout.deinit();

    const negative_page = try negative.addPage("Page");
    const negative_object = try document_testing.native(&negative, negative_page, "body", .text, "A");
    try negative.constraints.addAnchor(negative.allocator, negative_object, .left, .{ .node = .{ .node_id = negative_object, .anchor = .right } }, 10, .{ .label = "negative-width" });
    try testing.expectError(error.NegativeFrameSize, finalizeDocumentState(&negative_layout));
}

test "layout solver: group width propagation must preserve child hard widths" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const child = try document_testing.native(&state, page, "body", .text, "this text can be wrapped");
    try setLayoutWrap(&state, child, "on");
    const group = try document_testing.group(&state, page, &.{child}, .{ .label = "group" });

    try state.constraints.addAnchor(state.allocator, child, .left, .{ .page = .left }, 100, .{ .label = "child-left" });
    try state.constraints.addAnchor(state.allocator, child, .right, .{ .node = .{ .node_id = child, .anchor = .left } }, 700, .{ .label = "child-width" });
    try state.constraints.addAnchor(state.allocator, group, .right, .{ .node = .{ .node_id = group, .anchor = .left } }, 600, .{ .label = "group-width" });

    try finalizeDocumentState(&state_layout);
    try expectFloat(700, (try state_layout.frame(child)).*.width);
    try expectFloat(600, (try state_layout.frame(group)).*.width);
}

test "layout solver: allocated wrapped width propagates through dependent anchors" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const wrapped = try document_testing.native(&state, page, "wrapped", .text, "this is intentionally long enough to produce a wide intrinsic text box");
    const follower = try document_testing.native(&state, page, "follower", .text, "B");
    try setLayoutWrap(&state, wrapped, "on");
    try setLayoutWrap(&state, follower, "off");

    try state.constraints.addAnchor(state.allocator, wrapped, .left, .{ .page = .left }, 1100, .{ .label = "wrapped-left" });
    try state.constraints.addAnchor(state.allocator, follower, .left, .{ .node = .{ .node_id = wrapped, .anchor = .right } }, 20, .{ .label = "follower-left" });

    try solveDocumentState(&state_layout);

    // A wrapped text grows up to the right margin.
    const expected_width = core.layout.Defaults.width - core.settings.fallback_margin.right - 1100;
    try expectFloat(expected_width, (try state_layout.frame(wrapped)).*.width);
    try expectFloat((try state_layout.frame(wrapped)).*.x + (try state_layout.frame(wrapped)).*.width + 20, (try state_layout.frame(follower)).*.x);
}

test "layout solver: vertical axis observes width-dependent wrapped height" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const wrapped = try document_testing.native(&state, page, "wrapped", .text, "this sentence should wrap into multiple lines once the horizontal solver caps its width");
    try setLayoutWrap(&state, wrapped, "on");
    try state.constraints.addAnchor(state.allocator, wrapped, .left, .{ .page = .left }, 1100, .{ .label = "wrapped-left" });
    try state.constraints.addAnchor(state.allocator, wrapped, .bottom, .{ .page = .bottom }, 40, .{ .label = "wrapped-bottom" });

    try solveDocumentState(&state_layout);

    const wrapped_node = state.getNode(wrapped).?;
    const expected_height = try estimatedHeight(try state_layout.work(), wrapped_node, (try state_layout.frame(wrapped_node.id)).*);
    try testing.expect(expected_height > 28);
    try expectFloat(expected_height, (try state_layout.frame(wrapped)).*.height);
}

const FakeMeasurementContext = struct {
    target: model.NodeId,
    natural_calls: usize = 0,
    constrained_calls: usize = 0,
    last_constrained_width: f32 = 0,
};

const InkMeasurement = struct {
    ink: model.LayoutBounds,

    fn measure(context: *anyopaque, _: *core.layout.Workspace, _: *const model.Node, width: f32, _: model.LayoutMeasurementMode) !?model.LayoutMeasurement {
        const self: *InkMeasurement = @ptrCast(@alignCast(context));
        return .{ .width = 10, .height = 36, .ink_bounds = self.ink, .first_baseline = 26, .measured_width = width };
    }
};

test "layout diagnostics preserve the direction of ink outside the page" {
    const cases = [_]struct { left: f32, ink: model.LayoutBounds, overflow_left: f32 = 0, overflow_right: f32 = 0, overflow_top: f32 = 0 }{
        .{ .left = 0, .ink = .{ .x = -5, .y = 5, .width = 13, .height = 24 }, .overflow_left = 5 },
        .{ .left = 1270, .ink = .{ .x = -2, .y = 5, .width = 15, .height = 24 }, .overflow_right = 3 },
        .{ .left = 60, .ink = .{ .x = 0, .y = -0.5, .width = 10, .height = 24 }, .overflow_top = 0.5 },
    };
    for (cases) |case| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var state_layout = LayoutFixture.init(&state);
        defer state_layout.deinit();
        const page = try state.addPage("Ink overflow");
        const object = try document_testing.native(&state, page, "text", .text, "j");
        try setLayoutWrap(&state, object, "off");
        try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, case.left, .{ .label = "left" });
        try state.constraints.addAnchor(state.allocator, object, .top, .{ .page = .top }, 0, .{ .label = "top" });
        var measurement = InkMeasurement{ .ink = case.ink };
        try solveDocumentStateWithOptions(&state_layout, null, .{ .measurement_provider = .{ .context = &measurement, .measure = InkMeasurement.measure } });
        const retained = for (state_layout.result.pages[0].object_frames) |entry| {
            if (entry.node_id == object) break entry.measurement.?;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualDeep(case.ink, retained.ink_bounds.?);
        try testing.expectEqual(@as(f32, 26), retained.first_baseline.?);
        var found = false;
        for (state_layout.result.pages[0].diagnostics) |diagnostic| {
            if (diagnostic.node_id != object or diagnostic.data != .page_overflow) continue;
            const data = diagnostic.data.page_overflow;
            try expectFloat(case.overflow_left, data.overflow_left);
            try expectFloat(case.overflow_right, data.overflow_right);
            try expectFloat(case.overflow_top, data.overflow_top);
            try expectFloat(0, data.overflow_bottom);
            found = true;
        }
        try testing.expect(found);
    }
}

fn fakeLayoutMeasurement(
    context: *anyopaque,
    state_ptr: *core.layout.Workspace,
    node: *const model.Node,
    width: f32,
    mode: model.LayoutMeasurementMode,
) anyerror!?model.LayoutMeasurement {
    _ = state_ptr;
    const ctx: *FakeMeasurementContext = @ptrCast(@alignCast(context));
    if (node.id != ctx.target) return null;
    return switch (mode) {
        .natural => blk: {
            ctx.natural_calls += 1;
            break :blk .{ .width = 321, .height = 1 };
        },
        .width_constrained => blk: {
            ctx.constrained_calls += 1;
            ctx.last_constrained_width = width;
            break :blk .{ .width = width, .height = 87 };
        },
    };
}

test "Markdown block metrics require renderer measurements" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "table", .text, "| Name | Value |\n| --- | --- |\n| Alpha | Beta |");
    try setTextParse(&state, object, "block");
    const node = state.getNode(object).?;
    (try fixture.frame(object)).width = 140;
    const workspace = try fixture.work();
    var absent = metrics.MeasurementCache.init(testing.allocator, null);
    defer absent.deinit();
    var context = FakeMeasurementContext{ .target = object + 1 };
    var supplied = metrics.MeasurementCache.init(testing.allocator, .{ .context = &context, .measure = fakeLayoutMeasurement });
    defer supplied.deinit();

    for ([_][]const u8{ "off", "on" }) |wrap| {
        try setLayoutWrap(&state, object, wrap);
        const frame = workspace.frame(object).*;
        try testing.expectError(error.LayoutMeasurementUnavailable, metrics.intrinsicHeight(workspace, node, frame, &absent));
        try testing.expectError(error.LayoutMeasurementUnavailable, metrics.intrinsicHeight(workspace, node, frame, &supplied));
        if (std.mem.eql(u8, wrap, "off")) {
            try testing.expectError(error.LayoutMeasurementUnavailable, metrics.intrinsicWidth(workspace, node, &absent));
            try testing.expectError(error.LayoutMeasurementUnavailable, metrics.intrinsicWidth(workspace, node, &supplied));
        }
    }

    context.target = object;
    for ([_][]const u8{ "off", "on" }) |wrap| {
        try setLayoutWrap(&state, object, wrap);
        try expectFloat(87, try metrics.intrinsicHeight(workspace, node, workspace.frame(object).*, &supplied));
        try expectFloat(140, context.last_constrained_width);
        if (std.mem.eql(u8, wrap, "off")) try expectFloat(321, try metrics.intrinsicWidth(workspace, node, &supplied));
    }
}

const FailingMeasurementContext = struct {
    target: model.NodeId,
    constrained_calls: usize = 0,
};

fn failRepeatedConstrainedMeasurement(
    context: *anyopaque,
    state_ptr: *core.layout.Workspace,
    node: *const model.Node,
    width: f32,
    mode: model.LayoutMeasurementMode,
) anyerror!?model.LayoutMeasurement {
    _ = state_ptr;
    const ctx: *FailingMeasurementContext = @ptrCast(@alignCast(context));
    if (node.id != ctx.target) return null;
    return switch (mode) {
        .natural => .{ .width = 321, .height = 1 },
        .width_constrained => blk: {
            ctx.constrained_calls += 1;
            if (ctx.constrained_calls > 1) return error.TestMeasurementFailed;
            break :blk .{ .width = width, .height = 87 };
        },
    };
}

const FakeAllMeasurementContext = struct {
    calls: usize = 0,
};

fn fakeAllLayoutMeasurement(
    context: *anyopaque,
    state_ptr: *core.layout.Workspace,
    node: *const model.Node,
    width: f32,
    mode: model.LayoutMeasurementMode,
) anyerror!?model.LayoutMeasurement {
    _ = state_ptr;
    _ = node;
    _ = width;
    _ = mode;
    const ctx: *FakeAllMeasurementContext = @ptrCast(@alignCast(context));
    ctx.calls += 1;
    return .{ .width = 1000, .height = 700 };
}

const NestedTraceMeasurementContext = struct {
    inner_state: *core.DocumentState,
    inner_trace_path: []const u8,
    solved: bool = false,
};

fn solveNestedTraceDuringMeasurement(
    context: *anyopaque,
    state_ptr: *core.layout.Workspace,
    node: *const model.Node,
    width: f32,
    mode: model.LayoutMeasurementMode,
) anyerror!?model.LayoutMeasurement {
    _ = state_ptr;
    _ = node;
    _ = width;
    _ = mode;
    const ctx: *NestedTraceMeasurementContext = @ptrCast(@alignCast(context));
    if (!ctx.solved) {
        ctx.solved = true;
        var inner_document = try solver.solveDocument(ctx.inner_state, .{ .path = ctx.inner_trace_path }, .{});
        defer inner_document.deinit(ctx.inner_state.allocator);
    }
    return .{ .width = 240, .height = 80 };
}

fn expectTraceContainsOnly(path: []const u8, expected_name: []const u8, unexpected_name: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.ExpectedTraceObject,
    };
    const events = root.get("events") orelse return error.ExpectedTraceEvents;
    try testing.expect(events.array.items.len > 0);
    try testing.expect(std.mem.indexOf(u8, bytes, expected_name) != null);
    try testing.expect(std.mem.indexOf(u8, bytes, unexpected_name) == null);
}

test "nested layout traces keep independent sessions" {
    var outer_state = try initEmptyDocumentState();
    defer outer_state.deinit();
    var outer_state_layout = LayoutFixture.init(&outer_state);
    defer outer_state_layout.deinit();
    const outer_page = try outer_state.addPage("Outer");
    _ = try document_testing.native(&outer_state, outer_page, "outer-only", .text, "outer");

    var inner_state = try initEmptyDocumentState();
    defer inner_state.deinit();
    var inner_state_layout = LayoutFixture.init(&inner_state);
    defer inner_state_layout.deinit();
    const inner_page = try inner_state.addPage("Inner");
    _ = try document_testing.native(&inner_state, inner_page, "inner-only", .text, "inner");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(root);
    const outer_trace_path = try std.fs.path.join(testing.allocator, &.{ root, "outer.json" });
    defer testing.allocator.free(outer_trace_path);
    const inner_trace_path = try std.fs.path.join(testing.allocator, &.{ root, "inner.json" });
    defer testing.allocator.free(inner_trace_path);

    var measurement = NestedTraceMeasurementContext{
        .inner_state = &inner_state,
        .inner_trace_path = inner_trace_path,
    };
    var outer_document = try solver.solveDocument(&outer_state, .{ .path = outer_trace_path }, .{
        .measurement_provider = .{
            .context = &measurement,
            .measure = solveNestedTraceDuringMeasurement,
        },
    });
    defer outer_document.deinit(outer_state.allocator);

    try testing.expect(measurement.solved);
    try expectTraceContainsOnly(outer_trace_path, "outer-only", "inner-only");
    try expectTraceContainsOnly(inner_trace_path, "inner-only", "outer-only");
}

test "a failed layout solved again for its explanation leaves one trace document" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "A");
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 10, .{ .label = "left-a" });
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 20, .{ .label = "left-b" });

    var trace = std.ArrayList(u8).empty;
    defer trace.deinit(state.allocator);
    // Stale bytes stand for an earlier session: a session replaces them.
    try trace.appendSlice(state.allocator, "stale");
    var document = try solver.finalizeDocument(&state, .{ .buffer = &trace }, .{});
    defer document.deinit(state.allocator);
    try testing.expect(document.failureCount() == 1);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, trace.items, .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("events") orelse return error.ExpectedTraceEvents;
    try testing.expect(events.array.items.len > 0);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace.items, "ss-layout-trace"));
}

test "layout solver uses render measurement provider for intrinsic object size" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "provider measured text");
    try setLayoutWrap(&state, object, "off");
    var measurement = FakeMeasurementContext{ .target = object };

    try solveDocumentStateWithOptions(&state_layout, null, .{
        .measurement_provider = .{
            .context = &measurement,
            .measure = fakeLayoutMeasurement,
        },
    });

    try expectFloat(321, (try state_layout.frame(object)).*.width);
    try expectFloat(87, (try state_layout.frame(object)).*.height);
    try expectFloat(321, measurement.last_constrained_width);
    try testing.expect(measurement.natural_calls > 0);
    try testing.expect(measurement.constrained_calls > 0);
}

test "layout solver preserves render measurement errors after horizontal solving" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "provider measured text");
    try setLayoutWrap(&state, object, "on");
    var measurement = FailingMeasurementContext{ .target = object };

    try testing.expectError(error.TestMeasurementFailed, solver.solveDocument(&state, null, .{
        .measurement_provider = .{
            .context = &measurement,
            .measure = failRepeatedConstrainedMeasurement,
        },
    }));
    try testing.expectEqual(@as(usize, 2), measurement.constrained_calls);
}

const LayoutProgressCounter = struct {
    started_total: usize = 0,
    completed: usize = 0,
    completed_total: usize = 0,
};

fn recordLayoutPageStarted(context: *anyopaque, completed: usize, total: usize) void {
    const counter: *LayoutProgressCounter = @ptrCast(@alignCast(context));
    counter.completed = completed;
    counter.started_total = total;
}

fn recordLayoutPageCompleted(context: *anyopaque, completed: usize, total: usize) void {
    const counter: *LayoutProgressCounter = @ptrCast(@alignCast(context));
    counter.completed = completed;
    counter.completed_total = total;
}

test "layout solver runs page jobs with configured job count" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const first_page = try state.addPage("First");
    const first = try document_testing.native(&state, first_page, "first", .text, "First");
    try state.constraints.addAnchor(state.allocator, first, .left, .{ .page = .left }, 40, .{ .label = "first-left" });
    try state.constraints.addAnchor(state.allocator, first, .top, .{ .page = .top }, -80, .{ .label = "first-top" });

    const second_page = try state.addPage("Second");
    const second = try document_testing.native(&state, second_page, "second", .text, "Second");
    try state.constraints.addAnchor(state.allocator, second, .left, .{ .page = .left }, 80, .{ .label = "second-left" });
    try state.constraints.addAnchor(state.allocator, second, .top, .{ .page = .top }, -120, .{ .label = "second-top" });

    var counter = LayoutProgressCounter{};
    var results = try solver.solveDocument(&state, null, .{
        .jobs = 2,
        .io = testing.io,
        .progress = .{
            .context = &counter,
            .pageStarted = recordLayoutPageStarted,
            .pageCompleted = recordLayoutPageCompleted,
        },
    });
    defer results.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), results.pages.len);
    try testing.expectEqual(@as(usize, 2), counter.started_total);
    try testing.expectEqual(@as(usize, 2), counter.completed);
    try testing.expectEqual(@as(usize, 2), counter.completed_total);
    try testing.expect(results.frameOf(first_page, first) != null);
    try testing.expect(results.frameOf(second_page, second) != null);
}

const LayoutCancellationCounter = struct {
    checks: std.atomic.Value(usize) = .init(0),
    cancel_after: usize,
};

fn cancelLayoutAfterCheck(context: *const anyopaque) bool {
    const counter: *LayoutCancellationCounter = @ptrCast(@alignCast(@constCast(context)));
    return counter.checks.fetchAdd(1, .seq_cst) + 1 >= counter.cancel_after;
}

test "layout solver cooperatively cancels parallel page jobs" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const first_page = try state.addPage("First");
    const first = try document_testing.native(&state, first_page, "first", .text, "First");
    try state.constraints.addAnchor(state.allocator, first, .left, .{ .page = .left }, 40, .{ .label = "first-left" });
    try state.constraints.addAnchor(state.allocator, first, .top, .{ .page = .top }, -80, .{ .label = "first-top" });

    const second_page = try state.addPage("Second");
    const second = try document_testing.native(&state, second_page, "second", .text, "Second");
    try state.constraints.addAnchor(state.allocator, second, .left, .{ .page = .left }, 80, .{ .label = "second-left" });
    try state.constraints.addAnchor(state.allocator, second, .top, .{ .page = .top }, -120, .{ .label = "second-top" });

    var counter = LayoutCancellationCounter{ .cancel_after = 30 };
    try testing.expectError(error.Canceled, solver.solveDocument(&state, null, .{
        .jobs = 2,
        .io = testing.io,
        .cancellation = .{
            .context = &counter,
            .is_canceled = cancelLayoutAfterCheck,
        },
    }));
    try testing.expect(counter.checks.load(.seq_cst) >= counter.cancel_after);
}

test "layout metrics prefer render measurement provider for asset size" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const pdf = try document_testing.native(&state, page, "pdf", .pdf, "chart.pdf");
    try setNumberField(&state, pdf, "asset_width", 220);
    try setNumberField(&state, pdf, "asset_height", 70);
    const image = try document_testing.native(&state, page, "image", .image, "chart.png");

    var measurement = FakeAllMeasurementContext{};
    try solveDocumentStateWithOptions(&state_layout, null, .{
        .measurement_provider = .{
            .context = &measurement,
            .measure = fakeAllLayoutMeasurement,
        },
    });

    try expectFloat(1000, (try state_layout.frame(pdf)).*.width);
    try expectFloat(700, (try state_layout.frame(pdf)).*.height);
    try expectFloat(1000, (try state_layout.frame(image)).*.width);
    try expectFloat(700, (try state_layout.frame(image)).*.height);
    try testing.expect(measurement.calls > 0);
}

test "asset payloads ignore text wrap requests" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const image = try document_testing.native(&state, page, "image", .image, "chart.png");
    try setLayoutWrap(&state, image, "on");

    try testing.expect(!metrics.shouldWrapNode(try state_layout.work(), state.getNode(image).?));
}

test "layout metrics use measured font width for wrapped text height" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "0123456789012345678901234567");
    try setLayoutWrap(&state, object, "on");
    try setTextFontFamily(&state, object, "Helvetica");
    try setTextSize(&state, object, "30");

    const node = state.getNode(object).?;
    (try state_layout.frame(object)).*.width = 480;

    try expectFloat(39, (try estimatedHeight(try state_layout.work(), node, (try state_layout.frame(node.id)).*)));
}

test "layout metrics: chrome padding is part of visual bounds and yields a content frame" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const plain = try document_testing.native(&state, page, "plain", .code, "Hello");
    const padded = try document_testing.native(&state, page, "padded", .code, "Hello");
    try setRecordNumberField(&state, padded, "code", "box.padding_x", 12);
    try setRecordNumberField(&state, padded, "code", "box.padding_y", 8);

    const plain_node = state.getNode(plain).?;
    const padded_node = state.getNode(padded).?;
    try expectFloat((try estimatedWidth(try state_layout.work(), plain_node)) + 24, (try estimatedWidth(try state_layout.work(), padded_node)));
    try expectFloat((try estimatedHeight(try state_layout.work(), plain_node, (try state_layout.frame(plain_node.id)).*)) + 16, (try estimatedHeight(try state_layout.work(), padded_node, (try state_layout.frame(padded_node.id)).*)));

    (try state_layout.frame(padded)).* = .{ .x = 10, .y = 20, .width = 100, .height = 50, .x_set = true, .y_set = true };
    const content = core.layout.contentFrame(try state_layout.work(), state.getNode(padded).?, (try state_layout.frame(padded)).*);
    try expectFloat(22, content.x);
    try expectFloat(28, content.y);
    try expectFloat(76, content.width);
    try expectFloat(34, content.height);
}

test "layout metrics: unwrapped text width includes visual glyph bounds" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "コンポーネントの集合と絶対位置");
    try setLayoutWrap(&state, object, "off");
    try setTextSize(&state, object, "24");
    try setChromePadX(&state, object, "20");

    const node = state.getNode(object).?;
    const style = core.layout.style.textMetricsForNode(&state, node);
    const font = core.font.bodyFont(node);
    var atom_width: f32 = 0;
    var utf8 = try std.unicode.Utf8View.init(core.nodeContent(node).?);
    var iterator = utf8.iterator();
    while (iterator.nextCodepointSlice()) |slice| {
        atom_width += try core.render_text_measure.advanceWidth(testing.allocator, slice, font, style.font_size);
    }

    try testing.expect((try estimatedWidth(try state_layout.work(), node)) >= atom_width + 40);
}

test "layout solver: group chrome padding expands tight group bounds" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const child = try document_testing.native(&state, page, "child", .text, "Hello");
    const group = try document_testing.group(&state, page, &.{child}, .{ .label = "group" });
    try setChromePadX(&state, group, "12");
    try setChromePadY(&state, group, "8");

    try state.constraints.addAnchor(state.allocator, child, .left, .{ .page = .left }, 100, .{ .label = "child-left" });
    try state.constraints.addAnchor(state.allocator, child, .right, .{ .node = .{ .node_id = child, .anchor = .left } }, 200, .{ .label = "child-width" });
    try state.constraints.addAnchor(state.allocator, child, .bottom, .{ .page = .bottom }, 100, .{ .label = "child-bottom" });
    try state.constraints.addAnchor(state.allocator, child, .top, .{ .node = .{ .node_id = child, .anchor = .bottom } }, 40, .{ .label = "child-height" });

    try solveDocumentState(&state_layout);

    try expectFloat(88, (try state_layout.frame(group)).*.x);
    try expectFloat(92, (try state_layout.frame(group)).*.y);
    try expectFloat(224, (try state_layout.frame(group)).*.width);
    try expectFloat(56, (try state_layout.frame(group)).*.height);
}

test "layout solver: target group width leaves room for chrome padding" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const child = try document_testing.native(&state, page, "child", .text, "this sentence is intentionally long enough to wrap when the group width is constrained");
    try setLayoutWrap(&state, child, "on");
    const group = try document_testing.group(&state, page, &.{child}, .{ .label = "group" });
    try setChromePadX(&state, group, "10");

    try state.constraints.addAnchor(state.allocator, group, .left, .{ .page = .left }, 100, .{ .label = "group-left" });
    try state.constraints.addAnchor(state.allocator, group, .right, .{ .node = .{ .node_id = group, .anchor = .left } }, 220, .{ .label = "group-width" });

    try solveDocumentState(&state_layout);

    try expectFloat(100, (try state_layout.frame(group)).*.x);
    try expectFloat(220, (try state_layout.frame(group)).*.width);
    try expectFloat(110, (try state_layout.frame(child)).*.x);
    try expectFloat(200, (try state_layout.frame(child)).*.width);
}

test "layout diagnostics: fixed-height object reports frame too small" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "short-box", .text, "line one\nline two");
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 20, .{ .label = "left" });
    try state.constraints.addAnchor(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, 200, .{ .label = "width" });
    try state.constraints.addAnchor(state.allocator, object, .bottom, .{ .page = .bottom }, 20, .{ .label = "bottom" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .node = .{ .node_id = object, .anchor = .bottom } }, 20, .{ .label = "height" });

    try solveDocumentState(&state_layout);

    const node = state.getNode(object).?;
    try expectFloat(20, (try state_layout.frame(object)).*.height);
    const required_height = try estimatedHeight(try state_layout.work(), node, (try state_layout.frame(node.id)).*);
    try testing.expect(required_height > (try state_layout.frame(object)).*.height);

    var found = false;
    for (state_layout.result.pages[0].diagnostics) |diagnostic| {
        if (diagnostic.node_id != object) continue;
        switch (diagnostic.data) {
            .content_overflow => |data| {
                found = true;
                try testing.expectEqual(core.DiagnosticSeverity.warning, diagnostic.severity);
                try expectFloat((try state_layout.frame(object)).*.width, data.required_width);
                try expectFloat((try state_layout.frame(object)).*.width, data.frame_width);
                try expectFloat(0, data.overflow_width);
                try expectFloat(required_height, data.required_height);
                try expectFloat((try state_layout.frame(object)).*.height, data.frame_height);
                try expectFloat(required_height - (try state_layout.frame(object)).*.height, data.overflow_height);
            },
            else => {},
        }
    }
    try testing.expect(found);
}

test "layout diagnostics: one-pixel text reports frame too small" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "toc-marker", .text, "hidden section title");
    try setTextSize(&state, object, "1");
    try setTextLineHeight(&state, object, "1");
    try setTextSize(&state, object, "1");
    try setTextLineHeight(&state, object, "1");
    try setLayoutWrap(&state, object, "on");
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 20, .{ .label = "left" });
    try state.constraints.addAnchor(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, 1, .{ .label = "width" });
    try state.constraints.addAnchor(state.allocator, object, .bottom, .{ .page = .bottom }, 20, .{ .label = "bottom" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .node = .{ .node_id = object, .anchor = .bottom } }, 1, .{ .label = "height" });

    try solveDocumentState(&state_layout);

    var found = false;
    for (state_layout.result.pages[0].diagnostics) |diagnostic| {
        if (diagnostic.node_id == object and diagnostic.data == .content_overflow) found = true;
    }
    try testing.expect(found);
}

test "layout font size resolves consistently for measurement and rendering" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "one\ntwo");
    try setTextSize(&state, object, "30");
    try setTextLineHeight(&state, object, "45");

    const node = state.getNode(object).?;
    try expectFloat(90, (try estimatedHeight(try state_layout.work(), node, (try state_layout.frame(node.id)).*)));
    const resolved = core.render_policy.resolve(&state, node);
    try expectFloat(30, resolved.content.text.typography.font_size);
    try expectFloat(45, resolved.content.text.typography.line_height);
}

test "layout metrics derive line height from explicit text size" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "one\ntwo");
    try setTextSize(&state, object, "30");

    const node = state.getNode(object).?;
    try expectFloat(78, (try estimatedHeight(try state_layout.work(), node, (try state_layout.frame(node.id)).*)));

    const resolved = core.render_policy.resolve(&state, node);
    try expectFloat(30, resolved.content.text.typography.font_size);
    try expectFloat(39, resolved.content.text.typography.line_height);
}

test "layout metrics honor explicit text and layout line heights" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const text_only = try document_testing.native(&state, page, "text-only", .text, "one\ntwo");
    try setTextSize(&state, text_only, "30");
    try setTextLineHeight(&state, text_only, "45");
    try expectFloat(90, (try estimatedHeight(try state_layout.work(), state.getNode(text_only).?, (try state_layout.frame(text_only)).*)));

    const layout_override = try document_testing.native(&state, page, "layout-override", .text, "one\ntwo");
    try setTextSize(&state, layout_override, "30");
    try setTextLineHeight(&state, layout_override, "45");
    try setTextLineHeight(&state, layout_override, "50");
    try expectFloat(100, (try estimatedHeight(try state_layout.work(), state.getNode(layout_override).?, (try state_layout.frame(layout_override)).*)));

    const resolved = core.render_policy.resolve(&state, state.getNode(layout_override).?);
    try expectFloat(50, resolved.content.text.typography.line_height);
}

test "layout metrics treat zero line heights as automatic" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "one\ntwo");
    try setTextSize(&state, object, "30");
    try setTextLineHeight(&state, object, "0");
    try setTextLineHeight(&state, object, "0");

    const node = state.getNode(object).?;
    try expectFloat(78, (try estimatedHeight(try state_layout.work(), node, (try state_layout.frame(node.id)).*)));

    const resolved = core.render_policy.resolve(&state, node);
    try expectFloat(39, resolved.content.text.typography.line_height);
}

test "render policy: invalid numeric properties fall back before rendering" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "bad-numbers", .text, "Hello");
    try setTextSize(&state, object, "-1");
    try setTextLineHeight(&state, object, "nan");
    try setTextMathScale(&state, object, "0");
    try setChromePadX(&state, object, "-10");
    try setChromePadY(&state, object, "inf");
    try setChromeStrokeWidth(&state, object, "-2");
    try setBottomRuleWidth(&state, object, "-1");

    const resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    const text = resolved.content.text;
    try expectFloat(24, text.typography.font_size);
    try expectFloat(31.2, text.typography.line_height);
    try expectFloat(1, text.math.scale);
    try expectFloat(0, resolved.chrome.pad_x);
    try expectFloat(0, resolved.chrome.pad_y);
    try testing.expect(resolved.chrome.stroke == null);
    try testing.expect(resolved.chrome.bottom_rule.stroke == null);
    try testing.expect(!resolved.chrome.hasInk());
}

test "render policy: font face properties resolve structurally" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "font", .text, "Hello");
    try setTextFontFamily(&state, object, "Avenir Next");
    try setTextFontWeight(&state, object, "650");
    try setTextFontStyle(&state, object, "oblique");
    try setTextFontStretch(&state, object, "condensed");
    try setTextMarkdownBoldWeight(&state, object, "720");
    try setTextMarkdownItalicStyle(&state, object, "italic");
    try setTextCodeFontFamily(&state, object, "Menlo");
    try setTextCodeFontWeight(&state, object, "500");

    const resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    const text = resolved.content.text;
    try testing.expectEqualStrings("Avenir Next", text.typography.font.family);
    try testing.expectEqual(@as(u16, 650), text.typography.font.weight);
    try testing.expectEqual(core.font.Style.oblique, text.typography.font.style);
    try testing.expectEqual(core.font.Stretch.condensed, text.typography.font.stretch);
    try testing.expectEqual(@as(u16, 720), text.boldFont().weight);
    try testing.expectEqual(core.font.Style.italic, text.italicFont().style);
    try testing.expectEqualStrings("Menlo", text.code.style.font.family);
    try testing.expectEqual(@as(u16, 500), text.code.style.font.weight);
}

test "render policy: markdown bold color is optional and resolves as text paint" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "**Hello**");

    var resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    try testing.expect(resolved.content.text.markdown.emphasis.bold_color == null);

    try setTextMarkdownBoldColor(&state, object, "0.2,0.4,0.6");
    resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    try expectColor(0.2, 0.4, 0.6, resolved.content.text.markdown.emphasis.bold_color.?);
}

test "render policy: markdown underline style resolves as text paint" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "_Hello_");
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "stroke", "color" }, .{ .string = "0.2,0.4,0.6" });
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "stroke", "opacity" }, .{ .number = 0.35 });
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "stroke", "width" }, .{ .number = 5 });
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "offset" }, .{ .number = 3 });
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "stroke", "dash" }, .{ .string = "8,4,2,4" });
    try setRecordPathValue(&state, object, "markdown", &.{ "underline", "stroke", "dash_offset" }, .{ .number = 1 });

    const resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    const underline = resolved.content.text.markdown.emphasis.underline;
    try expectColor(0.2, 0.4, 0.6, underline.color.?);
    try expectFloat(0.35, underline.opacity);
    try expectFloat(5, underline.width.?);
    try expectFloat(3, underline.offset);
    // The underline keeps its stroke's whole dash pattern, as other strokes do.
    try testing.expectEqualSlices(f32, &.{ 8, 4, 2, 4 }, underline.dash.slice());
    try expectFloat(1, underline.dash.offset);
}

test "render policy: markdown quote style resolves as text paint" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "> Hello");
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "color" }, .{ .string = "0.2,0.3,0.4" });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "indent" }, .{ .number = 12 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "padding_x" }, .{ .number = 18 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "padding_y" }, .{ .number = 9 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "fill", "kind" }, .{ .string = "solid" });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "fill", "color" }, .{ .string = "0.9,0.8,0.7" });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "stroke", "color" }, .{ .string = "0.1,0.5,0.3" });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "stroke", "width" }, .{ .number = 2 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "box", "radius" }, .{ .number = 7 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "bar", "color" }, .{ .string = "0.6,0.2,0.1" });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "bar", "width" }, .{ .number = 4 });
    try setRecordPathValue(&state, object, "markdown", &.{ "quote", "bar", "dash" }, .{ .string = "8,3" });

    const quote = core.render_policy.resolve(&state, state.getNode(object).?).content.text.markdown.quote;
    try expectColor(0.2, 0.3, 0.4, quote.color.?);
    try expectFloat(12, quote.inset);
    try expectFloat(18, quote.pad_x);
    try expectFloat(9, quote.pad_y);
    try expectColor(0.9, 0.8, 0.7, quote.fill.base.solid);
    try expectColor(0.1, 0.5, 0.3, quote.stroke.?.color);
    try expectFloat(2, quote.stroke.?.width);
    try expectFloat(7, quote.radius);
    try expectColor(0.6, 0.2, 0.1, quote.bar.?.color);
    try expectFloat(4, quote.bar.?.width);
    try testing.expectEqualSlices(f32, &.{ 8, 3 }, quote.bar.?.dash.slice());
}

test "render policy: markdown headings resolve their own text paint" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "## Heading");
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "size" }, .{ .number = 35 });
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "line_height" }, .{ .number = 42 });
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "color" }, .{ .string = "0.1,0.6,0.2" });
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "font", "family" }, .{ .string = "Avenir Next" });
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "font", "weight" }, .{ .number = 650 });
    try setRecordPathValue(&state, object, "math", &.{"scale"}, .{ .number = 1.3 });
    try setRecordPathValue(&state, object, "math", &.{"inline_spacing"}, .{ .number = 0.2 });
    try setRecordPathValue(&state, object, "math", &.{"display_gap"}, .{ .number = 2.4 });
    try setRecordPathValue(&state, object, "math", &.{"display_fit"}, .{ .string = "shrink" });
    try setRecordPathValue(&state, object, "math", &.{"align"}, .{ .string = "left" });
    try setRecordPathValue(&state, object, "headings", &.{ "h2", "emoji_spacing" }, .{ .number = 0.25 });

    const resolved = core.render_policy.resolve(&state, state.getNode(object).?);
    const heading = resolved.content.text.headings[1].?;
    try expectFloat(35, heading.font_size);
    try expectFloat(42, heading.line_height);
    try expectColor(0.1, 0.6, 0.2, heading.color);
    try testing.expectEqualStrings("Avenir Next", heading.font.family);
    try testing.expectEqual(@as(u16, 650), heading.font.weight);

    const selected = resolved.content.text.forMarkdownHeading(2);
    try expectFloat(35, selected.typography.font_size);
    try expectFloat(42, selected.typography.line_height);
    try expectColor(0.1, 0.6, 0.2, selected.typography.color);
    try expectFloat(1.3, selected.math.scale);
    try expectFloat(0.2, selected.math.inline_spacing);
    try expectFloat(2.4, selected.math.display_gap);
    try testing.expectEqual(core.render_paint.MathFit.shrink, selected.math.display_fit);
    try testing.expectEqual(core.render_paint.HorizontalAlign.left, selected.math.horizontal_align);
    try expectFloat(0.25, selected.typography.emoji_spacing);
}

test "render policy: native payloads determine rendering kinds without properties" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const cases = [_]struct { payload: document_testing.FixtureInput, kind: core.render_paint.RenderKind }{
        .{ .payload = .text, .kind = .text },
        .{ .payload = .code, .kind = .code },
        .{ .payload = .latex, .kind = .latex },
        .{ .payload = .image, .kind = .raster_asset },
        .{ .payload = .pdf, .kind = .vector_asset },
    };
    for (cases) |case| {
        const id = try document_testing.native(&state, page, "Content", case.payload, "Example");
        const node = state.getNode(id).?;
        try testing.expectEqual(@as(usize, 0), node.fields.items.len);
        try testing.expectEqual(case.kind, core.render_policy.resolveKind(node));
    }
    const group_id = try document_testing.group(&state, page, &.{}, null);
    try testing.expectEqual(core.render_paint.RenderKind.chrome_only, core.render_policy.resolveKind(state.getNode(group_id).?));
}

test "render policy: math alignment is read from each content style" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Page");
    const text_object = try document_testing.native(&state, page, "body", .text, "$$x^2$$");
    try setRecordPathValue(&state, text_object, "math", &.{"align"}, .{ .enum_case = .{ .enum_name = "Align", .case_name = "left" } });
    const resolved_text = core.render_policy.resolve(&state, state.getNode(text_object).?);
    try testing.expectEqual(core.render_paint.HorizontalAlign.left, resolved_text.content.text.math.horizontal_align);

    const invalid_text_object = try document_testing.native(&state, page, "body", .text, "$$z^2$$");
    try setRecordPathValue(&state, invalid_text_object, "math", &.{"align"}, .{ .string = "sideways" });
    const resolved_invalid = core.render_policy.resolve(&state, state.getNode(invalid_text_object).?);
    try testing.expectEqual(core.render_paint.HorizontalAlign.center, resolved_invalid.content.text.math.horizontal_align);

    const latex_object = try document_testing.native(&state, page, "latex", .latex, "$x^2$");
    try setRecordPathValue(&state, latex_object, "image", &.{"align"}, .{ .enum_case = .{ .enum_name = "Align", .case_name = "right" } });
    const resolved_latex = core.render_policy.resolve(&state, state.getNode(latex_object).?);
    try testing.expectEqual(core.render_paint.HorizontalAlign.right, resolved_latex.content.latex.horizontal_align);
}

fn initPageGraph(state: *core.DocumentState, page_id: model.NodeId) !graph.PageLayoutGraph {
    var inputs = try core.layout.partition.Document.init(testing.allocator, state);
    defer inputs.deinit(testing.allocator);
    var fixture = LayoutFixture.init(state);
    defer fixture.deinit();
    for (inputs.pages) |page| {
        if (page.page_id == page_id) return graph.PageLayoutGraph.init(testing.allocator, try fixture.work(), page);
    }
    return error.UnknownNode;
}

test "layout graph: adjacency preserves nested parents and component order across allocation failures" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("page");
    const a = try document_testing.native(&state, page, "a", .text, "a");
    const b = try document_testing.native(&state, page, "b", .text, "b");
    const c = try document_testing.native(&state, page, "c", .text, "c");
    const left = try document_testing.group(&state, page, &.{ a, b }, null);
    const right = try document_testing.group(&state, page, &.{c}, null);
    const outer = try document_testing.group(&state, page, &.{ left, right }, null);
    try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 30, null);
    try state.constraints.addAnchor(state.allocator, b, .left, .{ .node = .{ .node_id = a, .anchor = .right } }, 40, null);
    try state.constraints.addAnchor(state.allocator, b, .top, .{ .node = .{ .node_id = a, .anchor = .top } }, 0, null);
    try addDefaultAlignment(&state, c, b);
    var node_ids = [_]model.NodeId{ a, b, c, left, right, outer };
    var constraint_indexes = [_]usize{ 0, 1, 2, 3 };
    const inputs = core.layout.partition.Page{
        .page_id = page,
        .node_ids = &node_ids,
        .constraint_indexes = &constraint_indexes,
    };
    try inspectIndexedPageGraph(testing.allocator, &state, inputs, b, outer);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, inspectIndexedPageGraph, .{ &state, inputs, b, outer });
}

fn inspectIndexedPageGraph(allocator: std.mem.Allocator, state: *core.DocumentState, inputs: core.layout.partition.Page, target: model.NodeId, outer: model.NodeId) !void {
    var area = try core.layout.Workspace.init(allocator, state, inputs);
    defer area.deinit();
    var page_graph = try graph.PageLayoutGraph.init(allocator, &area, inputs);
    defer page_graph.deinit();
    try testing.expectEqual(@as(usize, 1), page_graph.default_alignment_constraints.len);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, page_graph.targetConstraintIndexes(target));
    try testing.expectEqualSlices(usize, &.{3}, page_graph.parentGroupIndexes(target));
    try testing.expectEqual(@as(f32, 30), page_graph.constraintTargetingAnchor(target, .left).?.offset);
    try testing.expectEqual(@as(usize, 0), page_graph.targetConstraintIndexes(9999).len);
    try testing.expectEqual(@as(usize, 0), page_graph.parentGroupIndexes(9999).len);
    var workspace = try graph.AxisWorkspace.init(allocator, &area, &page_graph, .horizontal);
    defer workspace.deinit();
    var components = try workspace.dependencyComponents(allocator, &area, .{});
    defer components.deinit();
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4, 5 }, components.rootIndexes());
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, components.memberIndexes(1));
    try testing.expectEqual(@as(?usize, 0), components.fallbackRootIndex(&area, 1));
    var subgraph = try page_graph.groupSubgraph(allocator, &area, outer);
    defer subgraph.deinit();
    try testing.expectEqualSlices(usize, &.{ 3, 0, 1, 4, 2 }, subgraph.indexes.items);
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

test "layout graph: normalized split constraints need no preliminary frames" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    const page = try state.addPage("Split");
    var input = core.Value{ .record = core.RecordValue.init(ast.Type.recordType("Label")) };
    defer input.deinit(testing.allocator);
    var inner_value = try compositionInput(testing.allocator, &.{ input, input }, .equal_vertical, 32);
    defer inner_value.deinit(testing.allocator);
    var outer_value = try compositionInput(testing.allocator, &.{ input, inner_value }, .equal_horizontal, 32);
    defer outer_value.deinit(testing.allocator);
    const outer = try state.registerPlacement(page, outer_value, null);
    const inner = state.childrenOf(outer).?[1];
    try state.collectDefaultAlignments();
    var inputs = try core.layout.partition.Document.init(testing.allocator, &state);
    defer inputs.deinit(testing.allocator);
    try inspectSplitGraph(testing.allocator, &state, inputs.pages[0], inner, outer);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, inspectSplitGraph, .{ &state, inputs.pages[0], inner, outer });
}

fn inspectSplitGraph(allocator: std.mem.Allocator, state: *core.DocumentState, inputs: core.layout.partition.Page, inner: model.NodeId, outer: model.NodeId) !void {
    var area = try core.layout.Workspace.init(allocator, state, inputs);
    defer area.deinit();
    var split = try graph.PageLayoutGraph.init(allocator, &area, inputs);
    defer split.deinit();
    try testing.expect(split.hasSplitChildren(outer));
    try testing.expect(split.hasSplitChildren(inner));
    for (split.constraints) |constraint| try testing.expect(constraint.role != .size);
    try testing.expectEqual(@as(usize, 4), split.default_alignment_constraints.len);
    for (split.default_alignment_constraints) |constraint| {
        if (!constraint.group_split) {
            try testing.expectEqual(model.Anchor.top, constraint.target_anchor);
            continue;
        }
        const parent = constraint.source.node.node_id;
        try testing.expect(parent == inner or parent == outer);
        try testing.expectEqual(if (parent == inner) model.Anchor.left else model.Anchor.top, constraint.target_anchor);
    }
}

test "layout groups: required split height does not assign page coordinates" {
    for ([_]ast.GroupComposition{ .equal_horizontal, .equal_vertical }) |direction| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var fixture = LayoutFixture.init(&state);
        defer fixture.deinit();
        const page = try state.addPage("Measured split");
        var input = core.Value{ .record = core.RecordValue.init(ast.Type.recordType("Label")) };
        defer input.deinit(testing.allocator);
        var value = try compositionInput(testing.allocator, &.{ input, input }, direction, 32);
        defer value.deinit(testing.allocator);
        const group = try state.registerPlacement(page, value, null);
        const children = state.childrenOf(group).?;
        const a = children[0];
        const b = children[1];
        try state.collectDefaultAlignments();
        (try fixture.frame(a)).height = 40;
        (try fixture.frame(b)).height = 100;
        var page_graph = try initPageGraph(&state, page);
        defer page_graph.deinit();
        var vertical = try graph.AxisWorkspace.init(testing.allocator, try fixture.work(), &page_graph, .vertical);
        defer vertical.deinit();
        _ = try core.layout.groups.updateAxisStates(try fixture.work(), &vertical);
        const measured = vertical.stateOf(group).?.*;
        try expectFloat(if (direction == .equal_horizontal) 100 else 232, measured.size.?);
        try testing.expect(measured.size_is_default);
        try testing.expect(measured.start == null and measured.end == null and measured.center == null);
    }
}

const WidthSensitiveMeasurement = struct {
    target: model.NodeId,
    last_width: f32 = 0,

    fn measure(context: *anyopaque, _: *core.layout.Workspace, node: *const model.Node, width: f32, mode: model.LayoutMeasurementMode) !?model.LayoutMeasurement {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (node.id != self.target) return null;
        if (mode == .natural) return .{ .width = 48, .height = 36 };
        self.last_width = width;
        return .{ .width = width, .height = if (width < 48) @as(f32, 72) else 36 };
    }
};

const FormulaMeasurement = struct {
    fn measure(_: *anyopaque, _: *core.layout.Workspace, node: *const model.Node, width: f32, _: model.LayoutMeasurementMode) !?model.LayoutMeasurement {
        if (core.nodePayloadKind(node) != .latex) return null;
        return .{ .width = 300, .height = 60, .measured_width = width };
    }
};

test "layout diagnostics: formulas stay at the top of larger frames without ink bounds" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page = try state.addPage("Top aligned formula");
    const formula = try document_testing.native(&state, page, "formula", .latex, "formula");
    try addFixedSize(&state, formula, 500, 400);
    try state.constraints.addAnchor(state.allocator, formula, .left, .{ .page = .left }, 96, null);
    try state.constraints.addAnchor(state.allocator, formula, .top, .{ .page = .top }, 20, null);
    var context: u8 = 0;
    try solveDocumentStateWithOptions(&fixture, null, .{ .measurement_provider = .{ .context = &context, .measure = FormulaMeasurement.measure } });
    const diagnostics = fixture.result.pages[0].diagnostics;
    try testing.expectEqual(@as(usize, 1), diagnostics.len);
    try testing.expectEqual(formula, diagnostics[0].node_id);
    try testing.expect(diagnostics[0].data == .page_overflow);
    try expectFloat(20, diagnostics[0].data.page_overflow.overflow_top);
}

test "layout diagnostics: formulas wider than their frame are fitted as the renderer draws them" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page = try state.addPage("Fitted formula");
    const formula = try document_testing.native(&state, page, "formula", .latex, "formula");
    try addFixedSize(&state, formula, 200, 100);
    // The measured formula is 300 wide; drawn unfitted it would end at 1300.
    try state.constraints.addAnchor(state.allocator, formula, .left, .{ .page = .left }, 1000, null);
    try state.constraints.addAnchor(state.allocator, formula, .top, .{ .page = .top }, -100, null);
    var context: u8 = 0;
    try solveDocumentStateWithOptions(&fixture, null, .{ .measurement_provider = .{ .context = &context, .measure = FormulaMeasurement.measure } });
    for (fixture.result.pages[0].diagnostics) |diagnostic| {
        try testing.expect(diagnostic.data != .page_overflow);
    }
}

test "layout allocation: nested empty groups accept zero-width frames" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page = try state.addPage("Empty groups");
    const inner = try document_testing.group(&state, page, &.{}, null);
    const outer = try document_testing.group(&state, page, &.{inner}, null);
    for ([_]model.NodeId{ inner, outer }) |id| {
        try addFixedSize(&state, id, 0, 0);
        try state.constraints.addAnchor(state.allocator, id, .left, .{ .page = .left }, 96, null);
        try state.constraints.addAnchor(state.allocator, id, .top, .{ .page = .top }, -96, null);
    }
    try finalizeDocumentState(&fixture);
    try expectFloat(0, (try fixture.frame(inner)).width);
    try expectFloat(0, (try fixture.frame(outer)).width);
}

test "layout allocation: separate formulas center in the column independently of prose length" {
    for ([_][]const u8{ "Short", "A longer paragraph whose measured prose width must not determine the center of the following formula." }) |prose| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var fixture = LayoutFixture.init(&state);
        defer fixture.deinit();
        const page = try state.addPage("Column");
        const body = try document_testing.native(&state, page, "body", .text, prose);
        const formula = try document_testing.native(&state, page, "formula", .latex, "formula");
        try setLayoutWrap(&state, body, "on");
        try document_testing.setPath(&state, formula, "image", &.{"align"}, .{ .enum_case = .{ .enum_name = "Align", .case_name = "center" } });
        const column = try state.adoptGroup(page, &.{ body, formula }, .vertical, 32, null);
        try state.collectDefaultAlignments();
        var context: u8 = 0;
        try solveDocumentStateWithOptions(&fixture, null, .{ .measurement_provider = .{ .context = &context, .measure = FormulaMeasurement.measure } });
        try expectFloat(1120, (try fixture.frame(column)).width);
        try expectFloat(1120, (try fixture.frame(body)).width);
        try expectFloat(300, (try fixture.frame(formula)).width);
        try expectFloat(490, (try fixture.frame(formula)).x);
    }
}

fn expectHeightAtFinalWidth(width: f32, wrap: []const u8) !void {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("Final width");
    const object = try document_testing.native(&state, page, "body", .text, "width-dependent content");
    const follower = try document_testing.native(&state, page, "following", .text, "following content");
    try setLayoutWrap(&state, object, wrap);
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 0, .{ .label = "body-left" });
    try state.constraints.addAnchor(state.allocator, object, .right, .{ .node = .{ .node_id = object, .anchor = .left } }, width, .{ .label = "body-width" });
    try state.constraints.addAnchor(state.allocator, object, .top, .{ .page = .top }, -100, .{ .label = "body-top" });
    try state.constraints.addAnchor(state.allocator, follower, .top, .{ .node = .{ .node_id = object, .anchor = .bottom } }, -10, .{ .label = "following-top" });
    var measurement = WidthSensitiveMeasurement{ .target = object };
    try solveDocumentStateWithOptions(&state_layout, null, .{ .measurement_provider = .{ .context = &measurement, .measure = WidthSensitiveMeasurement.measure } });
    const frame = (try state_layout.frame(object)).*;
    try testing.expectEqual(width, frame.width);
    try testing.expectEqual(width, measurement.last_width);
    try expectFloat(72, frame.height);
    const next = (try state_layout.frame(follower)).*;
    try expectFloat(core.layout.Defaults.height - 100 - 72 - 10, next.y + next.height);
}

test "layout solver: subpixel width changes invalidate height before vertical solving" {
    try expectHeightAtFinalWidth(47.995, "on");
}

test "layout solver: width-dependent height is independent of the outer wrap policy" {
    try expectHeightAtFinalWidth(24, "off");
}

fn finalizeWithAllocationFailures(allocator: std.mem.Allocator, conflict: bool) !void {
    var state = try initEmptyDocumentStateWithAllocator(allocator);
    defer state.deinit();
    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "");
    try addFixedSize(&state, object, 100, 40);
    try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 100, null);
    if (conflict) try state.constraints.addAnchor(state.allocator, object, .left, .{ .page = .left }, 120, null);
    var result = try solver.finalizeDocument(&state, null, .{ .jobs = 1 });
    defer result.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), result.pages.len);
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
    if (conflict) {
        try testing.expectError(error.ConstraintConflict, result.validate());
        try testing.expect(result.failureCount() > 0);
        var failures = result.pages[0].constraintFailures();
        try testing.expect(failures.next().?.propagation != null);
    } else {
        try result.validate();
        try expectFloat(100, result.nodeFrame(object).?.x);
    }
}

test "layout solver: finalization releases results on every allocation failure" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, finalizeWithAllocationFailures, .{false});
    try allocation_testing.checkAllAllocationFailures(testing.allocator, finalizeWithAllocationFailures, .{true});
}

test "layout results preserve source and prior generations across sequential and parallel solves" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var objects: [3]model.NodeId = undefined;
    for (&objects, 0..) |*object, index| {
        const page = try state.addPage("Page");
        object.* = try document_testing.native(&state, page, "body", .text, "Hello");
        try state.constraints.addAnchor(state.allocator, object.*, .left, .{ .page = .left }, if (index == 0) -40 else 60, .{ .label = "left" });
        if (index == 1) try state.constraints.addAnchor(state.allocator, object.*, .left, .{ .page = .left }, 80, .{ .label = "conflicting-left" });
    }
    const node_count = state.graph.nodes.items.len;
    var sequential = try solver.solveDocument(&state, null, .{ .jobs = 1 });
    defer sequential.deinit(testing.allocator);
    var parallel = try solver.solveDocument(&state, null, .{ .jobs = 3, .io = testing.io });
    defer parallel.deinit(testing.allocator);
    try testing.expectEqualDeep(sequential.pages, parallel.pages);
    try testing.expectEqual(node_count, state.graph.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), state.diagnostics.entries.items.len);
    try testing.expectEqual(@as(usize, 0), state.diagnostics.constraint_failures.items.len);
    try testing.expect(sequential.pages[0].diagnostics.len > 0);
    try testing.expectError(error.ConstraintConflict, sequential.pages[1].validate());
    try sequential.pages[2].validate();
    const old_frame = sequential.nodeFrame(objects[2]).?;
    state.constraints.active.items[3].offset = 90;
    var next = try solver.finalizeDocument(&state, null, .{ .jobs = 1 });
    defer next.deinit(testing.allocator);
    try testing.expectEqualDeep(old_frame, sequential.nodeFrame(objects[2]).?);
    try expectFloat(90, next.nodeFrame(objects[2]).?.x);
}
