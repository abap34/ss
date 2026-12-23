const std = @import("std");
const edit = @import("editor_edit");
const shape = edit.shape;
const icon = edit.icon;
const image = edit.image;
const component = edit.component;

fn relationSource(source: []const u8, target: []const u8, source_endpoint: []const u8, offset: ?[]const u8) edit.RelationSource {
    const target_start = std.mem.indexOf(u8, source, target).?;
    const source_start = std.mem.indexOfPos(u8, source, target_start + target.len, source_endpoint).?;
    return .{
        .target = .{ .start = target_start, .end = target_start + target.len },
        .source = .{ .start = source_start, .end = source_start + source_endpoint.len },
        .offset = if (offset) |text| blk: {
            const offset_start = std.mem.indexOfPos(u8, source, source_start + source_endpoint.len, text).?;
            break :blk .{ .start = offset_start, .end = offset_start + text.len };
        } else null,
    };
}

fn existingUpdate(source: []const u8, target: []const u8, source_endpoint: []const u8, offset: ?[]const u8, horizontal: bool) edit.ExistingUpdate {
    return .{ .source = relationSource(source, target, source_endpoint, offset), .horizontal = horizontal };
}

fn numericTokenAfter(source: []const u8, marker: []const u8) edit.ByteSpan {
    const start = std.mem.indexOf(u8, source, marker).? + marker.len;
    var end = start;
    while (end < source.len and (std.ascii.isDigit(source[end]) or source[end] == '.' or source[end] == '-')) end += 1;
    return .{ .start = start, .end = end };
}

fn readFixture(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const full_path = try std.fs.path.join(allocator, &.{ "tests/fixtures/editor/edit", path });
    defer allocator.free(full_path);
    return try std.Io.Dir.cwd().readFileAlloc(std.testing.io, full_path, allocator, .limited(64 * 1024));
}

fn expectFixtureOutput(allocator: std.mem.Allocator, path: []const u8, actual: []const u8) !void {
    const expected_path = try std.fs.path.join(allocator, &.{ "expected", path });
    defer allocator.free(expected_path);
    const expected = try readFixture(allocator, expected_path);
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
}

test "page body indentation skips only double semicolon comments" {
    for ([_][]const u8{ ";;", "#" }, [_][]const u8{ "  ", "    " }) |marker, expected| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "page Example\n    {s} text\n  text!(\"Body\")\nend\n", .{marker});
        defer std.testing.allocator.free(source);
        const page_span = edit.ByteSpan{ .start = 0, .end = source.len };
        const insertion = edit.pageEndLineStart(source, page_span).?;
        try std.testing.expectEqualStrings(expected, edit.pageBodyIndent(source, page_span, insertion));
    }
}

test "component removal deletes complete multiline statements and adjacent constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\  let keep = rectangle!(40, 40)
        \\  let removed = rectangle!(
        \\    160,
        \\    100,
        \\  )
        \\  ~ removed.left == keep.right + 20
        \\  ~!~ removed.top == page.top - 40
        \\  ~ keep.top == page.top - 10
        \\end
        \\
    ;
    const statement_start = std.mem.indexOf(u8, source, "let removed").?;
    const statement_end = std.mem.indexOf(u8, source, "\n  ~ removed.left").?;
    const first_constraint = std.mem.indexOf(u8, source, "~ removed.left").?;
    const first_constraint_end = std.mem.indexOfPos(u8, source, first_constraint, "\n").?;
    const second_constraint = std.mem.indexOf(u8, source, "~!~ removed.top").?;
    const second_constraint_end = std.mem.indexOfPos(u8, source, second_constraint, "\n").?;
    var result = try component.removeStatements(allocator, source, .{
        .start = 0,
        .end = source.len,
    }, &.{
        .{ .start = statement_start, .end = statement_end },
        .{ .start = first_constraint, .end = first_constraint_end },
        .{ .start = second_constraint, .end = second_constraint_end },
    });
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let keep = rectangle!(40, 40)
        \\  ~ keep.top == page.top - 10
        \\end
        \\
    , updated);
}

test "component removal deduplicates the same statement span" {
    const allocator = std.testing.allocator;
    const source = "page Example\n  rectangle!(40, 40)\nend\n";
    const start = std.mem.indexOf(u8, source, "rectangle!").?;
    const end = start + "rectangle!(40, 40)".len;
    var result = try component.removeStatements(allocator, source, .{
        .start = 0,
        .end = source.len,
    }, &.{
        .{ .start = start, .end = end },
        .{ .start = start, .end = end },
    });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.edits.len);
}

test "component width appends a page-level dimension update" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\  let item = text!("Editable")
        \\end
        \\
    ;
    var result = (try edit.componentWidth(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "item",
        240,
        null,
        null,
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let item = text!("Editable")
        \\  ~!~ item.width == 240
        \\end
        \\
    , updated);
}

test "component width replaces direct and anchor update values" {
    const allocator = std.testing.allocator;
    const dimension_source =
        \\page Example
        \\  let item = text!("Editable")
        \\  ~!~ item.width == 180
        \\end
        \\
    ;
    const dimension_value = numericTokenAfter(dimension_source, "item.width == ");
    var dimension_result = (try edit.componentWidth(
        allocator,
        dimension_source,
        .{ .start = 0, .end = dimension_source.len },
        "item",
        260,
        .{ .value = dimension_value, .direct_dimension = true },
        null,
    )).?;
    defer dimension_result.deinit(allocator);
    const dimension_updated = try edit.applyEdits(allocator, dimension_source, dimension_result.edits);
    defer allocator.free(dimension_updated);
    try std.testing.expect(std.mem.indexOf(u8, dimension_updated, "~!~ item.width == 260") != null);

    const anchor_source =
        \\page Example
        \\  let item = text!("Editable")
        \\  ~!~ item.right == item.left + 180
        \\end
        \\
    ;
    const offset_start = std.mem.indexOf(u8, anchor_source, "+ 180").?;
    var anchor_result = (try edit.componentWidth(
        allocator,
        anchor_source,
        .{ .start = 0, .end = anchor_source.len },
        "item",
        260,
        .{
            .value = .{ .start = offset_start, .end = offset_start + "+ 180".len },
            .direct_dimension = false,
        },
        null,
    )).?;
    defer anchor_result.deinit(allocator);
    const anchor_updated = try edit.applyEdits(allocator, anchor_source, anchor_result.edits);
    defer allocator.free(anchor_updated);
    try std.testing.expect(std.mem.indexOf(u8, anchor_updated, "~!~ item.right == item.left + 260") != null);
}

test "shape insertion emits a canonical rectangle source block" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\end
        \\
    ;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "rectangle_item",
        .{ .rectangle = .{
            .bounds = .{ .x = 24, .y = 36, .width = 160, .height = 100 },
            .fill = .{ .enabled = true, .color = "#e8f1ff", .opacity = 0.8 },
            .stroke = .{ .enabled = true, .color = "#2563eb", .width = 1.6, .style = .solid },
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let rectangle_item = rectangle!(width = 160, height = 100, style = with { fill = solid_fill(c"#e8f1ff", 0.8), stroke = solid_stroke(c"#2563eb", 1.6) })
        \\  ~!~ rectangle_item.left == page.left + 24
        \\  ~!~ rectangle_item.top == page.top - 36
        \\end
        \\
    , updated);
}

test "shape insertion emits the stdlib speech bubble constructor" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\end
        \\
    ;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "speech_bubble_item",
        .{ .speech_bubble = .{
            .bounds = .{ .x = 48, .y = 64, .width = 180, .height = 120 },
            .fill = .{ .enabled = true, .color = "#e8f1ff", .opacity = 1 },
            .stroke = .{ .enabled = true, .color = "#2563eb", .width = 1.6, .style = .solid },
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(
        u8,
        updated,
        "let speech_bubble_item = speech_bubble!(width = 180, height = 120, style = with {",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        updated,
        "~!~ speech_bubble_item.left == page.left + 48",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        updated,
        "~!~ speech_bubble_item.top == page.top - 64",
    ) != null);
}

test "icon insertion emits a typed constructor with size and position constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\end
        \\
    ;
    var result = (try icon.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "star_icon",
        "fa-solid:star",
        .{ .x = 24, .y = 36, .width = 72, .height = 80 },
        "#2563eb",
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let star_icon = icon!("fa-solid:star", with { tint = c"#2563eb" })
        \\  ~!~ star_icon.width == 72
        \\  ~!~ star_icon.height == 80
        \\  ~!~ star_icon.left == page.left + 24
        \\  ~!~ star_icon.top == page.top - 36
        \\end
        \\
    , updated);
}

test "image insertion emits an asset constructor with size and position constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\page Example
        \\  text! "Body"
        \\  ~ other.left == page.left + 10
        \\end
        \\
    ;
    var result = (try image.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        std.mem.indexOf(u8, source, "~ other").?,
        "image",
        "images/paste 1.png",
        .{ .x = 100, .y = 120, .width = 640, .height = 360 },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  text! "Body"
        \\  let image = image!("images/paste 1.png")
        \\  ~!~ image.width == 640
        \\  ~!~ image.height == 360
        \\  ~!~ image.left == page.left + 100
        \\  ~!~ image.top == page.top - 120
        \\  ~ other.left == page.left + 10
        \\end
        \\
    , updated);
}

test "image insertion rejects paths that would need escaping" {
    const source = "page Example\nend\n";
    for ([_][]const u8{ "", "/abs/a.png", "a\"b.png", "a\\b.png", "a\nb.png" }) |path| {
        try std.testing.expect(!image.validPathLiteral(path));
        try std.testing.expectError(error.InvalidImagePath, image.insert(
            std.testing.allocator,
            source,
            .{ .start = 0, .end = source.len },
            null,
            "image",
            path,
            .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        ));
    }
    try std.testing.expect(image.validPathLiteral("../shared/日本語.png"));
}

test "shape insertion preserves circle dimensions and disabled paint" {
    const allocator = std.testing.allocator;
    const source =
        \\page Empty
        \\end
        \\
    ;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "circle_item",
        .{ .circle = .{
            .bounds = .{ .x = 0, .y = 0, .width = 80, .height = 80 },
            .fill = .{ .enabled = false, .color = "#ffffff", .opacity = 1 },
            .stroke = .{ .enabled = false, .color = "#000000", .width = 2, .style = .dotted },
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "circle!(width = 80, height = 80, style = with {") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "fill = no_fill()") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "stroke = no_stroke()") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "page.left + 0") == null);
}

test "closed shape geometry edits width and height independently" {
    const allocator = std.testing.allocator;
    const source = "rectangle!(160, 100, with {})";
    var result = try shape.closedGeometryEdits(allocator, .{
        .width = .{ .expression = numericTokenAfter(source, "rectangle!(") },
        .height = .{ .expression = numericTokenAfter(source, "rectangle!(160, ") },
    }, .{ .x = 0, .y = 0, .width = 210, .height = 64 });
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        "rectangle!(210, 64, with {})",
        updated,
    );
}

test "shape insertion precedes the first existing constraint" {
    const allocator = std.testing.allocator;
    const source =
        \\page Ordered
        \\  let existing_item = rectangle!(20, 20)
        \\  ~ existing_item.left == page.left + 10
        \\end
        \\
    ;
    const constraint_start = std.mem.indexOf(u8, source, "~ existing_item").?;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        constraint_start,
        "arrow_shape_item",
        .{ .arrow = .{
            .bounds = .{ .x = 30, .y = 40, .width = 170, .height = 90 },
            .fill = .{ .enabled = true, .color = "#fef3c7", .opacity = 1 },
            .stroke = .{ .enabled = true, .color = "#92400e", .width = 1.5, .style = .dashed },
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    const inserted_start = std.mem.indexOf(u8, updated, "let arrow_shape_item").?;
    const existing_constraint = std.mem.indexOf(u8, updated, "~ existing_item").?;
    try std.testing.expect(inserted_start < existing_constraint);
    try std.testing.expect(std.mem.indexOf(u8, updated, "= block_arrow!(width = 170, height = 90, style = with {") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "dashed_stroke(c\"#92400e\", 1.5)") != null);
}

test "line insertion emits local endpoints without a fill" {
    const allocator = std.testing.allocator;
    const source =
        \\page Lines
        \\end
        \\
    ;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "line_item",
        .{ .line = .{
            .bounds = .{ .x = 24, .y = 36, .width = 160, .height = 80 },
            .start = .{ .x = 0, .y = 1 },
            .end = .{ .x = 1, .y = 0 },
            .stroke = .{ .enabled = true, .color = "#2563eb", .width = 2, .style = .dash_dot },
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Lines
        \\  let line_item = line!(width = 160, height = 80, start_x = 0, start_y = 1, end_x = 1, end_y = 0, style = with { stroke = dash_dot_stroke(c"#2563eb", 2) })
        \\  ~!~ line_item.left == page.left + 24
        \\  ~!~ line_item.top == page.top - 36
        \\end
        \\
    , updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "fill") == null);
}

test "elbow line insertion emits independent endpoint arrows" {
    const allocator = std.testing.allocator;
    const source =
        \\page Lines
        \\end
        \\
    ;
    var result = (try shape.insert(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        null,
        "elbow_line_item",
        .{ .elbow_line = .{
            .bounds = .{ .x = 24, .y = 36, .width = 160, .height = 80 },
            .start = .{ .x = 0, .y = 0 },
            .end = .{ .x = 1, .y = 1 },
            .stroke = .{ .enabled = true, .color = "#4b5563", .width = 2, .style = .solid },
            .arrow_start = true,
            .arrow_end = true,
        } },
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Lines
        \\  let elbow_line_item = elbow_line!(width = 160, height = 80, start_x = 0, start_y = 0, end_x = 1, end_y = 1, style = with { stroke = solid_stroke(c"#4b5563", 2) }, start_marker = open_arrow_marker(10, c"#4b5563", 2), end_marker = open_arrow_marker(10, c"#4b5563", 2))
        \\  ~!~ elbow_line_item.left == page.left + 24
        \\  ~!~ elbow_line_item.top == page.top - 36
        \\end
        \\
    , updated);
}

test "line geometry edits preserve endpoint order in canonical source" {
    const allocator = std.testing.allocator;
    const source =
        \\page Lines
        \\  let line_item = line!(160, 1, start_x = 0, start_y = 0.5, end_x = 1, end_y = 0.5, style = with { stroke = solid_stroke(c"#2563eb", 2) })
        \\  ~!~ line_item.left == page.left + 40
        \\  ~!~ line_item.top == page.top - 49.5
        \\end
        \\
    ;
    const geometry = shape.normalizeLine(
        .{ .x = 250, .y = 80 },
        .{ .x = 70, .y = 80 },
        1280,
        720,
    ).?;
    try std.testing.expectEqual(@as(f64, 70), geometry.bounds.x);
    try std.testing.expectEqual(@as(f64, 79.5), geometry.bounds.y);
    try std.testing.expectEqual(@as(f64, 1), geometry.start.x);
    try std.testing.expectEqual(@as(f64, 0), geometry.end.x);

    var result = try shape.lineGeometryEdits(allocator, .{
        .width = .{ .expression = numericTokenAfter(source, "line!(") },
        .height = .{ .expression = numericTokenAfter(source, "line!(160, ") },
        .start_x = .{ .expression = numericTokenAfter(source, "start_x = ") },
        .start_y = .{ .expression = numericTokenAfter(source, "start_y = ") },
        .end_x = .{ .expression = numericTokenAfter(source, "end_x = ") },
        .end_y = .{ .expression = numericTokenAfter(source, "end_y = ") },
    }, geometry);
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(
        u8,
        updated,
        "line!(180, 1, start_x = 1, start_y = 0.5, end_x = 0, end_y = 0.5, style = with {",
    ) != null);
}

test "line style edits rewrite the stroke and toggle marker arguments" {
    const allocator = std.testing.allocator;
    const source = "line!(160, 1, style = with { stroke = solid_stroke(c\"#2563eb\", 2) }, start_marker = open_arrow_marker(10, c\"#2563eb\", 2))";
    const stroke_start = std.mem.indexOf(u8, source, "solid_stroke").?;
    const stroke_end = std.mem.indexOf(u8, source, " }").?;
    const marker_start = std.mem.indexOf(u8, source, "open_arrow_marker").?;
    const call_end = source.len - 1;
    const stroke: shape.Stroke = .{ .enabled = true, .color = "#ff0000", .width = 3, .style = .dashed };
    var result = try shape.lineStyleEdits(allocator, .{
        .stroke = .{ .expression = .{ .start = stroke_start, .end = stroke_end } },
        .start_marker = .{ .start = marker_start, .end = call_end },
        .end_marker = null,
        .insertion = .{ .start = call_end, .end = call_end },
    }, .{
        .stroke = stroke,
        .stroke_changed = true,
        .arrow_start = false,
        .arrow_end = true,
        .had_arrow_start = true,
        .had_arrow_end = false,
    });
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        "line!(160, 1, style = with { stroke = dashed_stroke(c\"#ff0000\", 3) }, start_marker = none, end_marker = open_arrow_marker(10, c\"#ff0000\", 3))",
        updated,
    );
}

test "line edits add the arguments a call leaves to their defaults" {
    const allocator = std.testing.allocator;
    const source = "line!(style = with { stroke = solid_stroke() })";
    const call_end = source.len - 1;
    const at: edit.ByteSpan = .{ .start = call_end, .end = call_end };
    var geometry = try shape.lineGeometryEdits(allocator, .{
        .width = .{ .insertion = .{ .at = at, .prefix = ", width = " } },
        .height = .{ .insertion = .{ .at = at, .prefix = ", height = " } },
        .start_x = .{ .insertion = .{ .at = at, .prefix = ", start_x = " } },
        .start_y = .{ .insertion = .{ .at = at, .prefix = ", start_y = " } },
        .end_x = .{ .insertion = .{ .at = at, .prefix = ", end_x = " } },
        .end_y = .{ .insertion = .{ .at = at, .prefix = ", end_y = " } },
    }, .{
        .bounds = .{ .x = 0, .y = 0, .width = 120, .height = 40 },
        .start = .{ .x = 0, .y = 1 },
        .end = .{ .x = 1, .y = 0 },
    });
    defer geometry.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), geometry.edits.len);
    const resized = try edit.applyEdits(allocator, source, geometry.edits);
    defer allocator.free(resized);
    try std.testing.expectEqualStrings(
        "line!(style = with { stroke = solid_stroke() }, width = 120, height = 40, start_x = 0, start_y = 1, end_x = 1, end_y = 0)",
        resized,
    );

    const bare = "line!(160, 1)";
    const bare_end: edit.ByteSpan = .{ .start = bare.len - 1, .end = bare.len - 1 };
    var styled = try shape.lineStyleEdits(allocator, .{
        .stroke = .{ .insertion = .{ .at = bare_end, .prefix = ", style = with { stroke = ", .suffix = " }" } },
        .start_marker = null,
        .end_marker = null,
        .insertion = bare_end,
    }, .{
        .stroke = .{ .enabled = true, .color = "#ff0000", .width = 2, .style = .solid },
        .stroke_changed = true,
        .arrow_start = false,
        .arrow_end = true,
        .had_arrow_start = false,
        .had_arrow_end = false,
    });
    defer styled.deinit(allocator);
    const updated = try edit.applyEdits(allocator, bare, styled.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        "line!(160, 1, style = with { stroke = solid_stroke(c\"#ff0000\", 2) }, end_marker = open_arrow_marker(10, c\"#ff0000\", 2))",
        updated,
    );
}

test "closed shape style edits add the entries a patch leaves out" {
    const allocator = std.testing.allocator;
    const source = "rectangle!(160, 100, with {})";
    const brace = std.mem.lastIndexOfScalar(u8, source, '}').?;
    const at: edit.ByteSpan = .{ .start = brace, .end = brace };
    var result = try shape.closedStyleEdits(allocator, .{
        .fill = .{ .insertion = .{ .at = at, .prefix = " fill = ", .group = .{ .opening = "", .closing = " ", .separator = "," } } },
        .stroke = .{ .insertion = .{ .at = at, .prefix = " stroke = ", .group = .{ .opening = "", .closing = " ", .separator = "," } } },
    }, .{ .enabled = false, .color = "#4b5563", .opacity = 1 }, .{ .enabled = true, .color = "#123456", .width = 1.6, .style = .dotted });
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        "rectangle!(160, 100, with { fill = no_fill(), stroke = dotted_stroke(c\"#123456\", 1.6) })",
        updated,
    );
}

test "closed shape style edits write only the paints that changed" {
    const red: shape.Fill = .{ .enabled = true, .color = "#ff0000", .opacity = 1 };
    const dotted: shape.Stroke = .{ .enabled = true, .color = "#123456", .width = 2, .style = .dotted };

    // An empty patch: each entry stands alone inside the braces, and a
    // comma separates the two.
    const empty_patch = "rectangle!(160, 100, with {})";
    const brace = std.mem.lastIndexOfScalar(u8, empty_patch, '}').?;
    const in_braces: edit.ByteSpan = .{ .start = brace, .end = brace };
    const braces: shape.Slot.Group = .{ .opening = "", .closing = " ", .separator = "," };
    const patch_slots: shape.ClosedStyleExpressions = .{
        .fill = .{ .insertion = .{ .at = in_braces, .prefix = " fill = ", .group = braces } },
        .stroke = .{ .insertion = .{ .at = in_braces, .prefix = " stroke = ", .group = braces } },
    };
    try expectClosedStyle(empty_patch, patch_slots, null, dotted, "rectangle!(160, 100, with { stroke = dotted_stroke(c\"#123456\", 2) })");
    try expectClosedStyle(empty_patch, patch_slots, red, null, "rectangle!(160, 100, with { fill = solid_fill(c\"#ff0000\", 1) })");
    try expectClosedStyle(empty_patch, patch_slots, red, dotted, "rectangle!(160, 100, with { fill = solid_fill(c\"#ff0000\", 1), stroke = dotted_stroke(c\"#123456\", 2) })");
    try expectClosedStyle(empty_patch, patch_slots, null, null, empty_patch);

    // No style argument: the entries share one new style argument.
    const unstyled = "rectangle!(160, 100)";
    const call_end: edit.ByteSpan = .{ .start = unstyled.len - 1, .end = unstyled.len - 1 };
    const style_argument: shape.Slot.Group = .{ .opening = ", style = with {", .closing = " }", .separator = "," };
    const argument_slots: shape.ClosedStyleExpressions = .{
        .fill = .{ .insertion = .{ .at = call_end, .prefix = " fill = ", .group = style_argument } },
        .stroke = .{ .insertion = .{ .at = call_end, .prefix = " stroke = ", .group = style_argument } },
    };
    try expectClosedStyle(unstyled, argument_slots, null, dotted, "rectangle!(160, 100, style = with { stroke = dotted_stroke(c\"#123456\", 2) })");
    try expectClosedStyle(unstyled, argument_slots, red, dotted, "rectangle!(160, 100, style = with { fill = solid_fill(c\"#ff0000\", 1), stroke = dotted_stroke(c\"#123456\", 2) })");

    // A patch with an entry: the new entry follows its value after a comma.
    const filled = "rectangle!(160, 100, with { fill = no_fill() })";
    const fill_value_start = std.mem.indexOf(u8, filled, "no_fill").?;
    const fill_value_end = std.mem.indexOf(u8, filled, " })").?;
    const after_fill: edit.ByteSpan = .{ .start = fill_value_end, .end = fill_value_end };
    const filled_slots: shape.ClosedStyleExpressions = .{
        .fill = .{ .expression = .{ .start = fill_value_start, .end = fill_value_end } },
        .stroke = .{ .insertion = .{ .at = after_fill, .prefix = ", stroke = " } },
    };
    try expectClosedStyle(filled, filled_slots, null, dotted, "rectangle!(160, 100, with { fill = no_fill(), stroke = dotted_stroke(c\"#123456\", 2) })");
    try expectClosedStyle(filled, filled_slots, red, dotted, "rectangle!(160, 100, with { fill = solid_fill(c\"#ff0000\", 1), stroke = dotted_stroke(c\"#123456\", 2) })");

    // No arguments at all: the new style argument is the first one.
    const bare = "rectangle!()";
    const bare_end: edit.ByteSpan = .{ .start = bare.len - 1, .end = bare.len - 1 };
    const bare_slots: shape.ClosedStyleExpressions = .{
        .fill = .{ .insertion = .{ .at = bare_end, .prefix = " fill = ", .group = style_argument, .empty_list = true } },
        .stroke = .{ .insertion = .{ .at = bare_end, .prefix = " stroke = ", .group = style_argument, .empty_list = true } },
    };
    try expectClosedStyle(bare, bare_slots, red, null, "rectangle!(style = with { fill = solid_fill(c\"#ff0000\", 1) })");
}

fn expectClosedStyle(
    source: []const u8,
    slots: shape.ClosedStyleExpressions,
    fill: ?shape.Fill,
    stroke: ?shape.Stroke,
    expected: []const u8,
) !void {
    const allocator = std.testing.allocator;
    var result = try shape.closedStyleEdits(allocator, slots, fill, stroke);
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(expected, updated);
}

test "geometry edits of a call without arguments start its argument list" {
    const allocator = std.testing.allocator;
    const source = "rectangle!()";
    const at: edit.ByteSpan = .{ .start = source.len - 1, .end = source.len - 1 };
    var result = try shape.closedGeometryEdits(allocator, .{
        .width = .{ .insertion = .{ .at = at, .prefix = ", width = ", .empty_list = true } },
        .height = .{ .insertion = .{ .at = at, .prefix = ", height = ", .empty_list = true } },
    }, .{ .x = 0, .y = 0, .width = 90, .height = 70 });
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings("rectangle!(width = 90, height = 70)", updated);
}

test "line style edits leave what the edit does not change" {
    const allocator = std.testing.allocator;
    const source = "line!(160, 1, start_marker = open_arrow_marker(10, c\"#2563eb\", 2))";
    const marker_start = std.mem.indexOf(u8, source, "open_arrow_marker").?;
    const call_end = source.len - 1;
    const end_span: edit.ByteSpan = .{ .start = call_end, .end = call_end };
    const expressions: shape.LineStyleExpressions = .{
        .stroke = .{ .insertion = .{ .at = end_span, .prefix = ", style = with { stroke = ", .suffix = " }" } },
        .start_marker = .{ .start = marker_start, .end = call_end },
        .end_marker = null,
        .insertion = end_span,
    };
    const theme_stroke: shape.Stroke = .{ .enabled = true, .color = "#2563eb", .width = 2, .style = .solid };

    // Adding an arrow keeps the theme's stroke out of the style.
    var arrow = try shape.lineStyleEdits(allocator, expressions, .{
        .stroke = theme_stroke,
        .stroke_changed = false,
        .arrow_start = true,
        .arrow_end = true,
        .had_arrow_start = true,
        .had_arrow_end = false,
    });
    defer arrow.deinit(allocator);
    const arrowed = try edit.applyEdits(allocator, source, arrow.edits);
    defer allocator.free(arrowed);
    try std.testing.expectEqualStrings(
        "line!(160, 1, start_marker = open_arrow_marker(10, c\"#2563eb\", 2), end_marker = open_arrow_marker(10, c\"#2563eb\", 2))",
        arrowed,
    );

    // The same style again changes nothing.
    var same = try shape.lineStyleEdits(allocator, expressions, .{
        .stroke = theme_stroke,
        .stroke_changed = false,
        .arrow_start = true,
        .arrow_end = false,
        .had_arrow_start = true,
        .had_arrow_end = false,
    });
    defer same.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), same.edits.len);

    // A changed stroke rewrites the arrow the line keeps.
    var recolored = try shape.lineStyleEdits(allocator, expressions, .{
        .stroke = .{ .enabled = true, .color = "#ff0000", .width = 2, .style = .solid },
        .stroke_changed = true,
        .arrow_start = true,
        .arrow_end = false,
        .had_arrow_start = true,
        .had_arrow_end = false,
    });
    defer recolored.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, recolored.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        "line!(160, 1, start_marker = open_arrow_marker(10, c\"#ff0000\", 2), style = with { stroke = solid_stroke(c\"#ff0000\", 2) })",
        updated,
    );
}

test "shape insertion leaves the page theme's paints out of the style" {
    const allocator = std.testing.allocator;
    const source =
        \\page Themed
        \\end
        \\
    ;
    const cases = [_]struct { shape: shape.Shape, expected: []const u8 }{
        .{
            .shape = .{ .rectangle = .{ .bounds = .{ .x = 0, .y = 0, .width = 160, .height = 100 }, .fill = null, .stroke = null } },
            .expected = "let item = rectangle!(width = 160, height = 100)\n",
        },
        .{
            .shape = .{ .circle = .{
                .bounds = .{ .x = 0, .y = 0, .width = 80, .height = 80 },
                .fill = .{ .enabled = true, .color = "#e8f1ff", .opacity = 1 },
                .stroke = null,
            } },
            .expected = "let item = circle!(width = 80, height = 80, style = with { fill = solid_fill(c\"#e8f1ff\", 1) })\n",
        },
        .{
            .shape = .{ .line = .{
                .bounds = .{ .x = 0, .y = 0, .width = 160, .height = 1 },
                .start = .{ .x = 0, .y = 0.5 },
                .end = .{ .x = 1, .y = 0.5 },
                .stroke = .{ .enabled = true, .color = "#4b5563", .width = 1.6, .style = .solid },
                .theme_stroke = true,
                .arrow_end = true,
            } },
            .expected = "let item = line!(width = 160, height = 1, start_x = 0, start_y = 0.5, end_x = 1, end_y = 0.5, end_marker = open_arrow_marker(10, c\"#4b5563\", 1.6))\n",
        },
    };
    for (cases) |case| {
        var result = (try shape.insert(allocator, source, .{ .start = 0, .end = source.len }, null, "item", case.shape)).?;
        defer result.deinit(allocator);
        const updated = try edit.applyEdits(allocator, source, result.edits);
        defer allocator.free(updated);
        try std.testing.expect(std.mem.indexOf(u8, updated, case.expected) != null);
    }
}

test "shape style expressions replace only canonical paint values" {
    const allocator = std.testing.allocator;
    const fill = try shape.fillExpression(allocator, .{
        .enabled = true,
        .color = "#123456",
        .opacity = 0.45,
    });
    defer allocator.free(fill);
    const stroke = try shape.strokeExpression(allocator, .{
        .enabled = false,
        .color = "#abcdef",
        .width = 3,
        .style = .solid,
    });
    defer allocator.free(stroke);
    try std.testing.expectEqualStrings("solid_fill(c\"#123456\", 0.45)", fill);
    try std.testing.expectEqualStrings("no_stroke()", stroke);

    const dotted = try shape.strokeExpression(allocator, .{
        .enabled = true,
        .color = "#abcdef",
        .width = 3,
        .style = .dotted,
    });
    defer allocator.free(dotted);
    try std.testing.expectEqualStrings("dotted_stroke(c\"#abcdef\", 3)", dotted);
}

test "absolute position preserves regular constraints and appends updates" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "absolute/page.ss");
    defer allocator.free(source);
    var result = (try edit.absolutePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "item",
        120,
        140,
        &.{},
        null,
    )).?;
    defer result.deinit(allocator);

    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "absolute/page.ss", updated);
}

test "relative position keeps relation anchors and changes offsets" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/numeric.ss");
    defer allocator.free(source);
    const first_end = std.mem.indexOfScalar(u8, source, '\n').?;
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{
        .{
            .action = .{ .replace = relationSource(source[0..first_end], "item.center_x", "guide.right", "+ 12") },
            .target = "item",
            .target_anchor = "center_x",
            .source = "guide",
            .source_anchor = "right",
            .evaluated_offset = 12,
            .delta = 20,
        },
        .{
            .action = .{ .replace = relationSource(source, "item.bottom", "page.bottom", "+ 30") },
            .target = "item",
            .target_anchor = "bottom",
            .source = "page",
            .source_anchor = "bottom",
            .evaluated_offset = 30,
            .delta = -10,
        },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/numeric.ss", updated);
}

test "relative position accepts compact constraint spacing" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/compact.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .replace = relationSource(source, "item.center_x", "guide.right", "+12") },
        .target = "item",
        .target_anchor = "center_x",
        .source = "guide",
        .source_anchor = "right",
        .evaluated_offset = 12,
        .delta = 20,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/compact.ss", updated);
}

test "relative position keeps reference pins before multiline local updates" {
    try checkReferencePins(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkReferencePins, .{});
}

fn checkReferencePins(allocator: std.mem.Allocator) !void {
    const source =
        \\page Example
        \\  let pair = place!(text("Guide") |=| text("Item"))
        \\  let item = first(select<Text>(pair))
        \\  ;; Preserve the local relation.
        \\  ~!~ item.left ==
        \\    pair.center_x + 16 ;; Keep this comment.
        \\end
        \\
    ;
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{
        .{
            .action = .{ .append_update = null },
            .target = "pair",
            .target_anchor = "left",
            .source = "page",
            .source_anchor = "left",
            .evaluated_offset = 96,
            .delta = 0,
            .insertion_before = std.mem.indexOf(u8, source, "~!~").?,
        },
        .{
            .action = .{ .replace = relationSource(source, "item.left", "pair.center_x", "+ 16") },
            .target = "item",
            .target_anchor = "left",
            .source = "pair",
            .source_anchor = "center_x",
            .evaluated_offset = 16,
            .delta = 25,
        },
        .{
            .action = .{ .append_update = null },
            .target = "item",
            .target_anchor = "top",
            .source = "page",
            .source_anchor = "top",
            .evaluated_offset = -100,
            .delta = -20,
        },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let pair = place!(text("Guide") |=| text("Item"))
        \\  let item = first(select<Text>(pair))
        \\  ;; Preserve the local relation.
        \\  ~!~ pair.left == page.left + 96
        \\  ~!~ item.left ==
        \\    pair.center_x + 41 ;; Keep this comment.
        \\  ~!~ item.top == page.top - 120
        \\end
        \\
    , updated);
}

test "relative position rejects reference insertion inside a statement" {
    const source = "page Example\n  text!(\"Item\")\nend\n";
    for ([_]usize{ source.len, std.mem.indexOf(u8, source, "Item").? }) |before| {
        try std.testing.expectError(error.InvalidConstraintOrigin, edit.relativePosition(
            std.testing.allocator,
            source,
            .{ .start = 0, .end = source.len },
            &.{.{
                .action = .{ .append_update = null },
                .target = "item",
                .target_anchor = "left",
                .source = "page",
                .source_anchor = "left",
                .evaluated_offset = 96,
                .delta = 0,
                .insertion_before = before,
            }},
        ));
    }
}

test "relative position accepts spaces around endpoint separators" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/spaced.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .replace = relationSource(source, "item . center_x", "guide . right", "+ 12") },
        .target = "item",
        .target_anchor = "center_x",
        .source = "guide",
        .source_anchor = "right",
        .evaluated_offset = 12,
        .delta = 20,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/spaced.ss", updated);
}

test "relative position matches nested object paths with separator spacing" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/nested.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .replace = relationSource(source, "parts . root . center_x", "guides . primary . right", "+ 12") },
        .target = "parts.root",
        .target_anchor = "center_x",
        .source = "guides.primary",
        .source_anchor = "right",
        .evaluated_offset = 12,
        .delta = 20,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/nested.ss", updated);
}

test "relative position rejects an invalid compiler source span" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/invalid.ss");
    defer allocator.free(source);
    try std.testing.expectError(error.InvalidConstraintOrigin, edit.relativePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        &.{.{
            .action = .{ .replace = .{
                .target = .{ .start = 2, .end = 17 },
                .source = .{ .start = 21, .end = 30 },
                .offset = .{ .start = source.len, .end = source.len + 1 },
            } },
            .target = "partsroot",
            .target_anchor = "left",
            .source = "page",
            .source_anchor = "left",
            .evaluated_offset = 12,
            .delta = 20,
        }},
    ));
}

test "relative position preserves the constraint update marker" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/update.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .replace = relationSource(source, "item.left", "page.left", "+ 12") },
        .target = "item",
        .target_anchor = "left",
        .source = "page",
        .source_anchor = "left",
        .evaluated_offset = 12,
        .delta = 36,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/update.ss", updated);
}

test "relative position preserves symbolic offsets and line suffixes" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/symbolic.ss");
    defer allocator.free(source);
    const first_end = std.mem.indexOfScalar(u8, source, '\n').?;
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{
        .{
            .action = .{ .replace = relationSource(source[0..first_end], "item.center_x", "guide.right", "+ horizontal_gap") },
            .target = "item",
            .target_anchor = "center_x",
            .source = "guide",
            .source_anchor = "right",
            .evaluated_offset = 20,
            .delta = 35,
        },
        .{
            .action = .{ .replace = relationSource(source, "item.bottom", "guide.top", "- vertical_gap") },
            .target = "item",
            .target_anchor = "bottom",
            .source = "guide",
            .source_anchor = "top",
            .evaluated_offset = -30,
            .delta = -25,
        },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/symbolic.ss", updated);
}

test "relative position appends caller updates for inherited relations" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/inherited.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{
        .{
            .action = .{ .append_update = null },
            .target = "item",
            .target_anchor = "left",
            .source = "page",
            .source_anchor = "left",
            .evaluated_offset = 72,
            .delta = 28,
        },
        .{
            .action = .{ .append_update = null },
            .target = "item",
            .target_anchor = "top",
            .source = "page",
            .source_anchor = "top",
            .evaluated_offset = -96,
            .delta = -24,
        },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/inherited.ss", updated);
}

test "relative position preserves a local symbolic relation when appending an update" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/local.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .append_update = relationSource(source, "item.left", "page.left", "+ horizontal_gap") },
        .target = "item",
        .target_anchor = "left",
        .source = "page",
        .source_anchor = "left",
        .evaluated_offset = 72,
        .delta = 28,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/local.ss", updated);
}

test "relative position rejects a stale offset span before replacing it" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/numeric-single.ss");
    defer allocator.free(source);
    try std.testing.expectError(error.InvalidConstraintOrigin, edit.relativePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        &.{.{
            .action = .{ .replace = .{
                .target = .{ .start = 2, .end = 11 },
                .source = .{ .start = 15, .end = 24 },
                .offset = .{ .start = source.len + 1, .end = source.len + 3 },
            } },
            .target = "item",
            .target_anchor = "left",
            .source = "guide",
            .source_anchor = "right",
            .evaluated_offset = 12,
            .delta = 20,
        }},
    ));
}

test "relative position rejects a stale local offset before appending an update" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/local-numeric.ss");
    defer allocator.free(source);
    const relation_start = std.mem.indexOf(u8, source, "~ item.left").?;
    const relation_end = relation_start + std.mem.indexOfScalar(u8, source[relation_start..], '\n').?;
    try std.testing.expectError(error.InvalidConstraintOrigin, edit.relativePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        &.{.{
            .action = .{ .append_update = .{
                .target = .{ .start = relation_start + 2, .end = relation_start + 11 },
                .source = .{ .start = relation_start + 15, .end = relation_start + 24 },
                .offset = .{ .start = relation_end + 1, .end = relation_end + 3 },
            } },
            .target = "item",
            .target_anchor = "left",
            .source = "guide",
            .source_anchor = "right",
            .evaluated_offset = 12,
            .delta = 20,
        }},
    ));
}

test "relative position does not emit numeric terms that round to zero" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/symbolic-single.ss");
    defer allocator.free(source);
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{.{
        .action = .{ .replace = relationSource(source, "item.left", "page.left", "+ horizontal_gap") },
        .target = "item",
        .target_anchor = "left",
        .source = "page",
        .source_anchor = "left",
        .evaluated_offset = 72,
        .delta = 0.001,
    }})).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/symbolic-single.ss", updated);
}

test "relative position emits positive and negative terms above the rounding threshold" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "relative/threshold.ss");
    defer allocator.free(source);
    const first_end = std.mem.indexOfScalar(u8, source, '\n').?;
    var result = (try edit.relativePosition(allocator, source, .{ .start = 0, .end = source.len }, &.{
        .{
            .action = .{ .replace = relationSource(source[0..first_end], "item.left", "page.left", "+ horizontal_gap") },
            .target = "item",
            .target_anchor = "left",
            .source = "page",
            .source_anchor = "left",
            .evaluated_offset = 72,
            .delta = 0.006,
        },
        .{
            .action = .{ .replace = relationSource(source, "item.top", "page.top", "+ vertical_gap") },
            .target = "item",
            .target_anchor = "top",
            .source = "page",
            .source_anchor = "top",
            .evaluated_offset = -96,
            .delta = -0.006,
        },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "relative/threshold.ss", updated);
}

test "absolute position updates existing override without removing regular constraints" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "absolute/update.ss");
    defer allocator.free(source);
    var result = (try edit.absolutePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "item",
        120,
        140,
        &.{existingUpdate(source, "item.right", "page.right", "- 40", true)},
        null,
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "absolute/update.ss", updated);
}

test "absolute position preserves multiline trivia around an existing update" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "absolute/multiline.ss");
    defer allocator.free(source);
    var result = (try edit.absolutePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "item",
        120,
        140,
        &.{existingUpdate(source, "item.left", "page.left", "+ 40", true)},
        null,
    )).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "absolute/multiline.ss", updated);
}

test "absolute position binds an unbound component call" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "binding/quoted.ss");
    defer allocator.free(source);
    const statement_start = std.mem.indexOf(u8, source, "heading!").?;
    const statement_end = statement_start + std.mem.indexOfScalar(u8, source[statement_start..], '\n').?;
    var result = (try edit.absolutePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "head_item",
        120,
        140,
        &.{},
        .{ .statement = .{ .start = statement_start, .end = statement_end } },
    )).?;
    defer result.deinit(allocator);

    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "binding/quoted.ss", updated);
}

test "absolute position converts line text before binding it" {
    const allocator = std.testing.allocator;
    const source = try readFixture(allocator, "binding/line.ss");
    defer allocator.free(source);
    const statement_start = std.mem.indexOf(u8, source, "heading!").?;
    const statement_end = statement_start + std.mem.indexOfScalar(u8, source[statement_start..], '\n').?;
    var result = (try edit.absolutePosition(
        allocator,
        source,
        .{ .start = 0, .end = source.len },
        "head_item",
        120,
        140,
        &.{},
        .{
            .statement = .{ .start = statement_start, .end = statement_end },
            .line_text = .{
                .callee = .{ .start = statement_start, .end = statement_start + "heading!".len },
                .text = .{ .start = statement_start + "heading! ".len, .end = statement_end },
            },
        },
    )).?;
    defer result.deinit(allocator);

    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try expectFixtureOutput(allocator, "binding/line.ss", updated);
}

test "binding an anonymous composition preserves its complete expression" {
    const allocator = std.testing.allocator;
    const source = "page Example\n  (text!(\"Alpha\") || text!(\"Beta\")) // text!(\"Gamma\")\nend\n";
    const start = std.mem.indexOf(u8, source, "(text!").?;
    const end = std.mem.indexOfPos(u8, source, start, "\n").?;
    var result = (try edit.absolutePosition(allocator, source, .{ .start = 0, .end = source.len }, "group_item", 120, 140, &.{}, .{
        .statement = .{ .start = start, .end = end },
    })).?;
    defer result.deinit(allocator);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "let group_item = (text!(\"Alpha\") || text!(\"Beta\")) // text!(\"Gamma\")") != null);
}

test "a held width joins the lines a move adds" {
    const allocator = std.testing.allocator;
    const source = "page Example\n  let item = text!(\"Body\")\nend\n";
    const page = edit.ByteSpan{ .start = 0, .end = source.len };
    var result = (try edit.absolutePosition(allocator, source, page, "item", 120, 140, &.{}, null)).?;
    defer result.deinit(allocator);
    try std.testing.expect(try edit.holdWidth(allocator, source, page, "item", 1088, &result));
    try std.testing.expectEqual(1, result.edits.len);
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let item = text!("Body")
        \\  ~!~ item.left == page.left + 120
        \\  ~!~ item.top == page.top - 140
        \\  ~!~ item.width == 1088
        \\end
        \\
    , updated);
}

test "a held width adds its own line to a move that only replaces offsets" {
    const allocator = std.testing.allocator;
    const source = "page Example\n  let item = text!(\"Body\")\n  ~!~ item.left == page.left + 40\n  ~!~ item.top == page.top - 80\nend\n";
    const page = edit.ByteSpan{ .start = 0, .end = source.len };
    var result = (try edit.absolutePosition(allocator, source, page, "item", 120, 140, &.{
        existingUpdate(source, "item.left", "page.left", "+ 40", true),
        existingUpdate(source, "item.top", "page.top", "- 80", false),
    }, null)).?;
    defer result.deinit(allocator);
    try std.testing.expect(try edit.holdWidth(allocator, source, page, "item", 410.5, &result));
    const updated = try edit.applyEdits(allocator, source, result.edits);
    defer allocator.free(updated);
    try std.testing.expectEqualStrings(
        \\page Example
        \\  let item = text!("Body")
        \\  ~!~ item.left == page.left + 120
        \\  ~!~ item.top == page.top - 140
        \\  ~!~ item.width == 410.5
        \\end
        \\
    , updated);
}
