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
