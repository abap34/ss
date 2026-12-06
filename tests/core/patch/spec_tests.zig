const std = @import("std");
const core = @import("core");
const Type = @import("language_type").Type;

const testing = std.testing;
const patch = core.patch;
const allocator = testing.allocator;

// type Font { family: String weight: Number }
// type Style { font: Font size: Number }
const style_type = Type.recordType("Style");
const font_type = Type.recordType("Font");
const font: patch.Step = .{ .field = "font", .index = 0 };
const size: patch.Step = .{ .field = "size", .index = 1 };
const family: patch.Step = .{ .field = "family", .index = 0 };
const weight: patch.Step = .{ .field = "weight", .index = 1 };

fn record(ty: Type, names: []const []const u8, values: []const core.Value) !core.Value {
    var value = core.Value{ .record = .init(try ty.clone(allocator)) };
    errdefer value.deinit(allocator);
    for (names, values) |name, item| {
        var owned = try item.clone(allocator);
        errdefer owned.deinit(allocator);
        try value.record.fields.append(allocator, .{ .name = name, .value = owned });
    }
    return value;
}

fn fontValue(name: []const u8, number: f32) !core.Value {
    return record(font_type, &.{ "family", "weight" }, &.{ .{ .string = name }, .{ .number = number } });
}

fn styleValue(name: []const u8, number: f32, points: f32) !core.Value {
    var face = try fontValue(name, number);
    defer face.deinit(allocator);
    return record(style_type, &.{ "font", "size" }, &.{ face, .{ .number = points } });
}

/// A patch of Style from a `with` body's paths, operations and values.
fn literal(paths: []const []const patch.Step, ops: []const patch.Op, values: []const core.Value) !core.Value {
    return patch.literalValue(allocator, .{ .ty = style_type, .paths = paths }, ops, values);
}

fn digest(value: core.Value) u64 {
    var hasher = std.hash.Wyhash.init(0);
    patch.hash(&hasher, value);
    return hasher.final();
}

fn expectStyle(value: core.Value, name: []const u8, number: f32, points: f32) !void {
    const face = value.record.field("font").?.record;
    try testing.expectEqualStrings(name, face.field("family").?.string);
    try testing.expectEqual(number, face.field("weight").?.number);
    try testing.expectEqual(points, value.record.field("size").?.number);
}

test "patch: application updates nested paths and leaves the base unchanged" {
    var base = try styleValue("Sans", 400, 20);
    defer base.deinit(allocator);
    var p = try literal(&.{ &.{ font, weight }, &.{size} }, &.{ .set, .set }, &.{ .{ .number = 700 }, .{ .number = 30 } });
    defer p.deinit(allocator);
    var applied = try patch.apply(allocator, base, p);
    defer applied.deinit(allocator);
    try expectStyle(applied, "Sans", 700, 30);
    try expectStyle(base, "Sans", 400, 20);
    try testing.expect(!patch.isWhole(p));
}

test "patch: a whole value is the patch that replaces every field" {
    var base = try styleValue("Sans", 400, 20);
    defer base.deinit(allocator);
    var whole = try styleValue("Serif", 300, 12);
    defer whole.deinit(allocator);
    try testing.expect(patch.isWhole(whole));
    var applied = try patch.apply(allocator, base, whole);
    defer applied.deinit(allocator);
    try expectStyle(applied, "Serif", 300, 12);
    // `path with R` replaces the field with R.
    var face = try fontValue("Mono", 100);
    defer face.deinit(allocator);
    var p = try literal(&.{&.{font}}, &.{.apply}, &.{face});
    defer p.deinit(allocator);
    var replaced = try patch.apply(allocator, base, p);
    defer replaced.deinit(allocator);
    try expectStyle(replaced, "Mono", 100, 20);
}

test "patch: composition satisfies (e with p) with q = e with compose(p, q)" {
    var base = try styleValue("Sans", 400, 20);
    defer base.deinit(allocator);
    var face = try fontValue("Mono", 100);
    defer face.deinit(allocator);
    var nested = try patch.literalValue(allocator, .{ .ty = font_type, .paths = &.{&.{family}} }, &.{.set}, &.{.{ .string = "Serif" }});
    defer nested.deinit(allocator);
    const cases = [_][2]core.Value{
        .{ try literal(&.{&.{ font, weight }}, &.{.set}, &.{.{ .number = 700 }}), try literal(&.{ &.{font}, &.{size} }, &.{ .apply, .set }, &.{ nested, .{ .number = 12 } }) },
        // A nested patch after a set applies to the value set.
        .{ try literal(&.{&.{font}}, &.{.set}, &.{face}), try literal(&.{&.{ font, weight }}, &.{.set}, &.{.{ .number = 900 }}) },
        // A set after a nested patch replaces it.
        .{ try literal(&.{&.{ font, weight }}, &.{.set}, &.{.{ .number = 700 }}), try literal(&.{&.{font}}, &.{.set}, &.{face}) },
    };
    defer for (cases) |pair| for (pair) |item| {
        var owned = item;
        owned.deinit(allocator);
    };
    for (cases) |pair| {
        var first = try patch.apply(allocator, base, pair[0]);
        defer first.deinit(allocator);
        var sequential = try patch.apply(allocator, first, pair[1]);
        defer sequential.deinit(allocator);
        var composed = try patch.Ops.compose(.{ .gpa = allocator }, pair[0], pair[1]);
        defer composed.deinit(allocator);
        try testing.expect(composed == .patch);
        var at_once = try patch.apply(allocator, base, composed);
        defer at_once.deinit(allocator);
        try testing.expectEqual(digest(sequential), digest(at_once));
    }
    var composed = try patch.Ops.compose(.{ .gpa = allocator }, cases[1][0], cases[1][1]);
    defer composed.deinit(allocator);
    var applied = try patch.apply(allocator, base, composed);
    defer applied.deinit(allocator);
    try expectStyle(applied, "Mono", 900, 20);
}

test "patch: hashes and flattened entries follow declaration order, not source order" {
    var a = try literal(&.{ &.{size}, &.{ font, weight }, &.{ font, family } }, &.{ .set, .set, .set }, &.{ .{ .number = 30 }, .{ .number = 700 }, .{ .string = "Serif" } });
    defer a.deinit(allocator);
    var b = try literal(&.{ &.{ font, family }, &.{size}, &.{ font, weight } }, &.{ .set, .set, .set }, &.{ .{ .string = "Serif" }, .{ .number = 30 }, .{ .number = 700 } });
    defer b.deinit(allocator);
    try testing.expectEqual(digest(a), digest(b));
    var c = try literal(&.{ &.{size}, &.{ font, weight } }, &.{ .set, .set }, &.{ .{ .number = 30 }, .{ .number = 700 } });
    defer c.deinit(allocator);
    try testing.expect(digest(a) != digest(c));

    const entries = try patch.flatten(allocator, a.patch.trie);
    defer patch.freeFlat(allocator, entries);
    try testing.expectEqual(@as(usize, 3), entries.len);
    for (entries, [_][]const u8{ "font.family", "font.weight", "size" }) |entry, path| try testing.expectEqualStrings(path, entry.path);

    // Records hash by field name, so the order fields were written in does not matter.
    var left = try record(font_type, &.{ "family", "weight" }, &.{ .{ .string = "Sans" }, .{ .number = 400 } });
    defer left.deinit(allocator);
    var right = try record(font_type, &.{ "weight", "family" }, &.{ .{ .number = 400 }, .{ .string = "Sans" } });
    defer right.deinit(allocator);
    try testing.expectEqual(digest(left), digest(right));
    // Equal numbers hash equally.
    try testing.expectEqual(digest(.{ .number = 0 }), digest(.{ .number = -0.0 }));
}

test "patch: an empty patch is the identity and composes away" {
    var base = try styleValue("Sans", 400, 20);
    defer base.deinit(allocator);
    var empty = try literal(&.{}, &.{}, &.{});
    defer empty.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), empty.patch.trie.entries.len);
    var applied = try patch.apply(allocator, base, empty);
    defer applied.deinit(allocator);
    try testing.expectEqual(digest(base), digest(applied));
    var p = try literal(&.{&.{size}}, &.{.set}, &.{.{ .number = 30 }});
    defer p.deinit(allocator);
    var composed = try patch.Ops.compose(.{ .gpa = allocator }, empty, p);
    defer composed.deinit(allocator);
    try testing.expectEqual(digest(p), digest(composed));
}
