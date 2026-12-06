const std = @import("std");
const syntax = @import("syntax");
const ast = @import("ast");
const allocation_testing = @import("allocation_testing");
const testing = std.testing;

fn parseAndDeinit(allocator: std.mem.Allocator, source: []const u8) !void {
    var module = try syntax.parseWithSourceName(allocator, source, "arguments.ss");
    defer module.deinit(allocator);
}

fn recoverAndDeinit(allocator: std.mem.Allocator, source: []const u8) !void {
    var result = try syntax.parseRecoveringWithSourceName(allocator, source, "arguments.ss");
    defer result.deinit(allocator);
}

fn expectName(names: ast.ArgumentNames, index: usize, expected: ?[]const u8) !void {
    if (expected) |name| {
        try testing.expectEqualStrings(name, names.get(index).?.name);
    } else try testing.expect(names.get(index) == null);
}

test "named arguments: positional arguments precede names in source order" {
    const source =
        \\page Sample
        \\  let a = box(1, height = 2 + 3, style = none)
        \\  let b = make(
        \\    width = 4,
        \\    label = "x",
        \\  )
        \\  let c = (pick)(left == right, count = 2)
        \\  let d = plain(x == 1, y <= 2)
        \\end
    ;
    var module = try syntax.parseWithSourceName(testing.allocator, source, "arguments.ss");
    defer module.deinit(testing.allocator);
    const statements = module.pages.items[0].statements.items;

    const a = statements[0].kind.let_binding.expr.call;
    try testing.expectEqual(@as(usize, 3), a.args.items.len);
    try expectName(a.arg_names, 0, null);
    try expectName(a.arg_names, 1, "height");
    try expectName(a.arg_names, 2, "style");
    try testing.expectEqualStrings("add", a.args.items[1].call.callee.name);
    try testing.expect(a.args.items[2] == .none);
    const height = a.arg_names.get(1).?;
    try testing.expectEqualStrings("height", source[height.span.start..height.span.end]);
    try testing.expectEqualStrings("2 + 3", std.mem.trim(u8, source[a.arg_spans.items[1].start..a.arg_spans.items[1].end], " "));

    const b = statements[1].kind.let_binding.expr.call;
    try expectName(b.arg_names, 0, "width");
    try expectName(b.arg_names, 1, "label");

    const c = statements[2].kind.let_binding.expr.apply;
    try expectName(c.arg_names, 0, null);
    try expectName(c.arg_names, 1, "count");
    try testing.expectEqualStrings("eq", c.args.items[0].call.callee.name);

    const d = statements[3].kind.let_binding.expr.call;
    try testing.expect(!d.arg_names.any());
    try testing.expectEqualStrings("le", d.args.items[1].call.callee.name);
}

test "named arguments: a positional argument after a name and a repeated name are rejected" {
    var failure: syntax.ParseFailure = .{};
    const positional = "page Sample\n  let a = box(width = 1, 2)\nend\n";
    try testing.expectError(error.PositionalAfterNamedArgument, syntax.parseWithOptions(testing.allocator, positional, "arguments.ss", .{ .failure = &failure }));
    try testing.expectEqual(std.mem.indexOf(u8, positional, "2)").?, failure.diagnostic.?.span.start);

    const repeated = "page Sample\n  let a = box(width = 1, width = 2)\nend\n";
    try testing.expectError(error.DuplicateArgument, syntax.parseWithOptions(testing.allocator, repeated, "arguments.ss", .{ .failure = &failure }));
    try testing.expectEqual(std.mem.lastIndexOf(u8, repeated, "width").?, failure.diagnostic.?.span.start);

    try testing.expectError(error.ReservedIdentifier, parseAndDeinit(testing.allocator, "page Sample\n  let a = box(with = 1)\nend\n"));
}

test "named arguments: recovery keeps the name of an unfinished argument" {
    var result = try syntax.parseRecoveringWithSourceName(testing.allocator, "page Sample\n  let a = box(1, width = )\nend\n", "arguments.ss");
    defer result.deinit(testing.allocator);
    const call = result.module.pages.items[0].statements.items[0].kind.let_binding.expr.call;
    try testing.expectEqual(@as(usize, 2), call.args.items.len);
    try expectName(call.arg_names, 1, "width");
    try testing.expect(call.args.items[1] == .hole);
}

test "named arguments: ownership survives allocation failures and printing" {
    const source = "page Sample\n  let a = box(1, height = f(x = 2), style = (g)(y = 3))\nend\n";
    try allocation_testing.checkAllAllocationFailures(testing.allocator, parseAndDeinit, .{source});
    try allocation_testing.checkAllAllocationFailures(testing.allocator, recoverAndDeinit, .{"page Sample\n  let a = box(width = 1, height = )\nend\n"});
    var module = try syntax.parseWithSourceName(testing.allocator, source, "arguments.ss");
    defer module.deinit(testing.allocator);
    var copy = try module.clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    const output = try syntax.printExpandedAlloc(testing.allocator, copy);
    defer testing.allocator.free(output);
    try testing.expect(std.mem.indexOf(u8, output, "box(1, height = f(x = 2), style = (g)(y = 3))") != null);
}
