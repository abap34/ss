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
    try testing.expectEqual(operators.Implementation.number_eq, implementation(.eq, &.{ Type.number, Type.number }).?);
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
        \\  let label = "n=" ++ str(-shift(3))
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
        \\  let label = text!(str(shift(1)))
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
