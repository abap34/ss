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

    try testing.expect(registry.lookupSyntaxCall("not") == null);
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
    try testing.expect(group.effects.usableInDisplay());
    try testing.expectEqual(Type.Kind.group, registry.primitiveResultType(group).?.kind);
    try testing.expectEqual(@as(usize, 1), group.min_arity);
    try testing.expectEqual(@as(usize, 0), registry.lookupSyntaxCall("group").?.min_arity);
    const place = registry.lookupPrimitiveCall("place_on!").?;
    try testing.expectEqual(registry.PrimitiveResultPolicy.placement, place.result_policy);
    try testing.expect(registry.primitiveResultType(place) == null);
}

test "language registry spec: primitive effects are declared and derive display purity" {
    for ([_][]const u8{ "place_on!", "group!", "new_page", "readlines", "report_error", "report_warning" }) |name| {
        try testing.expect(!registry.lookupPrimitiveCall(name).?.effects.usableInDisplay());
    }
    try testing.expect(!registry.lookupSyntaxCall("draw_when!").?.effects.usableInDisplay());
    for ([_][]const u8{ "pagectx", "docctx", "select", "pages", "page_index", "selection", "foreach", "first" }) |name| {
        try testing.expect(registry.lookupPrimitiveCall(name).?.effects.usableInDisplay());
    }
    const current = registry.lookupPrimitiveCall("pagectx").?.effects;
    try testing.expect(current.requires_current_page and current.reads_caller_scope);
    try testing.expect(registry.lookupSyntaxCall("page").?.effects.requires_current_page);
    try testing.expectEqual(registry.PageRead.members, registry.lookupPrimitiveCall("pages").?.effects.reads_pages);
    try testing.expectEqual(registry.PageRead.order, registry.lookupPrimitiveCall("previous_page").?.effects.reads_pages);
    try testing.expect(registry.lookupPrimitiveCall("select").?.effects.reads_placements);
    // Settings are written by assignment through a Scope, not by a primitive.
    try testing.expect(registry.lookupPrimitiveCall("define_theme!") == null);
    const scope = registry.lookupPrimitiveCall("current_scope").?;
    try testing.expect(scope.effects.reads_caller_scope and !scope.effects.requires_current_page and scope.effects.usableInDisplay());
    try testing.expectEqual(Type.Kind.scope, registry.primitiveResultType(scope).?.kind);
    try testing.expectEqual(registry.Placement.register, registry.lookupPrimitiveCall("place_on!").?.effects.placement);
    try testing.expectEqual(registry.Placement.adopt, registry.lookupPrimitiveCall("group!").?.effects.placement);
    try testing.expect(!registry.lookupPrimitiveCall("group").?.effects.placesObjects());
}

test "language registry spec: a primitive name ends in '!' exactly when it places objects" {
    for (registry.primitiveDescriptors()) |descriptor| {
        try testing.expectEqual(descriptor.effects.placesObjects(), std.mem.endsWith(u8, descriptor.name, "!"));
    }
    try testing.expect(registry.lookupSyntaxCall("draw_when!").?.effects.placesObjects());
}
