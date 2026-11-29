const std = @import("std");
const allocation_testing = @import("allocation_testing");
const generated = @import("editor_edit").generated;
const testing = std.testing;

test "generated numeric offsets preserve omitted values whitespace signs and exponents" {
    const cases = [_]struct { source: []const u8, value: f64 }{
        .{ .source = "", .value = 0 },
        .{ .source = " \t\r\n", .value = 0 },
        .{ .source = "12.5", .value = 12.5 },
        .{ .source = "+ 12.5", .value = 12.5 },
        .{ .source = " \t- \t3.25\r\n", .value = -3.25 },
        .{ .source = "1e-3", .value = 0.001 },
        .{ .source = "- 2E3", .value = -2000 },
    };
    for (cases) |case| try testing.expectEqual(case.value, generated.parseNumericOffset(case.source).?);
    for ([_][]const u8{ "+", "-", "+ \t", "value", "1 + 2", "12px" }) |invalid| {
        try testing.expectEqual(@as(?f64, null), generated.parseNumericOffset(invalid));
    }
}

test "generated numeric offsets leave finite range checks to their callers" {
    try testing.expect(std.math.isNan(generated.parseNumericOffset("nan").?));
    try testing.expectEqual(std.math.inf(f64), generated.parseNumericOffset("inf").?);
    try testing.expectEqual(-std.math.inf(f64), generated.parseNumericOffset("- inf").?);
}

fn replacement(start: usize, end: usize) generated.Replacement {
    return .{
        .index = 0,
        .expected = .{ .target_node = 2, .target_anchor = .left, .source = .{ .page = .left }, .offset = 10, .origin = .{ .label = "generated origin" } },
        .offset_span = .{ .start = start, .end = end },
        .new_length = end - start,
        .literal_scale = 1,
        .new_offset = 20,
    };
}

fn editWith(replacements: []const generated.Replacement) generated.Edit {
    return .{
        .path = "example.ss",
        .base_source = "x=10; y=30;",
        .source = "x=20; y=40;",
        .base_generation = 3,
        .base_snapshot_id = "snapshot-3",
        .node_id = 2,
        .page_id = 1,
        .mode = .absolute,
        .replacements = replacements,
    };
}

test "generated edits reject changes outside distinct numeric spans" {
    var edits = editWith(&.{ replacement(2, 4), replacement(8, 10) });
    try testing.expect(edits.onlyChangesOffsets());
    edits.replacements = &.{ replacement(8, 10), replacement(2, 4) };
    try testing.expect(edits.onlyChangesOffsets());
    for ([_][]const generated.Replacement{
        &.{replacement(2, 4)},
        &.{ replacement(2, 4), replacement(2, 4) },
        &.{ replacement(2, 9), replacement(8, 10) },
        &.{ replacement(2, 2), replacement(8, 10) },
        &.{ replacement(2, 4), replacement(8, 12) },
        &.{ replacement(2, 4), replacement(12, 14) },
    }) |invalid| {
        edits.replacements = invalid;
        try testing.expect(!edits.onlyChangesOffsets());
    }
    edits = editWith(&.{ replacement(2, 4), replacement(8, 10) });
    edits.source = "z=20; y=40;";
    try testing.expect(!edits.onlyChangesOffsets());
    edits.source = "x=10; y=40;";
    try testing.expect(!edits.onlyChangesOffsets());
    edits.source = "x=2\n; y=40;";
    try testing.expect(!edits.onlyChangesOffsets());
    edits.source = "x=200; y=40;";
    try testing.expect(!edits.onlyChangesOffsets());
}

fn cloneAndRelease(allocator: std.mem.Allocator) !void {
    const edits = editWith(&.{ replacement(2, 4), replacement(8, 10) });
    var cloned = try edits.clone(allocator);
    defer cloned.deinit(allocator);
    try testing.expect(cloned.onlyChangesOffsets());
    try testing.expectEqualStrings(edits.path, cloned.path);
    try testing.expectEqualStrings(edits.base_source, cloned.base_source);
    try testing.expectEqualStrings(edits.source, cloned.source);
    try testing.expectEqualStrings(edits.base_snapshot_id, cloned.base_snapshot_id);
    try testing.expect(cloned.path.ptr != edits.path.ptr);
    try testing.expect(cloned.base_source.ptr != edits.base_source.ptr);
    try testing.expect(cloned.source.ptr != edits.source.ptr);
    try testing.expect(cloned.base_snapshot_id.ptr != edits.base_snapshot_id.ptr);
    try testing.expect(cloned.replacements.ptr != edits.replacements.ptr);
    for (cloned.replacements, edits.replacements) |owned, borrowed| {
        try testing.expectEqualStrings(borrowed.expected.origin.?.label.?, owned.expected.origin.?.label.?);
        try testing.expect(borrowed.expected.origin.?.label.?.ptr != owned.expected.origin.?.label.?.ptr);
    }
}

test "generated edit copies retain all borrowed inputs and release partial allocations" {
    try cloneAndRelease(testing.allocator);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, cloneAndRelease, .{});
}

test "generated edits map growing shrinking and omitted offsets in either order" {
    var first = replacement(2, 4);
    first.new_length = 3;
    var second = replacement(8, 10);
    second.new_length = 1;
    var edit = editWith(&.{ second, first });
    edit.source = "x=200; y=4;";
    try testing.expect(edit.onlyChangesOffsets());
    try testing.expectEqual(@as(usize, 5), edit.mapOffset(4));
    try testing.expectEqual(@as(usize, 9), edit.mapOffset(8));
    try testing.expectEqual(@as(usize, 10), edit.mapOffset(10));
    try testing.expectEqualStrings("200", edit.source[edit.replacementSpan(first).start..edit.replacementSpan(first).end]);
    try testing.expectEqualStrings("4", edit.source[edit.replacementSpan(second).start..edit.replacementSpan(second).end]);
    first.new_length = 0;
    edit.replacements = &.{ first, second };
    edit.source = "x=; y=4;";
    try testing.expect(edit.onlyChangesOffsets());
    first.offset_span.end = first.offset_span.start;
    first.new_length = 3;
    edit.base_source = "x=; y=30;";
    second.offset_span = .{ .start = 6, .end = 8 };
    edit.replacements = &.{ first, second };
    edit.source = "x=200; y=4;";
    try testing.expect(edit.onlyChangesOffsets());
}
