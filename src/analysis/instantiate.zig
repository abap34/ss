const std = @import("std");
const ast = @import("ast");

/// Transforms an owned declaration while preserving source locations. Expression IDs
/// identify the resulting AST occurrences independently of their source spans.
pub const Transform = struct {
    allocator: std.mem.Allocator,
    next_expression_id: *u64,
    references: ?*@import("scheduled_bindings.zig").Resolver = null,
    substitutions: []const ast.Type.Substitution = &.{},

    pub fn module(self: *Transform, value: *ast.Module) !void {
        for (value.functions.items) |*decl| try self.function(decl);
        for (value.constants.items) |*decl| {
            try self.ty(&decl.value_type);
            try self.expr(&decl.value);
        }
        for (value.types.items) |*decl| for (decl.fields.items) |*field| {
            try self.ty(&field.value_type);
            if (field.default_value) |default| try self.expr(default);
        };
        if (self.references) |refs| refs.active = &refs.document;
        try self.statements(value.document_statements.items);
        for (value.pages.items, 0..) |*page, index| {
            if (self.references) |refs| {
                refs.active = &refs.pages[index];
                refs.page_index = index;
            }
            try self.statements(page.statements.items);
        }
    }

    pub fn record(self: *Transform, value: *ast.TypeDecl) !void {
        for (value.fields.items) |*field| {
            try self.ty(&field.value_type);
            if (field.default_value) |default| try self.expr(default);
        }
    }

    pub fn function(self: *Transform, value: *ast.FunctionDecl) !void {
        for (value.params.items) |*parameter| try self.param(parameter);
        try self.ty(&value.result_type);
        try self.statements(value.statements.items);
    }

    fn param(self: *Transform, value: *ast.ParamDecl) !void {
        try self.ty(&value.ty);
        if (value.default_value) |default| try self.expr(default);
    }

    fn ty(self: *Transform, value: *ast.Type) !void {
        if (self.substitutions.len == 0) return;
        const substituted = try value.substitute(self.allocator, self.substitutions);
        value.deinit(self.allocator);
        value.* = substituted;
    }

    fn statements(self: *Transform, values: []ast.Statement) anyerror!void {
        for (values) |*statement| {
            if (statement.kind == .let_binding) {
                if (statement.kind.let_binding.type_annotation) |*annotation| try self.ty(annotation);
            }
            var exprs = statement.exprsMut();
            while (exprs.next()) |value| try self.expr(value);
            var blocks = statement.blocksMut();
            while (blocks.next()) |block| try self.statements(block);
        }
    }

    fn expr(self: *Transform, value: *ast.Expr) anyerror!void {
        try value.walkMut(self);
    }

    pub fn enter(self: *Transform, value: *ast.Expr) !bool {
        switch (value.*) {
            .call => |*call| {
                call.callee.call_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
                for (call.type_args.items) |*argument| try self.ty(argument);
            },
            .lambda => |*lambda| {
                lambda.analysis_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
                for (lambda.params.items) |*parameter| try self.ty(&parameter.ty);
            },
            .record => |*record_value| {
                record_value.analysis_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
                for (record_value.type_args.items) |*argument| try self.ty(argument);
            },
            .ident => |*ident| {
                ident.ref_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
            },
            // Checking records the layout of each `with` body by this id.
            .patch => |*literal| {
                literal.analysis_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
            },
            .record_update => |*update| {
                update.analysis_id = self.next_expression_id.*;
                self.next_expression_id.* += 1;
            },
            .binding_ref => |*ref| if (self.references) |refs| try refs.resolve(ref),
            else => {},
        }
        return true;
    }
};
