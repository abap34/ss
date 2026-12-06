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

fn evaluatedGraph(allocator: std.mem.Allocator, source: []const u8) !struct { state: core.DocumentState, graph: compiler.analysis.ExecutionGraph } {
    const text = try allocator.dupe(u8, source);
    var owned_text = text;
    var syntax = try compiler.syntax.parseWithSourceName(allocator, text, "return-facts.ss");
    var modules = try compiler.analysis.loadModuleIndex(allocator, testing.io, ".", syntax, .{});
    var state = try compiler.analysis.buildDocumentState(allocator, "return-facts.ss", ".", &owned_text, &syntax, &modules);
    const graph = (try compiler.analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    return .{ .state = state, .graph = graph };
}

fn writesPage(unit: compiler.analysis.execution.ExecutionUnit, page: u32) bool {
    for (unit.summary.writes.items) |write| {
        if (write != .property or write.property.owner != .page) continue;
        if (write.property.owner.page == page) return true;
    }
    return false;
}

test "returned settings owners flow through a long chain of shared function bodies" {
    for ([_]usize{ 4, 8, 12, 32 }) |depth| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var source = std.ArrayList(u8).empty;
        try source.appendSlice(allocator, "fn f0(value: Page) -> Page = value\n");
        for (1..depth + 1) |id| try source.appendSlice(allocator, try std.fmt.allocPrint(allocator, "fn f{d}(value: Page) -> Page\nlet local = f{d}(value)\nreturn local\nend\n", .{ id, id - 1 }));
        try source.appendSlice(allocator, try std.fmt.allocPrint(allocator, "page first\n  f{d}(current_page()).horizontal_center_offset = 1\n  f{d}(current_page()).horizontal_center_offset = 2\nend\n", .{ depth, depth }));
        var built = try evaluatedGraph(allocator, source.items);
        defer built.graph.deinit();
        for (built.graph.units.items) |unit| try testing.expect(writesPage(unit, 0));
    }
}

test "shared function summaries distinguish the pages of their arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var built = try evaluatedGraph(arena.allocator(),
        \\fn keep(value: Page) -> Page = value
        \\page left
        \\  keep(current_page()).horizontal_center_offset = 1
        \\end
        \\page right
        \\  keep(current_page()).horizontal_center_offset = 2
        \\end
        \\page again
        \\  keep(current_page()).horizontal_center_offset = 3
        \\end
    );
    defer built.graph.deinit();
    for (built.graph.units.items, 0..) |unit, page| {
        try testing.expect(writesPage(unit, @intCast(page)));
        for (0..3) |other| if (other != page) try testing.expect(!writesPage(unit, @intCast(other)));
    }
}
