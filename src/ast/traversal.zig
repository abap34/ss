const std = @import("std");

/// Structural traversal shared by the surface and the expanded trees.
///
/// Child enumeration is defined once per payload type, so an analysis whose
/// job is structural recursion handles only the variants it gives meaning to
/// and delegates the rest to `Expr.children` or `Expr.walk`. A new expression
/// variant only has to be described here; a new payload type that is not
/// described is a compile error.
pub fn Traversal(comptime Tree: type) type {
    return struct {
        const Expr = Tree.Expr;
        const Statement = Tree.Statement;

        /// Direct child expressions of one expression, in source order.
        pub fn ExprChildren(comptime Pointer: type) type {
            return struct {
                expr: Pointer,
                index: usize = 0,

                pub fn next(self: *@This()) ?Pointer {
                    const child = exprChild(Pointer, self.expr, self.index) orelse return null;
                    self.index += 1;
                    return child;
                }
            };
        }

        /// Direct child expressions of one statement, in source order.
        /// Nested statement lists are enumerated by `StatementBlocks`.
        pub fn StatementExprs(comptime Pointer: type) type {
            return struct {
                statement: Pointer,
                index: usize = 0,

                pub fn next(self: *@This()) ?ExprPointer(Pointer) {
                    const child = statementExpr(Pointer, self.statement, self.index) orelse return null;
                    self.index += 1;
                    return child;
                }
            };
        }

        /// Nested statement lists of one statement, in source order.
        pub fn StatementBlocks(comptime Pointer: type) type {
            return struct {
                statement: Pointer,
                index: usize = 0,

                pub fn next(self: *@This()) ?BlockSlice(Pointer) {
                    const block = statementBlock(Pointer, self.statement, self.index) orelse return null;
                    self.index += 1;
                    return block;
                }
            };
        }

        /// Visit `expr` and its descendants in pre-order. `visitor.enter(expr)`
        /// returns whether the children of `expr` are visited.
        pub fn walk(expr: *const Expr, visitor: anytype) anyerror!void {
            if (!try visitor.enter(expr)) return;
            var children = ExprChildren(*const Expr){ .expr = expr };
            while (children.next()) |child| try walk(child, visitor);
        }

        /// Like `walk`, but `visitor.enter` may rewrite the expression in
        /// place. Children are read after `enter` returns.
        pub fn walkMut(expr: *Expr, visitor: anytype) anyerror!void {
            if (!try visitor.enter(expr)) return;
            var children = ExprChildren(*Expr){ .expr = expr };
            while (children.next()) |child| try walkMut(child, visitor);
        }

        /// Walk every expression of `statements`, including nested blocks.
        pub fn walkStatements(statements: []const Statement, visitor: anytype) anyerror!void {
            for (statements) |*statement| {
                var exprs = StatementExprs(*const Statement){ .statement = statement };
                while (exprs.next()) |child| try walk(child, visitor);
                var blocks = StatementBlocks(*const Statement){ .statement = statement };
                while (blocks.next()) |block| try walkStatements(block, visitor);
            }
        }

        fn ExprPointer(comptime StatementPointer: type) type {
            return if (StatementPointer == *const Statement) *const Expr else *Expr;
        }

        fn BlockSlice(comptime StatementPointer: type) type {
            return if (StatementPointer == *const Statement) []const Statement else []Statement;
        }

        fn exprChild(comptime Pointer: type, expr: Pointer, index: usize) ?Pointer {
            return switch (expr.*) {
                inline else => |*payload| payloadChild(Pointer, payload, index),
            };
        }

        fn payloadChild(comptime Pointer: type, payload: anytype, index: usize) ?Pointer {
            const Payload = @typeInfo(@TypeOf(payload)).pointer.child;
            if (Payload == Tree.UnaryExpr or Payload == Tree.MemberExpr) {
                return if (index == 0) payload.target else null;
            }
            if (Payload == Tree.CallExpr or Payload == Tree.OperationExpr) {
                return item(Pointer, payload.args.items, index);
            }
            if (Payload == Tree.ApplyExpr) {
                return if (index == 0) payload.callee else item(Pointer, payload.args.items, index - 1);
            }
            if (Payload == Tree.LambdaExpr) {
                var remaining = index;
                for (payload.params.items) |param| {
                    const value = param.default_value orelse continue;
                    if (remaining == 0) return value;
                    remaining -= 1;
                }
                return if (remaining == 0) payload.body else null;
            }
            if (Payload == Tree.RecordExpr) {
                return if (index < payload.fields.items.len) &payload.fields.items[index].value else null;
            }
            if (Payload == Tree.RecordUpdateExpr) {
                if (index == 0) return payload.target;
                if (index - 1 < payload.fields.items.len) return &payload.fields.items[index - 1].value;
                return if (index - 1 == payload.fields.items.len) payload.operand else null;
            }
            if (Payload == Tree.PatchExpr) {
                return if (index < payload.fields.items.len) &payload.fields.items[index].value else null;
            }
            if (Payload == Tree.CoalesceExpr) {
                return switch (index) {
                    0 => payload.target,
                    1 => payload.fallback,
                    else => null,
                };
            }
            if (Payload == Tree.IdentifierExpr or Payload == Tree.BindingRefExpr or
                Payload == Tree.EnumCaseExpr or Payload == Tree.StringLiteral or
                Payload == Tree.HoleId or Payload == []const u8 or
                Payload == f32 or Payload == bool or Payload == void)
            {
                return null;
            }
            @compileError("child expressions are not described for " ++ @typeName(Payload));
        }

        fn statementExpr(comptime Pointer: type, statement: Pointer, index: usize) ?ExprPointer(Pointer) {
            const Result = ExprPointer(Pointer);
            return switch (statement.kind) {
                inline else => |*payload, tag| blk: {
                    const name = @tagName(tag);
                    if (comptime eql(name, "hole") or eql(name, "return_void")) break :blk null;
                    if (comptime eql(name, "return_expr") or eql(name, "expr_stmt")) break :blk if (index == 0) payload else null;
                    if (comptime eql(name, "let_binding")) break :blk if (index == 0) &payload.expr else null;
                    if (comptime eql(name, "constrain")) break :blk switch (index) {
                        0 => &payload.expr,
                        1 => optional(Result, &payload.replacement),
                        else => null,
                    };
                    if (comptime eql(name, "property_set")) break :blk switch (index) {
                        0 => &payload.target,
                        1 => &payload.value,
                        else => null,
                    };
                    if (comptime eql(name, "if_stmt") or eql(name, "show")) break :blk if (index == 0) &payload.condition else null;
                    @compileError("child expressions are not described for statement " ++ name);
                },
            };
        }

        fn statementBlock(comptime Pointer: type, statement: Pointer, index: usize) ?BlockSlice(Pointer) {
            return switch (statement.kind) {
                inline else => |*payload, tag| blk: {
                    const name = @tagName(tag);
                    if (comptime eql(name, "if_stmt")) break :blk switch (index) {
                        0 => payload.then_statements.items,
                        1 => payload.else_statements.items,
                        else => null,
                    };
                    if (comptime eql(name, "show")) break :blk if (index == 0) payload.statements.items else null;
                    break :blk null;
                },
            };
        }

        fn item(comptime Pointer: type, items: []Expr, index: usize) ?Pointer {
            return if (index < items.len) &items[index] else null;
        }

        fn optional(comptime Pointer: type, value: anytype) ?Pointer {
            return if (value.*) |*present| present else null;
        }

        fn eql(comptime left: []const u8, comptime right: []const u8) bool {
            return std.mem.eql(u8, left, right);
        }
    };
}
