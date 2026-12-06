const std = @import("std");
const model = @import("model");

const testing = std.testing;
const Constraint = model.Constraint;

fn base() Constraint {
    return .{
        .page_id = 1,
        .target_node = 2,
        .target_anchor = .left,
        .source = .{ .node = .{ .node_id = 3, .anchor = .right } },
        .offset = 12,
        .origin = model.SourceOrigin.at("slide.ss", .{ .start = 10, .end = 20 }),
    };
}

test "identical constraints agree on every field" {
    const a = base();
    try testing.expect(a.identical(a));

    var moved = a;
    moved.origin = model.SourceOrigin.at("slide.ss", .{ .start = 30, .end = 40 });
    try testing.expect(!a.identical(moved));

    var nudged = a;
    nudged.offset += model.ConstraintTolerance / 2;
    try testing.expect(!a.identical(nudged));

    var scoped = a;
    scoped.scope_depth = 1;
    try testing.expect(!a.identical(scoped));

    var paged = a;
    paged.page_id = null;
    try testing.expect(!a.identical(paged));

    var split = a;
    split.group_split = true;
    try testing.expect(!a.identical(split));
}

test "the same relation ignores origins and offsets within the tolerance" {
    const a = base();

    var rewritten = a;
    rewritten.origin = model.SourceOrigin.at("other.ss", .{ .start = 0, .end = 4 });
    rewritten.scope_depth = 2;
    rewritten.from_update = true;
    rewritten.page_id = null;
    try testing.expect(a.sameRelation(rewritten));

    var nudged = a;
    nudged.offset += model.ConstraintTolerance / 2;
    try testing.expect(a.sameRelation(nudged));

    var shifted = a;
    shifted.offset += model.ConstraintTolerance * 2;
    try testing.expect(!a.sameRelation(shifted));

    var other_anchor = a;
    other_anchor.source = .{ .node = .{ .node_id = 3, .anchor = .left } };
    try testing.expect(!a.sameRelation(other_anchor));

    var page_source = a;
    page_source.source = .{ .page = .right };
    try testing.expect(!a.sameRelation(page_source));

    var scaled = a;
    scaled.source_extent_factor = 0.5;
    try testing.expect(!a.sameRelation(scaled));

    var extent = scaled;
    extent.extent_node = 4;
    try testing.expect(!scaled.sameRelation(extent));
}

const Nodes = struct {
    pub fn getNode(_: Nodes, id: model.NodeId) ?model.Node {
        return switch (id) {
            1 => .{ .id = 1, .kind = .page, .name = "Intro" },
            2 => .{ .id = 2, .kind = .object, .name = "title" },
            3 => .{ .id = 3, .kind = .object, .name = "logo" },
            4 => .{ .id = 4, .kind = .object, .name = "row" },
            else => null,
        };
    }
};

fn expectExpression(expected: []const u8, constraint: Constraint) !void {
    const text = try constraint.formatExpression(testing.allocator, Nodes{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "constraint expressions name nodes and print lengths to the reported precision" {
    try expectExpression("title.left = logo.right + 12", base());

    var page_source = base();
    page_source.source = .{ .page = .top };
    page_source.target_anchor = .top;
    page_source.offset = -40.125;
    try expectExpression("title.top = page.top - 40.13", page_source);

    var exact = base();
    exact.offset = model.ConstraintTolerance / 2;
    try expectExpression("title.left = logo.right", exact);

    var page_target = base();
    page_target.target_node = 1;
    try expectExpression("page.left = logo.right + 12", page_target);
}

/// Nodes whose placements carry page-level bindings, as `DocumentState`
/// records them.
const BoundNodes = struct {
    pub fn getNode(_: *const BoundNodes, id: model.NodeId) ?model.Node {
        return (Nodes{}).getNode(id);
    }

    pub fn placementBinding(_: *const BoundNodes, id: model.NodeId) ?[]const u8 {
        return switch (id) {
            1 => "slide",
            2 => "heading",
            4 => "card.row",
            else => null,
        };
    }
};

test "constraint expressions name placements by their page-level binding" {
    const nodes = BoundNodes{};
    var split = base();
    split.source_extent_factor = 0.5;
    split.extent_node = 4;
    const text = try split.formatExpression(testing.allocator, &nodes);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("heading.left = logo.right + 0.5 * card.row.width + 12", text);

    var page_target = base();
    page_target.target_node = 1;
    const page_text = try page_target.formatExpression(testing.allocator, &nodes);
    defer testing.allocator.free(page_text);
    try testing.expectEqualStrings("page.left = logo.right + 12", page_text);
}

test "constraint expressions keep the extent factor of split groups" {
    var split = base();
    split.group_split = true;
    split.source_extent_factor = 0.5;
    split.extent_node = 4;
    split.offset = 0;
    try expectExpression("title.left = logo.right + 0.5 * row.width", split);

    split.target_anchor = .bottom;
    split.source = .{ .node = .{ .node_id = 3, .anchor = .top } };
    split.source_extent_factor = -1;
    split.extent_node = null;
    split.offset = 8;
    try expectExpression("title.bottom = logo.top - 1 * logo.height + 8", split);
}

test "constraint failure messages state the constraint and the values" {
    var failure = model.ConstraintFailure{
        .kind = .conflict,
        .reason = .anchor_value_conflict,
        .page_id = 1,
        .constraint = base(),
        .actual = 10,
        .expected = 20.5,
    };
    const conflict = try failure.formatMessage(testing.allocator, Nodes{});
    defer testing.allocator.free(conflict);
    try testing.expectEqualStrings("`title.left = logo.right + 12` conflicts with an earlier constraint: it requires 20.5, but the value is already 10", conflict);

    failure.kind = .negative_frame_size;
    failure.reason = .negative_frame_size;
    failure.actual = -40;
    failure.expected = 0;
    const negative = try failure.formatMessage(testing.allocator, Nodes{});
    defer testing.allocator.free(negative);
    try testing.expectEqualStrings("`title.left = logo.right + 12` makes the width -40", negative);
}
