const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const declarations = @import("core").declarations;
const semantic_env = @import("../language/env.zig");
const syntax_hole = @import("../syntax/hole.zig");

const SemanticEnv = semantic_env.SemanticEnv;

pub fn populateExpectedTypes(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    declaration_index: *const declarations.DeclarationIndex,
    tables: []syntax_hole.ModuleResult,
) !void {
    const sema = SemanticEnv.init(state, declaration_index, &state.functions);
    for (tables) |*table| {
        const module = state.moduleById(table.module_id) orelse continue;
        var module_sema = sema.forModule(module.id);
        try moduleExpectedTypes(allocator, &module_sema, module.syntax, &table.result);
    }
}

fn moduleExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    program: ast.Module,
    holes: *syntax_hole.Result,
) !void {
    for (program.constants.items) |decl| {
        try expectExpr(allocator, holes, decl.value, decl.value_type);
        try exprExpectedTypes(allocator, sema, decl.value, holes);
    }
    for (program.functions.items) |func| {
        for (func.params.items) |param| {
            if (param.default_value) |default_value| {
                try expectExpr(allocator, holes, default_value.*, param.ty);
                try exprExpectedTypes(allocator, sema, default_value.*, holes);
            }
        }
        for (func.statements.items) |stmt| try statementExpectedTypes(allocator, sema, stmt, holes, func.result_type);
    }
    for (program.document_statements.items) |stmt| try statementExpectedTypes(allocator, sema, stmt, holes, null);
    for (program.pages.items) |page| {
        for (page.statements.items) |stmt| try statementExpectedTypes(allocator, sema, stmt, holes, null);
    }
    for (program.types.items) |decl| try objectFieldDefaultExpectedTypes(allocator, sema, decl.fields.items, holes);
}

fn statementExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    stmt: ast.Statement,
    holes: *syntax_hole.Result,
    function_result: ?ast.Type,
) !void {
    switch (stmt.kind) {
        .let_binding => |binding| if (binding.type_annotation) |annotation| try expectExpr(allocator, holes, binding.expr, annotation),
        .return_expr => |expr| if (function_result) |expected| try expectExpr(allocator, holes, expr, expected),
        .if_stmt => |if_stmt| try expectExpr(allocator, holes, if_stmt.condition, ast.Type.boolean),
        else => {},
    }
    var exprs = stmt.exprs();
    while (exprs.next()) |expr| try exprExpectedTypes(allocator, sema, expr.*, holes);
    var blocks = stmt.blocks();
    while (blocks.next()) |block| for (block) |nested| try statementExpectedTypes(allocator, sema, nested, holes, function_result);
}

fn exprExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    expr: ast.Expr,
    holes: *syntax_hole.Result,
) !void {
    try expr.walk(&ExpectedTypes{ .allocator = allocator, .sema = sema, .holes = holes });
}

/// Argument and field positions carry their declared types to nested holes.
const ExpectedTypes = struct {
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    holes: *syntax_hole.Result,

    pub fn enter(self: *const ExpectedTypes, expr: *const ast.Expr) !bool {
        switch (expr.*) {
            .call => |call| try callArgExpectedTypes(self.allocator, self.sema, call, self.holes),
            .record => |record| try recordFieldExpectedTypes(self.allocator, self.sema, record, self.holes),
            else => {},
        }
        return true;
    }
};

fn callArgExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    call: ast.CallExpr,
    holes: *syntax_hole.Result,
) !void {
    if (call.callee.name_hole != null) return;
    if (sema.callCallee(call.callee)) |descriptor| switch (descriptor) {
        .function => |resolved| for (call.args.items, 0..) |arg, index| {
            const parameter = argumentParameter(call, index, resolved.decl.params.items.len, resolved.decl, null) orelse continue;
            try expectExpr(allocator, holes, arg, resolved.decl.params.items[parameter].ty);
        },
        .primitive => |primitive| for (call.args.items, 0..) |arg, index| {
            const parameter = argumentParameter(call, index, primitive.arg_types.len, null, primitive.arg_names) orelse continue;
            if (sema.primitiveArgType(primitive, parameter)) |expected| try expectExpr(allocator, holes, arg, expected);
        },
        .operator => |operator| for (call.args.items, 0..) |arg, index| {
            if (ast.types.operators.operandExpectation(operator, index)) |expected| try expectExpr(allocator, holes, arg, expected);
        },
    };
}

/// The parameter an argument of an unfinished call fills: a named argument
/// fills the parameter of its name, a positional one its position.
fn argumentParameter(call: ast.CallExpr, index: usize, count: usize, func: ?ast.FunctionDecl, primitive_names: ?[]const []const u8) ?usize {
    const name = (call.arg_names.get(index) orelse return if (index < count) index else null).name;
    if (func) |decl| for (decl.params.items, 0..) |param, position| {
        if (std.mem.eql(u8, param.name, name)) return position;
    };
    if (primitive_names) |names| for (names, 0..) |candidate, position| {
        if (std.mem.eql(u8, candidate, name)) return position;
    };
    return null;
}

fn recordFieldExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    record: ast.RecordExpr,
    holes: *syntax_hole.Result,
) !void {
    const decl = sema.recordConstruction(record) orelse return;
    for (record.fields.items) |field_expr| {
        for (decl.decl.fields.items) |field| {
            if (std.mem.eql(u8, field.name, field_expr.name)) {
                try expectExpr(allocator, holes, field_expr.value, field.value_type);
                break;
            }
        }
    }
}

fn objectFieldDefaultExpectedTypes(
    allocator: std.mem.Allocator,
    sema: *const SemanticEnv,
    fields: []const ast.FieldDecl,
    holes: *syntax_hole.Result,
) !void {
    for (fields) |field| {
        const default_value = field.default_value orelse continue;
        try expectExpr(allocator, holes, default_value.*, field.value_type);
        try exprExpectedTypes(allocator, sema, default_value.*, holes);
    }
}

fn expectExpr(allocator: std.mem.Allocator, holes: *syntax_hole.Result, expr: ast.Expr, expected: ast.Type) !void {
    switch (expr) {
        .hole => |id| try holes.setExpectedType(allocator, id, expected),
        .lambda => |lambda| if (expected.kind == .function) {
            if (expected.fn_result) |result| try expectExpr(allocator, holes, lambda.body.*, result.*);
        },
        .member => |member| if (member.name_hole) |id| {
            const member_type = if (member.optional and expected.kind == .optional) expected.optional_child.?.* else expected;
            try holes.setExpectedType(allocator, id, member_type);
        },
        .record_update => |update| try expectExpr(allocator, holes, update.target.*, expected),
        // Entry types follow the patched record, which checking resolves.
        .patch => {},
        .coalesce => |coalesce| {
            var optional = try ast.Type.optional(allocator, expected);
            defer optional.deinit(allocator);
            try expectExpr(allocator, holes, coalesce.target.*, optional);
            try expectExpr(allocator, holes, coalesce.fallback.*, expected);
        },
        // Result types do not determine the argument, callee, member receiver,
        // presence-test operand, or individual record field types.
        .call, .apply, .record, .optional_check, .dereference, .ident, .binding_ref, .string, .color, .number, .boolean, .none, .enum_case => {},
    }
}
