const std = @import("std");
const utils = @import("utils");

const testing = std.testing;
const json = utils.json;

test "utils json spec: buffer object writer escapes primitive fields" {
    const allocator = testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    var object = try json.Object.beginBuffer(allocator, &out);
    try object.stringField("text", "quote: \" newline:\n");
    try object.intField("count", @as(i64, 42));
    try object.boolField("enabled", true);
    var nested = try object.objectField("meta");
    try nested.stringField("name", "child");
    try nested.end();
    var items = try object.arrayField("items");
    var child = try items.objectItem();
    try child.stringField("name", "child");
    try child.end();
    try items.end();
    try object.end();

    var parsed = try json.parseValue(allocator, out.items, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    const root = &parsed.value.object;
    try testing.expectEqualStrings("quote: \" newline:\n", json.stringField(root, "text").?);
    try testing.expectEqual(@as(i64, 42), json.intField(root, "count").?);
    try testing.expectEqual(true, json.boolField(root, "enabled").?);
    try testing.expectEqualStrings("child", json.stringField(json.objectFieldObject(root, "meta").?, "name").?);
    try testing.expectEqual(@as(usize, 1), json.arrayFieldObject(root, "items").?.items.len);
}

test "utils json spec: float writers refuse non-finite numbers" {
    const allocator = testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    var object = try json.Object.beginBuffer(allocator, &out);
    try testing.expectError(error.NonFiniteJsonNumber, object.floatField("inf", std.math.inf(f32), "{d}"));
    try testing.expectError(error.NonFiniteJsonNumber, object.optionalFloatField("nan", @as(?f32, std.math.nan(f32)), "{d}"));
    var items = std.ArrayList(u8).empty;
    defer items.deinit(allocator);
    try testing.expectError(error.NonFiniteJsonNumber, json.appendFloat(allocator, &items, -std.math.inf(f64), "{d}"));
    try json.appendFloat(allocator, &items, @as(f32, 1.5), "{d}");
    try testing.expectEqualStrings("1.5", items.items);
}

test "utils json spec: field readers expose nested values" {
    const allocator = testing.allocator;
    var parsed = try json.parseValue(allocator,
        \\{"name":"deck","size":12.5,"meta":{"active":false},"items":[{"id":1}]}
    , .{});
    defer parsed.deinit();

    try testing.expect(parsed.value == .object);
    const root = &parsed.value.object;
    try testing.expectEqualStrings("deck", json.stringField(root, "name").?);
    try testing.expectEqual(@as(f64, 12.5), json.numberField(root, "size").?);
    try testing.expect(json.intField(root, "size") == null);

    const meta = json.objectFieldObject(root, "meta").?;
    try testing.expectEqual(false, json.boolField(meta, "active").?);

    const items = json.arrayFieldObject(root, "items").?;
    try testing.expectEqual(@as(usize, 1), items.items.len);
    try testing.expect(items.items[0] == .object);
    try testing.expectEqual(@as(i64, 1), json.intField(&items.items[0].object, "id").?);
}

test "utils json spec: integer readers reject floating-point and negative unsigned values" {
    const allocator = testing.allocator;
    var parsed = try json.parseValue(allocator,
        \\{"integer":12,"integral_float":12.0,"fraction":12.5,"huge":1e100,"negative":-1}
    , .{});
    defer parsed.deinit();

    const root = &parsed.value.object;
    try testing.expectEqual(@as(i64, 12), json.intField(root, "integer").?);
    try testing.expectEqual(@as(usize, 12), json.usizeField(root, "integer").?);
    try testing.expect(json.intField(root, "integral_float") == null);
    try testing.expect(json.intField(root, "fraction") == null);
    try testing.expect(json.intField(root, "huge") == null);
    try testing.expect(json.usizeField(root, "negative") == null);
}

test "utils json spec: value appender preserves parsed JSON" {
    const allocator = testing.allocator;
    var parsed = try json.parseValue(allocator, "{\"items\":[1,2],\"ok\":true}", .{});
    defer parsed.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try json.appendValue(allocator, &out, parsed.value);

    var reparsed = try json.parseValue(allocator, out.items, .{});
    defer reparsed.deinit();
    try testing.expect(reparsed.value == .object);
    const root = &reparsed.value.object;
    try testing.expectEqual(true, json.boolField(root, "ok").?);
    const items = json.arrayFieldObject(root, "items").?;
    try testing.expectEqual(@as(usize, 2), items.items.len);
}
