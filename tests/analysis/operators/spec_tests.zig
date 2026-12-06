const std = @import("std");
const compiler = @import("compiler");
const core = compiler.core;
const Type = compiler.language.Type;
const operators = compiler.language.types.operators;
const testing = std.testing;

fn implementation(operator: operators.Operator, operands: []const Type) ?operators.Implementation {
    return switch (operators.resolve(operator, operands)) {
        .overload => |overload| overload.implementation,
        else => null,
    };
}

test "operator overloads: geometry, relations and selections resolve by operand types" {
    try testing.expectEqual(operators.Implementation.number_add, implementation(.add, &.{ Type.number, Type.number }).?);
    try testing.expectEqual(operators.Implementation.anchor_add_number, implementation(.add, &.{ Type.anchor, Type.number }).?);
    try testing.expectEqual(operators.Implementation.number_add_anchor, implementation(.add, &.{ Type.number, Type.anchor }).?);
    try testing.expectEqual(operators.Implementation.anchor_sub_number, implementation(.sub, &.{ Type.anchor, Type.number }).?);
    try testing.expect(implementation(.sub, &.{ Type.number, Type.anchor }) == null);
    try testing.expectEqual(operators.Implementation.number_mul_dimension, implementation(.mul, &.{ Type.number, Type.dimension }).?);
    try testing.expectEqual(operators.Implementation.dimension_div_number, implementation(.div, &.{ Type.dimension, Type.number }).?);
    try testing.expect(implementation(.div, &.{ Type.number, Type.dimension }) == null);
    try testing.expectEqual(operators.Implementation.equal, implementation(.eq, &.{ Type.number, Type.number }).?);
    try testing.expectEqual(operators.Implementation.position_relation, implementation(.eq, &.{ Type.anchor, Type.anchor }).?);
    try testing.expectEqual(operators.Implementation.extent_relation, implementation(.eq, &.{ Type.dimension, Type.number }).?);
    try testing.expectEqual(operators.Implementation.string_concat, implementation(.concat, &.{ Type.string, Type.string }).?);
    try testing.expect(implementation(.add, &.{ Type.string, Type.string }) == null);

    const relation = operators.resolve(.eq, &.{ Type.anchor, Type.anchor }).overload;
    try testing.expect(Type.eql(Type.constraints, operators.resultType(relation, &.{ Type.anchor, Type.anchor })));
    try testing.expect(operators.resolve(.eq, &.{ Type.anchor, Type.number }) == .rejected);
    try testing.expect(operators.resolve(.eq, &.{ Type.number, Type.dimension }) == .rejected);

    const pages = Type.selection(.page);
    const text = Type{ .kind = .selection, .arguments = &.{Type{ .kind = .placed, .arguments = &.{Type.recordType("Text").inModule(1)} }} };
    const image = Type{ .kind = .selection, .arguments = &.{Type{ .kind = .placed, .arguments = &.{Type.recordType("Image").inModule(1)} }} };
    for ([_]operators.Operator{ .selection_union, .selection_intersection, .sub }) |operator| {
        const overload = operators.resolve(operator, &.{ text, text }).overload;
        try testing.expect(Type.eql(text, operators.resultType(overload, &.{ text, text })));
        try testing.expect(operators.resolve(operator, &.{ pages, pages }) == .overload);
        try testing.expect(operators.resolve(operator, &.{ text, image }) == .mismatched_elements);
        try testing.expect(operators.resolve(operator, &.{ pages, text }) == .mismatched_elements);
    }
    try testing.expectEqual(operators.Implementation.selection_difference, implementation(.sub, &.{ pages, pages }).?);
}

test "operator overloads: uniform results and operand expectations come from the table" {
    try testing.expect(Type.eql(Type.boolean, operators.uniformResult(.ne).?));
    try testing.expect(Type.eql(Type.string, operators.uniformResult(.concat).?));
    try testing.expect(operators.uniformResult(.add) == null);
    try testing.expect(operators.uniformResult(.eq) == null);
    try testing.expect(Type.eql(Type.number, operators.operandExpectation(.lt, 1).?));
    try testing.expect(Type.eql(Type.boolean, operators.operandExpectation(.not, 0).?));
    try testing.expect(operators.operandExpectation(.add, 0) == null);
    try testing.expectEqual(operators.Operator.eq, operators.lookup("eq").?);
    try testing.expect(operators.lookup("num_eq") == null);
}

fn document(text: []const u8) !core.DocumentState {
    const allocator = testing.allocator;
    var source = try allocator.dupe(u8, text);
    defer allocator.free(source);
    var syntax = try compiler.syntax.parseWithSourceName(allocator, source, "operators-spec.ss");
    defer syntax.deinit(allocator);
    var index = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    defer index.deinit();
    return compiler.analysis.buildDocumentState(allocator, "operators-spec.ss", ".", &source, &syntax, &index);
}

fn countRecorded(state: *const core.DocumentState, wanted: operators.Implementation) usize {
    var count: usize = 0;
    var values = state.operator_overloads.valueIterator();
    while (values.next()) |value| count += @intFromBool(value.* == wanted);
    return count;
}

test "operator overloads: checking records one implementation per operator use" {
    var state = try document(
        \\fn shift(value: Number) -> Number = value + 2
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  ~ b.left == a.right + shift(1)
        \\  ~ b.width == a.width * 2
        \\  let label = "n=" ++ to_string(-shift(3))
        \\end
    );
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &state, .evaluation)).?;
    defer graph.deinit();
    // The standard library contributes its own operator uses as well.
    for ([_]operators.Implementation{ .number_add, .anchor_add_number, .position_relation, .dimension_mul_number, .extent_relation, .string_concat, .number_neg }) |wanted| {
        try testing.expect(countRecorded(&state, wanted) >= 1);
    }
    try testing.expectEqual(@as(usize, 0), countRecorded(&state, .number_add_anchor));
    try compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io });
    try testing.expectEqual(@as(usize, 2), state.constraints.active.items.len);
}

test "resolved references: evaluation uses the declarations the checker recorded" {
    var state = try document(
        \\const offset: Number = 3
        \\fn shift(value: Number) -> Number = value + offset
        \\page main
        \\  let label = text!(to_string(shift(1)))
        \\end
    );
    defer state.deinit();
    var graph = (try compiler.analysis.analyzeDocumentStateWithMode(testing.allocator, &state, .evaluation)).?;
    defer graph.deinit();
    var shift_call: ?u64 = null;
    var constants: usize = 0;
    var iterator = state.resolved_references.iterator();
    while (iterator.next()) |entry| switch (entry.value_ptr.*) {
        .function => |key| if (std.mem.eql(u8, key.name, "shift")) {
            shift_call = entry.key_ptr.*;
        },
        .constant => |key| constants += @intFromBool(std.mem.eql(u8, key.name, "offset")),
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), constants);
    // Without the recorded reference, evaluation does not resolve the name again.
    _ = state.resolved_references.remove(shift_call.?);
    try testing.expectError(error.UnresolvedReference, compiler.lowering.evaluateDocument(&state, &graph, .{ .io = testing.io }));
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

/// Checks and evaluates a document that reports no error.
fn expectEvaluates(text: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch |err| {
        printDiagnostics(&state);
        return err;
    };
    for (state.diagnostics.entries.items) |diagnostic| if (diagnostic.severity == .@"error") {
        printDiagnostics(&state);
        return error.UnexpectedDiagnostic;
    };
}

fn expectReported(text: []const u8, code: []const u8, fragment: []const u8) !void {
    var state = try document(text);
    defer state.deinit();
    analyzeAndEvaluate(&state) catch {};
    for (state.diagnostics.entries.items) |diagnostic| {
        const message = switch (diagnostic.data) {
            .report => |report| report.message,
            .user_report => |report| report.message,
            else => continue,
        };
        if (std.mem.eql(u8, diagnostic.code(), code) and std.mem.indexOf(u8, message, fragment) != null) return;
    }
    std.debug.print("expected {s} containing '{s}'\n", .{ code, fragment });
    printDiagnostics(&state);
    return error.ExpectedDiagnosticMissing;
}

test "logical operators: 'and' and 'or' evaluate the right operand only when needed" {
    try expectEvaluates(
        \\fn fail(message: String) -> Bool
        \\  report_error(message)
        \\  return true
        \\end
        \\page main
        \\  if false and fail("'and' evaluated its right operand")
        \\    report_error("false and x is true")
        \\  end
        \\  if true or fail("'or' evaluated its right operand")
        \\  else
        \\    report_error("true or x is false")
        \\  end
        \\  if not (true and false) and (false or true) and not false
        \\  else
        \\    report_error("logical operators combine incorrectly")
        \\  end
        \\  let ready = page_index(page) == 2
        \\  let shown = ready and fail("a false left operand decides 'and'")
        \\  let hidden = not ready or fail("a true left operand decides 'or'")
        \\end
    );
    try expectReported(
        \\fn fail(message: String) -> Bool
        \\  report_error(message)
        \\  return true
        \\end
        \\page main
        \\  let checked = page_index(page) == 1 and fail("right operand ran")
        \\end
    , "UserReport", "right operand ran");
}

test "logical operators: operands must be Bool" {
    try expectReported("page main\n  let value = 1 and true\nend\n", "TypeMismatch", "Bool");
    try expectReported("page main\n  let value = true or \"yes\"\nend\n", "TypeMismatch", "Bool");
    try expectReported("page main\n  let value = not 1\nend\n", "TypeMismatch", "Bool");
    try testing.expectEqual(operators.Implementation.boolean_and, implementation(.@"and", &.{ Type.boolean, Type.boolean }).?);
    try testing.expectEqual(operators.Implementation.boolean_or, implementation(.@"or", &.{ Type.boolean, Type.boolean }).?);
    try testing.expect(operators.shortCircuits(.boolean_or));
    try testing.expect(!operators.shortCircuits(.boolean_not));
}

test "equality: comparable types resolve by their common present type" {
    const enum_a = Type.enumType("Tone").inModule(1);
    const enum_b = Type.enumType("Mood").inModule(1);
    const text = Type{ .kind = .placed, .arguments = &.{Type.recordType("Text").inModule(1)} };
    const image = Type{ .kind = .placed, .arguments = &.{Type.recordType("Image").inModule(1)} };
    const optional_number = Type{ .kind = .optional, .optional_child = @constCast(&Type.number) };
    const optional_color = Type{ .kind = .optional, .optional_child = @constCast(&Type.color) };
    for ([_][2]Type{
        .{ Type.number, Type.number },
        .{ Type.string, Type.string },
        .{ Type.boolean, Type.boolean },
        .{ enum_a, enum_a },
        .{ Type.page, Type.page },
        .{ Type.document, Type.document },
        .{ text, text },
        .{ optional_number, Type.number },
        .{ Type.none, optional_number },
        .{ Type.none, Type.none },
    }) |pair| {
        try testing.expectEqual(operators.Implementation.equal, implementation(.eq, &pair).?);
        try testing.expectEqual(operators.Implementation.not_equal, implementation(.ne, &pair).?);
    }
    try testing.expectEqual(operators.Implementation.color_equal, implementation(.eq, &.{ Type.color, Type.color }).?);
    try testing.expectEqual(operators.Implementation.color_not_equal, implementation(.ne, &.{ optional_color, Type.none }).?);
    for ([_][2]Type{
        .{ Type.number, Type.string },
        .{ enum_a, enum_b },
        .{ text, image },
        .{ Type.recordType("Box").inModule(1), Type.recordType("Box").inModule(1) },
        .{ Type.selection(.page), Type.selection(.page) },
        .{ Type.path, Type.path },
        .{ Type.color, Type.string },
    }) |pair| {
        try testing.expect(operators.resolve(.eq, &pair) == .none);
        try testing.expect(operators.resolve(.ne, &pair) == .none);
    }
    try testing.expectEqual(operators.Implementation.position_relation, implementation(.eq, &.{ Type.anchor, Type.anchor }).?);
    try testing.expect(operators.resolve(.ne, &.{ Type.anchor, Type.anchor }) == .rejected);
    try testing.expect(operators.resolve(.ne, &.{ Type.dimension, Type.number }) == .rejected);
}

test "equality: values compare by value, spelling-independent color and identity" {
    try expectEvaluates(
        \\enum Tone { soft strong }
        \\fn check(ok: Bool, message: String) -> Void
        \\  if not ok
        \\    report_error(message)
        \\  end
        \\end
        \\fn maybe(value: Number) -> Number? = if_positive(value)
        \\fn if_positive(value: Number) -> Number?
        \\  if value > 0
        \\    return value
        \\  end
        \\  return none
        \\end
        \\page first
        \\  let a = text!("A")
        \\  let b = text!("A")
        \\  check(a == a and a != b, "placements compare by identity")
        \\  check(page == a.page and a.page == b.page, "pages compare by identity")
        \\  check(a.document == current_document(), "documents compare by identity")
        \\  check("x" ++ "y" == "xy" and "x" != "y", "strings compare by value")
        \\  check(true == (1 < 2) and false != true, "booleans compare by value")
        \\  check(c"#ff0000" == c"red" and c"red" != c"blue", "colors compare by color")
        \\  check(Tone.soft == Tone.soft and Tone.soft != Tone.strong, "enum cases compare by case")
        \\  check(maybe(2) == 2 and maybe(-1) == none and maybe(-1) != 0, "optionals compare by presence and value")
        \\  check(none == none, "none equals none")
        \\end
        \\page second
        \\  check(page_index(page) == 2 and page != previous_page(page), "pages are distinct")
        \\end
    );
}

test "equality: incomparable operands and '!=' between anchors are rejected" {
    try expectReported(
        \\type Box { width: Number = 1 }
        \\page main
        \\  let same = Box {} == Box {}
        \\end
    , "TypeMismatch", "records are not comparable");
    try expectReported("page main\n  let same = 1 == \"1\"\nend\n", "TypeMismatch", "'==' cannot compare Number and String");
    try expectReported("page main\n  let same = pages() != pages()\nend\n", "TypeMismatch", "selections are not comparable");
    try expectReported(
        \\page main
        \\  let a = text!("A")
        \\  let b = text!("B")
        \\  let apart = a.left != b.left
        \\end
    , "InvalidConstraint", "'!=' does not form a constraint");
}
