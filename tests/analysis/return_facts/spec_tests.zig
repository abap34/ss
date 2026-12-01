const std = @import("std");
const compiler = @import("compiler");
const ast = compiler.syntax;
const core = compiler.core;
const infer = compiler.analysis.infer;
const TypeEnv = compiler.analysis.types.TypeEnv;
const TypeInfo = compiler.analysis.types.TypeInfo;
const testing = std.testing;

const Analysis = struct {
    allocator: std.mem.Allocator,
    syntax: ast.Module,
    functions: core.FunctionMap,
    context: infer.Context,

    fn init(allocator: std.mem.Allocator, source: []const u8) !Analysis {
        var syntax = try compiler.syntax.parse(allocator, source);
        errdefer syntax.deinit(allocator);
        var functions = core.FunctionMap.init(allocator);
        errdefer functions.deinit();
        for (syntax.functions.items) |function| try functions.put(core.functionKey(0, function.name), function);
        return .{
            .allocator = allocator,
            .syntax = syntax,
            .functions = functions,
            .context = infer.Context.init(allocator),
        };
    }

    fn deinit(self: *Analysis) void {
        self.context.deinit();
        self.functions.deinit();
        self.syntax.deinit(self.allocator);
    }

    fn expression(self: *Analysis, index: usize) !TypeInfo {
        return self.expressionInModule(index, 0);
    }

    fn expressionInModule(self: *Analysis, index: usize, module_id: core.SourceModuleId) !TypeInfo {
        var env = TypeEnv.init(self.allocator);
        defer env.deinit();
        var sema = compiler.semantic_env.SemanticEnv.init(null, null, &self.functions);
        sema.module_id = module_id;
        const expr = self.syntax.document_statements.items[index].kind.let_binding.expr;
        return infer.exprInfoWithContext(&self.context, self.allocator, null, &sema, &env, expr, .{});
    }
};

test "type inference visits each nested primitive argument once" {
    for ([_]usize{ 4, 8, 12, 32 }) |depth| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var expression: []const u8 = "\"x\"";
        for (0..depth) |_| expression = try std.fmt.allocPrint(allocator, "({s} ++ \"x\")", .{expression});
        const source = try std.fmt.allocPrint(allocator, "document\nlet value = {s}\nend\n", .{expression});
        var analysis = try Analysis.init(allocator, source);
        defer analysis.deinit();
        const result = try analysis.expression(0);
        try testing.expect(compiler.language.Type.eql(compiler.language.Type.string, result.ty));
        try testing.expectEqual(2 * depth + 1, analysis.context.expression_visits);
    }
}

test "dependency return facts share repeated function bodies" {
    const dependencies = compiler.analysis.dependencies;
    for ([_]usize{ 4, 8, 12, 32 }) |depth| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var source = std.ArrayList(u8).empty;
        try source.appendSlice(allocator, "fn f0(value: Document) -> Document = value\n");
        for (1..depth + 1) |id| try source.appendSlice(allocator, try std.fmt.allocPrint(allocator, "fn f{d}(value: Document) -> Document\nlet local = f{d}(value)\nreturn local\nend\n", .{ id, id - 1 }));
        try source.appendSlice(allocator, try std.fmt.allocPrint(allocator, "document\nlet result = f{d}(docctx())\nend\n", .{depth}));
        var analysis = try Analysis.init(allocator, source.items);
        defer analysis.deinit();
        const sema = compiler.semantic_env.SemanticEnv.init(null, null, &analysis.functions);
        var cache = dependencies.RunCache.init(allocator, allocator);
        defer cache.deinit();
        var analyzer = dependencies.Analyzer.initWithScopeAndCache(allocator, &sema, .{ .document = 0 }, &cache);
        defer analyzer.deinit();
        var summary = try analyzer.documentStatements(analysis.syntax.document_statements.items);
        defer summary.deinit();
        try testing.expectEqual(depth + 1, cache.return_body_analyses);
        try testing.expect(analyzer.environment.get("result").?.property_target.?.owner == .document);
        var repeated = try analyzer.documentStatements(analysis.syntax.document_statements.items);
        defer repeated.deinit();
        try testing.expectEqual(depth + 1, cache.return_body_analyses);
    }
}

test "dependency return caches distinguish argument property targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var analysis = try Analysis.init(allocator,
        \\fn keep(value: Page) -> Page = value
        \\document
        \\  let a = keep(left)
        \\  let b = keep(right)
        \\  let again = keep(left)
        \\end
    );
    defer analysis.deinit();
    const dependencies = compiler.analysis.dependencies;
    const sema = compiler.semantic_env.SemanticEnv.init(null, null, &analysis.functions);
    var cache = dependencies.RunCache.init(allocator, allocator);
    defer cache.deinit();
    var analyzer = dependencies.Analyzer.initWithScopeAndCache(allocator, &sema, .{ .document = 0 }, &cache);
    defer analyzer.deinit();
    // Seed distinct page targets at the dependency-analysis boundary.
    for ([_]struct { name: []const u8, page: core.NodeId }{ .{ .name = "left", .page = 1 }, .{ .name = "right", .page = 2 } }) |item| {
        try analyzer.environment.put(item.name, .{ .policy = .scheduled, .property_target = .{ .owner = .{ .page = item.page } } });
    }
    var summary = try analyzer.documentStatements(analysis.syntax.document_statements.items[0..2]);
    defer summary.deinit();
    const body_analyses = cache.return_body_analyses;
    var reused = try analyzer.documentStatements(analysis.syntax.document_statements.items[2..]);
    defer reused.deinit();
    try testing.expectEqual(body_analyses, cache.return_body_analyses);
    for ([_]struct { binding: []const u8, page: core.NodeId }{
        .{ .binding = "a", .page = 1 },
        .{ .binding = "b", .page = 2 },
        .{ .binding = "again", .page = 1 },
    }) |item| {
        const target = analyzer.environment.get(item.binding).?.property_target.?;
        try testing.expectEqual(@as(?core.NodeId, item.page), target.owner.page);
    }
}
