const std = @import("std");
const ast = @import("ast");
const syntax = @import("syntax");
const testing = std.testing;

const Tag = std.meta.Tag(ast.Expr);

const sample =
    \\fn sample(flag: Bool, record: Label) -> Number
    \\  let call = f(1, "a")
    \\  let apply = ((x: Number) |-> g(x))(2)
    \\  let update = record with { size = 3 }
    \\  let check = record.size?
    \\  let fallback = record.size ?? 4
    \\  let built = Label { title = "t", size = 2 }
    \\  if flag
    \\    return 1
    \\  else
    \\    return 2
    \\  end
    \\end
    \\
;

fn statements(module: *const ast.Module) []const ast.Statement {
    return module.functions.items[0].statements.items;
}

fn letValue(module: *const ast.Module, index: usize) *const ast.Expr {
    return &statements(module)[index].kind.let_binding.expr;
}

fn expectChildren(expr: anytype, expected: []const std.meta.Tag(@TypeOf(expr.*))) !void {
    var tags = std.ArrayList(std.meta.Tag(@TypeOf(expr.*))).empty;
    defer tags.deinit(testing.allocator);
    var children = expr.children();
    while (children.next()) |child| try tags.append(testing.allocator, child.*);
    try testing.expectEqualSlices(std.meta.Tag(@TypeOf(expr.*)), expected, tags.items);
}

test "traversal: children enumerate direct child expressions in source order" {
    var module = try syntax.parseWithSourceName(testing.allocator, sample, "traversal.ss");
    defer module.deinit(testing.allocator);

    try expectChildren(letValue(&module, 0), &.{ .number, .string });
    const apply = letValue(&module, 1);
    try expectChildren(apply, &.{ .lambda, .number });
    try expectChildren(apply.apply.callee, &.{.call});
    try expectChildren(letValue(&module, 2), &.{ .ident, .number });
    const check = letValue(&module, 3);
    try expectChildren(check, &.{.member});
    try expectChildren(check.optional_check.target, &.{.ident});
    try expectChildren(letValue(&module, 4), &.{ .member, .number });
    try expectChildren(letValue(&module, 5), &.{ .string, .number });
    try expectChildren(&apply.apply.args.items[0], &.{});
}

test "traversal: surface operations enumerate their operands" {
    var module = try syntax.parseSurface(testing.allocator, "page main\n  let sum = 1 + 2\nend\n");
    defer module.deinit(testing.allocator);
    const sum = &module.pages.items[0].statements.items[0].kind.let_binding.expr;
    try testing.expect(sum.* == .operation);
    try expectChildren(sum, &.{ .number, .number });
}

test "traversal: statements separate child expressions from nested blocks" {
    var module = try syntax.parseWithSourceName(testing.allocator, sample, "traversal.ss");
    defer module.deinit(testing.allocator);
    const branch = &statements(&module)[6];
    try testing.expect(branch.kind == .if_stmt);

    var exprs = branch.exprs();
    try testing.expectEqual(Tag.ident, std.meta.activeTag(exprs.next().?.*));
    try testing.expect(exprs.next() == null);

    var blocks = branch.blocks();
    for (0..2) |_| {
        const block = blocks.next().?;
        try testing.expectEqual(@as(usize, 1), block.len);
        var returned = block[0].exprs();
        try testing.expectEqual(Tag.number, std.meta.activeTag(returned.next().?.*));
    }
    try testing.expect(blocks.next() == null);

    var let_exprs = statements(&module)[0].exprs();
    try testing.expectEqual(Tag.call, std.meta.activeTag(let_exprs.next().?.*));
    try testing.expect(let_exprs.next() == null);
    var let_blocks = statements(&module)[0].blocks();
    try testing.expect(let_blocks.next() == null);
}

const Counter = struct {
    visited: usize = 0,
    enter_lambdas: bool,

    pub fn enter(self: *Counter, expr: *const ast.Expr) !bool {
        self.visited += 1;
        return self.enter_lambdas or expr.* != .lambda;
    }
};

test "traversal: walks visit descendants in pre-order unless entry declines" {
    var module = try syntax.parseWithSourceName(testing.allocator, sample, "traversal.ss");
    defer module.deinit(testing.allocator);
    const apply = letValue(&module, 1);

    var all = Counter{ .enter_lambdas = true };
    try apply.walk(&all);
    // apply, lambda, g(x), x, 2
    try testing.expectEqual(@as(usize, 5), all.visited);

    var shallow = Counter{ .enter_lambdas = false };
    try apply.walk(&shallow);
    // apply, lambda, 2
    try testing.expectEqual(@as(usize, 3), shallow.visited);

    var statement_count = Counter{ .enter_lambdas = true };
    try ast.walkStatements(statements(&module), &statement_count);
    // Six let values (3 + 5 + 3 + 3 + 4 + 3 nodes), the condition and both returns.
    try testing.expectEqual(@as(usize, 24), statement_count.visited);
}

const ZeroNumbers = struct {
    pub fn enter(_: ZeroNumbers, expr: *ast.Expr) !bool {
        if (expr.* == .number) expr.* = .{ .number = 0 };
        return true;
    }
};

test "traversal: mutable walks rewrite nested expressions in place" {
    var module = try syntax.parseWithSourceName(testing.allocator, sample, "traversal.ss");
    defer module.deinit(testing.allocator);
    const record = &module.functions.items[0].statements.items[5].kind.let_binding.expr;
    try record.walkMut(ZeroNumbers{});
    try testing.expectEqual(@as(f32, 0), record.record.fields.items[1].value.number);
    try testing.expectEqualStrings("t", record.record.fields.items[0].value.string.text);
}
