//! `;; ^dep?` markers ask for the accesses of the statement they follow.
//! The language server and `ss debug schedule` answer them on demand from
//! an execution graph: a scheduled statement reports its unit's summary,
//! and a statement nested in a block or a function body is inspected with
//! the same analysis and the graph's pages.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const utils = @import("utils");

const semantic_env = @import("../language/env.zig");
const execution = @import("execution.zig");
const interp = @import("interp.zig");

const access = interp.access;
const marker = "^dep?";

pub fn hasQueries(state: *const core.DocumentState) bool {
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        if (std.mem.indexOf(u8, module.source, marker) != null) return true;
    }
    return false;
}

/// Add a `DependencyQuery` warning at each marker of the graph's modules.
pub fn report(allocator: std.mem.Allocator, state: *core.DocumentState, graph: *const execution.ExecutionGraph) !void {
    const measure_start = utils.profile.start();
    defer utils.profile.recordAnalysis(.semantics_dependency_queries, measure_start);
    for (state.modules.order.items) |module_id| {
        const module = state.moduleById(module_id) orelse continue;
        if (std.mem.indexOf(u8, module.source, marker) == null) continue;
        var lines = utils.source.lineIterator(module.source);
        while (lines.next()) |view| {
            const line = view.text(lines.source);
            const comment_index = std.mem.indexOf(u8, line, ";;") orelse continue;
            const marker_index = std.mem.indexOf(u8, line[comment_index + 2 ..], marker) orelse continue;
            const start = view.span.start + comment_index + 2 + marker_index;
            try reportQuery(allocator, state, graph, module, .{ .start = start, .end = start + marker.len });
        }
    }
}

const Target = struct {
    stmt: ast.Statement,
    end: usize,
    context: union(enum) {
        root: struct { block: usize, statement: usize, nested: bool },
        function: core.FunctionKey,
    },
};

fn reportQuery(allocator: std.mem.Allocator, state: *core.DocumentState, graph: *const execution.ExecutionGraph, module: *const core.SourceModule, query: ast.Span) !void {
    var best: ?Target = null;
    for (graph.blocks.items, 0..) |block, block_index| {
        if (block.module.id != module.id) continue;
        for (block.statements, 0..) |stmt, index| {
            consider(&best, stmt, query.start, .{ .root = .{ .block = block_index, .statement = index, .nested = false } });
        }
    }
    for (module.syntax.functions.items) |func| {
        for (func.statements.items) |stmt| consider(&best, stmt, query.start, .{ .function = core.functionDeclarationKey(module.id, func) });
    }
    const target = best orelse return;

    var strings = std.heap.ArenaAllocator.init(allocator);
    defer strings.deinit();
    var inspected: ?access.AccessSummary = null;
    defer if (inspected) |*summary| summary.deinit();
    var scope: access.ResourceScope = .any;
    var display: access.ScopeDisplayName = .caller;
    const summary: access.AccessSummary = switch (target.context) {
        .root => |root| blk: {
            const block = graph.blocks.items[root.block];
            if (block.page) |page| {
                scope = .{ .page = page };
                display = .{ .page = graph.pages.items[page].name };
            } else {
                scope = .{ .document = module.id };
                display = .{ .document = documentName(module) };
            }
            if (!root.nested) if (scheduledSummary(graph, module.id, target.stmt.span)) |unit| break :blk unit;
            const sema = semantic_env.SemanticEnv.init(state, graph.declarations, &state.functions);
            inspected = try interp.fixpoint.inspectStatement(allocator, state, &sema, graph.blocks.items, .{
                .module_id = module.id,
                .span = target.stmt.span,
                .context = .{ .root = .{ .block = root.block, .statement = root.statement } },
            }, strings.allocator());
            break :blk inspected orelse return;
        },
        .function => |key| blk: {
            const sema = semantic_env.SemanticEnv.init(state, graph.declarations, &state.functions);
            inspected = try interp.fixpoint.inspectStatement(allocator, state, &sema, graph.blocks.items, .{
                .module_id = module.id,
                .span = target.stmt.span,
                .context = .{ .function = key },
            }, strings.allocator());
            break :blk inspected orelse return;
        },
    };
    const displays = [_]access.ScopeDisplay{.{ .scope = scope, .name = display }};
    const message = try access.formatAccessSummaryWithOptions(state.allocator, summary, .{
        .variable_scope_displays = &displays,
        .pages_scope_displays = &displays,
    });
    try state.addValidationDiagnostic(.warning, null, null, core.SourceOrigin.at(module.originPath(), query), .{
        .user_report = .{ .code = "DependencyQuery", .message = message },
    });
}

/// The statement ending last before the marker, preferring the innermost.
fn consider(best: *?Target, stmt: ast.Statement, query_start: usize, context: @FieldType(Target, "context")) void {
    if (stmt.span.end <= query_start and (best.* == null or stmt.span.end >= best.*.?.end)) {
        best.* = .{ .stmt = stmt, .end = stmt.span.end, .context = context };
    }
    var nested = context;
    if (nested == .root) nested.root.nested = true;
    var blocks = stmt.blocks();
    while (blocks.next()) |items| for (items) |inner| consider(best, inner, query_start, nested);
}

fn scheduledSummary(graph: *const execution.ExecutionGraph, module_id: core.SourceModuleId, span: ast.Span) ?access.AccessSummary {
    for (graph.units.items) |unit| {
        if (unit.kind != .document_statement and unit.kind != .page_statement) continue;
        if (unit.module_id == module_id and unit.span.start == span.start and unit.span.end == span.end) return unit.summary;
    }
    return null;
}

fn documentName(module: *const core.SourceModule) []const u8 {
    const origin_path = module.originPath();
    if (origin_path.len == 0) return module.spec;
    return std.fs.path.basename(origin_path);
}
