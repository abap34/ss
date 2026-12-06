const std = @import("std");
const syntax = @import("syntax");
const ast = @import("ast");
const allocation_testing = @import("allocation_testing");
const testing = std.testing;

fn call(expr: ast.Expr, name: []const u8) !ast.CallExpr {
    try testing.expect(expr == .call);
    try testing.expectEqualStrings(name, expr.call.callee.name);
    return expr.call;
}

fn ident(expr: ast.Expr, name: []const u8) !void {
    try testing.expect(expr == .ident);
    try testing.expectEqualStrings(name, expr.ident.name);
}

fn coalesce(expr: ast.Expr) !ast.CoalesceExpr {
    try testing.expect(expr == .coalesce);
    return expr.coalesce;
}

fn bindings(module: *const syntax.Module) []const ast.Statement {
    return module.pages.items[0].statements.items;
}

fn parseAndDeinit(allocator: std.mem.Allocator, source: []const u8) !void {
    var module = try syntax.parseWithSourceName(allocator, source, "operators.ss");
    defer module.deinit(allocator);
}

test "coalescing: '??' binds weaker than '++' and stronger than comparisons" {
    var module = try syntax.parseWithSourceName(testing.allocator,
        \\page Sample
        \\  let concatenated = a ?? b ++ c
        \\  let summed = c + a ?? b
        \\  let chained = a ?? b ?? c
        \\  let compared = a ?? b == c
        \\end
    , "operators.ss");
    defer module.deinit(testing.allocator);
    const statements = bindings(&module);

    const concatenated = try coalesce(statements[0].kind.let_binding.expr);
    try ident(concatenated.target.*, "a");
    const concat = try call(concatenated.fallback.*, "concat");
    try ident(concat.args.items[0], "b");
    try ident(concat.args.items[1], "c");

    const summed = try coalesce(statements[1].kind.let_binding.expr);
    const sum = try call(summed.target.*, "add");
    try ident(sum.args.items[0], "c");
    try ident(sum.args.items[1], "a");
    try ident(summed.fallback.*, "b");

    const chained = try coalesce(statements[2].kind.let_binding.expr);
    try ident(chained.target.*, "a");
    const inner = try coalesce(chained.fallback.*);
    try ident(inner.target.*, "b");
    try ident(inner.fallback.*, "c");

    const compared = try call(statements[3].kind.let_binding.expr, "eq");
    const left = try coalesce(compared.args.items[0]);
    try ident(left.target.*, "a");
    try ident(left.fallback.*, "b");
    try ident(compared.args.items[1], "c");
}

test "coalescing: members, calls and parentheses remain postfix operands" {
    var module = try syntax.parseWithSourceName(testing.allocator,
        \\page Sample
        \\  let member = item?.value ?? fallback(1) * 2
        \\  let grouped = (a ?? b) * 2
        \\end
    , "operators.ss");
    defer module.deinit(testing.allocator);
    const statements = bindings(&module);
    const member = try coalesce(statements[0].kind.let_binding.expr);
    try testing.expect(member.target.* == .member);
    try testing.expect(member.target.member.optional);
    const product = try call(member.fallback.*, "mul");
    _ = try call(product.args.items[0], "fallback");
    const grouped = try call(statements[1].kind.let_binding.expr, "mul");
    _ = try coalesce(grouped.args.items[0]);
}

test "coalescing: a missing fallback is reported before the next statement" {
    const source = "page Sample\nlet value = a ??\nlet after = 1\nend\n";
    try testing.expectError(error.ExpectedExpression, parseAndDeinit(testing.allocator, source));
    var recovered = try syntax.parseRecoveringWithSourceName(testing.allocator, source, "operators.ss");
    defer recovered.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), recovered.holes.diagnostics.len);
    const statements = recovered.module.pages.items[0].statements.items;
    try testing.expectEqualStrings("after", statements[statements.len - 1].kind.let_binding.name);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, parseAndDeinit, .{"page Sample\nlet value = a ?? b ?? c ++ d\nend\n"});
}

test "logical operators: 'or' < 'and' < 'not' < selections < comparisons" {
    var module = try syntax.parseWithSourceName(testing.allocator,
        \\page Sample
        \\  let mixed = a and b or c and d
        \\  let negated = not a | b and c
        \\  let compared = not a == b or not not c
        \\  let row = x || p or q
        \\end
    , "operators.ss");
    defer module.deinit(testing.allocator);
    const statements = bindings(&module);

    const mixed = try call(statements[0].kind.let_binding.expr, "or");
    const left = try call(mixed.args.items[0], "and");
    try ident(left.args.items[0], "a");
    try ident(left.args.items[1], "b");
    const right = try call(mixed.args.items[1], "and");
    try ident(right.args.items[0], "c");
    try ident(right.args.items[1], "d");

    const negated = try call(statements[1].kind.let_binding.expr, "and");
    const negation = try call(negated.args.items[0], "not");
    const selection = try call(negation.args.items[0], "selection_union");
    try ident(selection.args.items[0], "a");
    try ident(selection.args.items[1], "b");
    try ident(negated.args.items[1], "c");

    const compared = try call(statements[2].kind.let_binding.expr, "or");
    const not_equal = try call(compared.args.items[0], "not");
    _ = try call(not_equal.args.items[0], "eq");
    const twice = try call(compared.args.items[1], "not");
    const once = try call(twice.args.items[0], "not");
    try ident(once.args.items[0], "c");

    const row = statements[3].kind.let_binding.expr;
    try testing.expect(row.call.callee.composition != null);
    _ = try call(row.call.args.items[1], "or");
}

test "logical operators: keywords are reserved and prefix '!' is rejected" {
    var failure: syntax.ParseFailure = .{};
    try testing.expectError(error.PrefixBangNegation, syntax.parseWithOptions(testing.allocator, "page Sample\n  let flag = !ready\nend\n", "operators.ss", .{ .failure = &failure }));
    try testing.expectEqual(@as(usize, 25), failure.diagnostic.?.span.start);
    for ([_][]const u8{ "and", "or", "not" }) |word| {
        const source = try std.fmt.allocPrint(testing.allocator, "page Sample\n  let {s} = 1\nend\n", .{word});
        defer testing.allocator.free(source);
        try testing.expectError(error.ReservedIdentifier, parseAndDeinit(testing.allocator, source));
    }
    // Identifiers that merely start with a keyword remain ordinary names.
    var module = try syntax.parseWithSourceName(testing.allocator, "page Sample\n  let order = notes or android\nend\n", "operators.ss");
    defer module.deinit(testing.allocator);
    const either = try call(bindings(&module)[0].kind.let_binding.expr, "or");
    try ident(either.args.items[0], "notes");
    try ident(either.args.items[1], "android");
}

test "logical operators: a missing operand is reported and ownership is released" {
    for ([_][]const u8{ "a and", "a or", "not" }) |expression| {
        const source = try std.fmt.allocPrint(testing.allocator, "page Sample\nlet value = {s}\nlet after = 1\nend\n", .{expression});
        defer testing.allocator.free(source);
        try testing.expectError(error.ExpectedExpression, parseAndDeinit(testing.allocator, source));
        var recovered = try syntax.parseRecoveringWithSourceName(testing.allocator, source, "operators.ss");
        defer recovered.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), recovered.holes.diagnostics.len);
    }
    try allocation_testing.checkAllAllocationFailures(testing.allocator, parseAndDeinit, .{"page Sample\nlet value = not a and b or c | d\nend\n"});
}
