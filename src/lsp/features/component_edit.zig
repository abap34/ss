const std = @import("std");
const ast = @import("ast");

const editor_edit = @import("../../editor/edit.zig");
const syntax = @import("../../syntax.zig");
const edit_request = @import("edit/request.zig");
const protocol = @import("../protocol.zig");

pub fn result(ctx: *edit_request.Context, params: ?protocol.JsonValue) ![]const u8 {
    return edit_request.answer(ctx, params, "The document changed before the placement was deleted.", delete);
}

fn delete(request: *edit_request.Request) ![]const u8 {
    const node_id = request.idField("node_id") orelse return request.refuse(.unsupported, "Missing target placement.");
    const target = request.model.editingTarget(node_id) orelse
        return request.refuse(.unsupported, "This placement has no page statement that the editor can delete.");
    try request.requirePage(target.page_id);
    if (std.mem.indexOfScalar(u8, target.binding, '.') != null) {
        return request.refuse(.unsupported, "A placement stored inside another value cannot be deleted on its own.");
    }

    const source = try request.source(target.path);
    var module = syntax.parseWithSourceName(request.allocator, source, target.path) catch
        return request.refuse(.stale, "The target source document can no longer be parsed.");
    defer module.deinit(request.allocator);
    const page = sourcePage(&module, target.page) orelse
        return request.refuse(.stale, "The page changed before the placement was deleted.");
    const target_statement = sourceStatement(page, target.statement) orelse
        return request.refuse(.stale, "The statement of the placement changed before it was deleted.");
    if (!isDeletableBinding(target_statement, target.binding, target.binding_required)) {
        return request.refuse(.unsupported, "This placement does not come from a page statement that can be deleted on its own.");
    }

    var removed = std.ArrayList(editor_edit.ByteSpan).empty;
    defer removed.deinit(request.allocator);
    try removed.append(request.allocator, target.statement);
    for (page.statements.items) |*statement| {
        if (statement == target_statement) continue;
        switch (statement.kind) {
            .constrain => |constraint| {
                if (constraintReferences(constraint, target.binding)) {
                    try removed.append(request.allocator, .{
                        .start = statement.span.start,
                        .end = statement.span.end,
                    });
                }
            },
            else => if (statementReferences(statement.*, target.binding)) {
                return request.refuse(
                    .rejected,
                    "A page statement other than a constraint refers to this placement. Remove that reference before deleting it.",
                );
            },
        }
    }

    var deletion = editor_edit.component.removeStatements(
        request.allocator,
        source,
        target.page,
        removed.items,
    ) catch return request.refuse(.rejected, "The statements of the placement could not be removed safely.");
    defer deletion.deinit(request.allocator);
    return request.respond(target.path, source, deletion.edits, null);
}

fn sourcePage(module: *const ast.Module, span: editor_edit.ByteSpan) ?*const ast.PageDecl {
    for (module.pages.items) |*page| {
        if (page.span.start == span.start and page.span.end == span.end) return page;
    }
    return null;
}

fn sourceStatement(page: *const ast.PageDecl, span: editor_edit.ByteSpan) ?*const ast.Statement {
    for (page.statements.items) |*statement| {
        if (statement.span.start == span.start and statement.span.end == span.end) return statement;
    }
    return null;
}

fn isDeletableBinding(statement: *const ast.Statement, binding: []const u8, binding_required: bool) bool {
    if (binding_required) return statement.kind == .expr_stmt;
    return switch (statement.kind) {
        .let_binding => |value| std.mem.eql(u8, value.name, binding),
        else => false,
    };
}

fn constraintReferences(constraint: ast.ConstraintDecl, binding: []const u8) bool {
    if (exprReferences(constraint.expr, binding)) return true;
    if (constraint.replacement) |replacement| if (exprReferences(replacement, binding)) return true;
    return false;
}

fn statementReferences(statement: ast.Statement, binding: []const u8) bool {
    if (statement.kind == .constrain) return constraintReferences(statement.kind.constrain, binding);
    var exprs = statement.exprs();
    while (exprs.next()) |expr| if (exprReferences(expr.*, binding)) return true;
    var blocks = statement.blocks();
    while (blocks.next()) |block| for (block) |nested| {
        if (statementReferences(nested, binding)) return true;
    };
    return false;
}

fn exprReferences(expr: ast.Expr, binding: []const u8) bool {
    switch (expr) {
        .ident => |ident| return std.mem.eql(u8, ident.name, binding),
        .binding_ref => |ref| return std.mem.eql(u8, ref.ident.name, binding),
        .lambda => |lambda| {
            // Defaults are outside the parameters' scope; the body may be shadowed.
            for (lambda.params.items) |param| {
                const value = param.default_value orelse continue;
                if (exprReferences(value.*, binding)) return true;
            }
            for (lambda.params.items) |param| if (std.mem.eql(u8, param.name, binding)) return false;
            return exprReferences(lambda.body.*, binding);
        },
        else => {},
    }
    var children = expr.children();
    while (children.next()) |child| if (exprReferences(child.*, binding)) return true;
    return false;
}
