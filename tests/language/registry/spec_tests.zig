const std = @import("std");
const registry = @import("registry");
const Type = @import("language_type").Type;

const testing = std.testing;

test "language registry spec: primitive names are unique" {
    const descriptors = registry.primitiveDescriptors();
    for (descriptors, 0..) |left, left_index| {
        for (descriptors[left_index + 1 ..]) |right| {
            try testing.expect(!std.mem.eql(u8, left.name, right.name));
            try testing.expect(left.op != right.op);
        }
    }
}

test "language registry spec: semantic contracts live on primitive descriptors" {
    const foreach = registry.lookupPrimitiveCall("foreach").?;
    try testing.expect(foreach.callback != null);
    try testing.expectEqual(@as(usize, 1), foreach.callback.?.function_arg_index);
    try testing.expectEqual(@as(usize, 1), foreach.callback.?.supplied_arg_count);
    try testing.expectEqual(registry.PrimitiveResultPolicy.first_arg, foreach.result_policy);

    const foreach_enumerate = registry.lookupPrimitiveCall("foreach_enumerate").?;
    try testing.expect(foreach_enumerate.callback != null);
    try testing.expectEqual(@as(usize, 1), foreach_enumerate.callback.?.function_arg_index);
    try testing.expectEqual(@as(usize, 2), foreach_enumerate.callback.?.supplied_arg_count);
    try testing.expectEqual(registry.PrimitiveResultPolicy.first_arg, foreach_enumerate.result_policy);

    const filter = registry.lookupPrimitiveCall("selection_filter").?;
    try testing.expectEqual(registry.PrimitiveResultPolicy.first_arg, filter.result_policy);
    try testing.expectEqual(@as(usize, 1), filter.callback.?.function_arg_index);
    try testing.expectEqual(@as(usize, 1), filter.callback.?.supplied_arg_count);
    try testing.expect(Type.eql(Type.boolean, filter.callback.?.expected_result_type.?));

    const fold = registry.lookupPrimitiveCall("fold").?;
    try testing.expect(fold.callback != null);
    try testing.expectEqual(@as(usize, 2), fold.callback.?.function_arg_index);
    try testing.expectEqual(@as(usize, 2), fold.callback.?.supplied_arg_count);
    try testing.expect(fold.callback.?.expected_result_type == null);
    try testing.expectEqual(registry.PrimitiveResultPolicy.argument_type, fold.result_policy);
    try testing.expectEqual(@as(usize, 1), fold.result_arg_index);

    const page_index = registry.lookupPrimitiveCall("page_index").?;
    try testing.expect(Type.eql(Type.page, registry.primitiveArgType(page_index, 0).?));

    const logical_not = registry.lookupSyntaxCall("not").?;
    try testing.expect(Type.eql(Type.boolean, registry.primitiveArgType(logical_not, 0).?));
    try testing.expect(Type.eql(Type.boolean, registry.primitiveResultType(logical_not).?));
}

test "language registry spec: page and placement queries are ordinary primitives" {
    const pages = registry.lookupPrimitiveCall("pages").?;
    try testing.expectEqual(@as(usize, 0), pages.max_arity);
    try testing.expect(Type.eql(Type.selection(.page), registry.primitiveResultType(pages).?));

    const singleton = registry.lookupPrimitiveCall("selection").?;
    try testing.expectEqual(registry.PrimitiveResultPolicy.singleton_selection, singleton.result_policy);

    const previous = registry.lookupPrimitiveCall("previous_page").?;
    const previous_type = registry.primitiveResultType(previous).?;
    try testing.expectEqual(Type.Kind.optional, previous_type.kind);
    try testing.expect(Type.eql(Type.page, previous_type.optional_child.?.*));

    const select = registry.lookupPrimitiveCall("select").?;
    try testing.expectEqual(@as(usize, 1), select.max_arity);
    try testing.expectEqual(registry.PrimitiveResultPolicy.typed_search, select.result_policy);
}

test "language registry spec: group and placement primitives declare typed results" {
    const group = registry.lookupPrimitiveCall("group").?;
    try testing.expect(registry.primitiveAllowsDisplayEvaluation(group.op));
    try testing.expectEqual(Type.Kind.group, registry.primitiveResultType(group).?.kind);
    try testing.expectEqual(@as(usize, 1), group.min_arity);
    try testing.expectEqual(@as(usize, 0), registry.lookupSyntaxCall("group").?.min_arity);
    const place = registry.lookupPrimitiveCall("place_on!").?;
    try testing.expectEqual(registry.PrimitiveResultPolicy.placement, place.result_policy);
    try testing.expect(registry.primitiveResultType(place) == null);
}

test "language registry spec: selection algebra preserves only equal element types" {
    const text = Type{ .kind = .placed, .arguments = &.{Type.recordType("Text").inModule(1)} };
    const image = Type{ .kind = .placed, .arguments = &.{Type.recordType("Image").inModule(1)} };
    for ([_]registry.PrimitiveCall{ .selection_union, .selection_intersection, .sub }) |op| {
        try testing.expect(Type.eql(text, registry.selectionAlgebraItem(op, text, text).?));
        try testing.expect(Type.eql(Type.page, registry.selectionAlgebraItem(op, Type.page, Type.page).?));
        try testing.expect(registry.selectionAlgebraItem(op, text, image) == null);
        try testing.expect(registry.selectionAlgebraItem(op, image, text) == null);
        try testing.expect(registry.selectionAlgebraItem(op, Type.page, text) == null);
    }
}
