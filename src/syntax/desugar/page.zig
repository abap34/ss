const std = @import("std");
const ast = @import("ast");
const build = @import("build.zig");

/// `page` is a contextual keyword. As an expression it denotes the current
/// page unless an enclosing parameter, lambda parameter, or `let`, or a
/// constant, function, or selected import of the module, binds that name.
/// Each such reference becomes the intrinsic current-page call named `page`,
/// so every later phase, including the static page capability check, treats
/// it like `current_page()`. Open imports are weaker than the keyword and never
/// bind it.
pub fn resolve(allocator: std.mem.Allocator, module: *ast.Module) !void {
    if (moduleBindsPage(module)) return;
    var resolver = Resolver{ .allocator = allocator };
    for (module.constants.items) |*constant| try resolver.expr(&constant.value, false);
    for (module.types.items) |*decl| for (decl.fields.items) |field| {
        if (field.default_value) |value| try resolver.expr(value, false);
    };
    for (module.functions.items) |*func| {
        const bound = bindsPage(func.params.items);
        for (func.params.items) |param| if (param.default_value) |value| try resolver.expr(value, bound);
        try resolver.statements(func.statements.items, bound, .sequential);
    }
    try resolver.statements(module.document_statements.items, false, .scheduled);
    for (module.pages.items) |*page| try resolver.statements(page.statements.items, false, .scheduled);
}

pub fn isKeyword(name: []const u8) bool {
    return std.mem.eql(u8, name, "page");
}

fn moduleBindsPage(module: *const ast.Module) bool {
    for (module.constants.items) |constant| if (isKeyword(constant.name)) return true;
    for (module.functions.items) |func| if (isKeyword(func.name)) return true;
    for (module.imports.items) |import| for (import.mode.selected) |item| {
        if (isKeyword(item.local())) return true;
    };
    return false;
}

fn bindsPage(params: []const ast.ParamDecl) bool {
    for (params) |param| if (isKeyword(param.name)) return true;
    return false;
}

const Resolver = struct {
    allocator: std.mem.Allocator,

    const Scope = enum {
        /// Page and document statements are scheduled: a `let` binds its name
        /// in the whole block.
        scheduled,
        /// Function and branch statements bind names for later statements.
        sequential,
    };

    fn statements(self: *Resolver, list: []ast.Statement, enclosing: bool, scope: Scope) anyerror!void {
        var bound = enclosing;
        if (scope == .scheduled) for (list) |stmt| {
            if (stmt.kind == .let_binding and isKeyword(stmt.kind.let_binding.name)) bound = true;
        };
        for (list) |*stmt| {
            var exprs = stmt.exprsMut();
            while (exprs.next()) |child| try self.expr(child, bound);
            var blocks = stmt.blocksMut();
            while (blocks.next()) |block| try self.statements(block, bound, .sequential);
            if (stmt.kind == .let_binding and isKeyword(stmt.kind.let_binding.name)) bound = true;
        }
    }

    fn expr(self: *Resolver, value: *ast.Expr, bound: bool) anyerror!void {
        switch (value.*) {
            .ident => |*ident| {
                if (bound or !isKeyword(ident.name)) return;
                const span = ident.name_span;
                var call = try build.call(self.allocator, "page", &.{}, span);
                call.call.callee.name_span = span;
                ident.deinit(self.allocator);
                value.* = call;
            },
            .lambda => |*lambda| {
                for (lambda.params.items) |param| if (param.default_value) |default| try self.expr(default, bound);
                try self.expr(lambda.body, bound or bindsPage(lambda.params.items));
            },
            else => {
                var children = value.childrenMut();
                while (children.next()) |child| try self.expr(child, bound);
            },
        }
    }
};
