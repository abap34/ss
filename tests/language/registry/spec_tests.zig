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

    const foreach_indexed = registry.lookupPrimitiveCall("foreach_indexed").?;
    try testing.expect(foreach_indexed.callback != null);
    try testing.expectEqual(@as(usize, 1), foreach_indexed.callback.?.function_arg_index);
    try testing.expectEqual(@as(usize, 2), foreach_indexed.callback.?.supplied_arg_count);
    try testing.expectEqual(registry.PrimitiveResultPolicy.first_arg, foreach_indexed.result_policy);

    const filter = registry.lookupPrimitiveCall("filter").?;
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
    for ([_][]const u8{ "place_on!", "enclose!", "new_page", "read_text", "report_error", "report_warning" }) |name| {
        try testing.expect(!registry.lookupPrimitiveCall(name).?.effects.usableInDisplay());
    }
    try testing.expect(!registry.lookupSyntaxCall("draw_when!").?.effects.usableInDisplay());
    for ([_][]const u8{ "current_page", "current_document", "select", "pages", "page_index", "selection", "foreach", "first" }) |name| {
        try testing.expect(registry.lookupPrimitiveCall(name).?.effects.usableInDisplay());
    }
    const current = registry.lookupPrimitiveCall("current_page").?.effects;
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
    try testing.expectEqual(registry.Placement.adopt, registry.lookupPrimitiveCall("enclose!").?.effects.placement);
    try testing.expect(!registry.lookupPrimitiveCall("group").?.effects.placesObjects());
}

test "language registry spec: a primitive name ends in '!' exactly when it places objects" {
    for (registry.primitiveDescriptors()) |descriptor| {
        try testing.expectEqual(descriptor.effects.placesObjects(), std.mem.endsWith(u8, descriptor.name, "!"));
    }
    try testing.expect(registry.lookupSyntaxCall("draw_when!").?.effects.placesObjects());
}

test "language registry spec: kernel operations have one public name each" {
    for ([_][]const u8{ "pagectx", "docctx", "str", "str_contains", "str_before", "str_after", "readlines", "selection_filter", "foreach_enumerate", "selection_empty", "selection_count", "group!", "anchor", "page_anchor", "constrain_on!" }) |name| {
        try testing.expect(registry.lookupPrimitiveCall(name) == null);
    }
    for ([_][]const u8{ "current_page", "current_document", "to_string", "contains", "before", "after", "read_text", "filter", "foreach_indexed", "is_empty", "count", "enclose!" }) |name| {
        try testing.expect(registry.lookupPrimitiveCall(name) != null);
    }
}

test "language registry spec: document primitives read the document from context" {
    const page_count = registry.lookupPrimitiveCall("page_count").?;
    try testing.expectEqual(@as(usize, 0), page_count.max_arity);
    try testing.expectEqual(registry.PageRead.order, page_count.effects.reads_pages);
    const new_page = registry.lookupPrimitiveCall("new_page").?;
    try testing.expectEqual(@as(usize, 1), new_page.max_arity);
    try testing.expectEqualStrings("title", new_page.arg_names[0]);
    try testing.expect(new_page.effects.creates_page);
    for ([_][]const u8{ "report_error", "report_warning" }) |name| {
        try testing.expectEqual(Type.Kind.void, registry.primitiveResultType(registry.lookupPrimitiveCall(name).?).?.kind);
    }
}

test "language registry spec: selection primitives name their parameters after the public API" {
    const Expected = struct { name: []const u8, parameters: []const []const u8 };
    for ([_]Expected{
        .{ .name = "filter", .parameters = &.{ "items", "predicate" } },
        .{ .name = "foreach", .parameters = &.{ "items", "action" } },
        .{ .name = "foreach_indexed", .parameters = &.{ "items", "action" } },
        .{ .name = "fold", .parameters = &.{ "items", "initial", "step" } },
        .{ .name = "join", .parameters = &.{ "items", "separator", "format" } },
        .{ .name = "count", .parameters = &.{"items"} },
        .{ .name = "is_empty", .parameters = &.{"items"} },
        .{ .name = "replace", .parameters = &.{ "text", "pattern", "replacement" } },
        .{ .name = "contains", .parameters = &.{ "text", "part" } },
        .{ .name = "before", .parameters = &.{ "text", "separator" } },
        .{ .name = "after", .parameters = &.{ "text", "separator" } },
    }) |expected| {
        const descriptor = registry.lookupPrimitiveCall(expected.name).?;
        try testing.expectEqual(expected.parameters.len, descriptor.arg_names.len);
        for (expected.parameters, descriptor.arg_names) |want, have| try testing.expectEqualStrings(want, have);
    }
}
