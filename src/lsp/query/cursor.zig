const std = @import("std");
const ast = @import("ast");
const QueryBudget = @import("types.zig").QueryBudget;

pub const SourceNameKind = enum {
    import_spec,
    import_alias,
    callable_qualifier,
    callable_name,
    identifier,
    placement_reference,
    placement_page,
    type_name,
    type_parameter,
    member_name,
    record_field_name,
    record_update_path_segment,
    /// The `with` keyword of a base-less patch literal.
    patch_keyword,
    enum_name,
    enum_case_name,
};

pub const SourceNameTarget = struct {
    text: []const u8,
    kind: SourceNameKind,
    qualifier: ?[]const u8 = null,
    construction: ?ast.RecordExpr = null,
    patch: ?ast.PatchExpr = null,
    reference_offset: ?usize = null,
};

pub const RecordUpdatePathTarget = struct {
    target: ast.Expr,
    path: []const ast.RecordPathSegment,
    segment_index: usize,
};

pub const RecordUpdateCompletionTarget = struct {
    target: ast.Expr,
    path_prefix: []const ast.RecordPathSegment,
};

pub const MemberTarget = struct {
    target: ast.Expr,
    name: []const u8,
};

pub const LetBindingTarget = struct {
    expr: ast.Expr,
};

pub const QualifiedCallableRole = enum {
    qualifier,
    name,
};

pub const QualifiedCallableTarget = struct {
    qualifier: []const u8,
    name: []const u8,
    role: QualifiedCallableRole,
};

pub const CallableTarget = struct {
    callee: ast.CallableName,
    role: QualifiedCallableRole,
};

pub fn callableAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?CallableTarget {
    if (expired(budget)) return null;
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        if (callableInFields(budget, record.fields.items, offset)) |target| return target;
    }
    for (program.constants.items) |constant_decl| {
        if (expired(budget)) return null;
        if (callableInExpr(budget, constant_decl.value, offset)) |target| return target;
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        if (callableInStatements(budget, func.statements.items, offset)) |target| return target;
    }
    if (callableInStatements(budget, program.document_statements.items, offset)) |target| return target;
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (callableInStatements(budget, page.statements.items, offset)) |target| return target;
    }
    return null;
}

pub fn sourceNameAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?SourceNameTarget {
    if (expired(budget)) return null;
    for (program.imports.items) |import_decl| {
        if (expired(budget)) return null;
        if (spanContainsOffset(import_decl.spec_span, offset)) return .{
            .text = import_decl.spec,
            .kind = .import_spec,
        };
        for (import_decl.mode.selected) |item| {
            if (expired(budget)) return null;
            if (spanContainsOffset(item.span, offset)) return .{ .text = item.name, .kind = .identifier };
            if (item.alias_span) |span| if (spanContainsOffset(span, offset)) return .{ .text = item.local(), .kind = .identifier };
        }
        if (import_decl.alias_span) |alias_span| {
            if (spanContainsOffset(alias_span, offset)) return .{
                .text = import_decl.mode.alias orelse "",
                .kind = .import_alias,
            };
        }
    }
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        for (record.type_params.items) |parameter| {
            if (expired(budget)) return null;
            if (spanContainsOffset(parameter.span, offset)) return .{ .text = parameter.name, .kind = .type_parameter };
        }
        if (sourceNameInFields(budget, record.fields.items, offset)) |target| return target;
    }
    for (program.constants.items) |constant_decl| {
        if (expired(budget)) return null;
        if (sourceNameInType(budget, constant_decl.value_type, offset)) |target| return target;
        if (sourceNameInExpr(budget, constant_decl.value, offset)) |target| return target;
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        for (func.type_params.items) |parameter| {
            if (expired(budget)) return null;
            if (spanContainsOffset(parameter.span, offset)) return .{ .text = parameter.name, .kind = .type_parameter };
        }
        for (func.params.items) |param| {
            if (expired(budget)) return null;
            if (spanContainsOptional(param.name_span, offset)) return .{
                .text = param.name,
                .kind = .identifier,
            };
            if (sourceNameInType(budget, param.ty, offset)) |target| return target;
            if (param.default_value) |value| if (sourceNameInExpr(budget, value.*, offset)) |target| return target;
        }
        if (sourceNameInType(budget, func.result_type, offset)) |target| return target;
        if (sourceNameInStatements(budget, func.statements.items, offset)) |target| return target;
    }
    if (sourceNameInStatements(budget, program.document_statements.items, offset)) |target| return target;
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (sourceNameInStatements(budget, page.statements.items, offset)) |target| return target;
    }
    return null;
}

pub fn visibleTypeParameter(budget: ?QueryBudget, program: *const ast.Module, offset: usize, name: []const u8) ?ast.TypeParameter {
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        if (!spanContainsOffset(record.span, offset)) continue;
        for (record.type_params.items) |parameter| {
            if (expired(budget)) return null;
            if (std.mem.eql(u8, parameter.name, name)) return parameter;
        }
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        if (!spanContainsOffset(func.span, offset)) continue;
        for (func.type_params.items) |parameter| {
            if (expired(budget)) return null;
            if (std.mem.eql(u8, parameter.name, name)) return parameter;
        }
    }
    return null;
}

pub fn recordUpdatePathAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?RecordUpdatePathTarget {
    if (expired(budget)) return null;
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        if (recordUpdatePathInFields(budget, record.fields.items, offset)) |target| return target;
    }
    for (program.constants.items) |constant_decl| {
        if (expired(budget)) return null;
        if (recordUpdatePathInExpr(budget, constant_decl.value, offset)) |target| return target;
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        for (func.params.items) |param| {
            if (expired(budget)) return null;
            if (param.default_value) |default_value| {
                if (recordUpdatePathInExpr(budget, default_value.*, offset)) |target| return target;
            }
        }
        if (recordUpdatePathInStatements(budget, func.statements.items, offset)) |target| return target;
    }
    if (recordUpdatePathInStatements(budget, program.document_statements.items, offset)) |target| return target;
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (recordUpdatePathInStatements(budget, page.statements.items, offset)) |target| return target;
    }
    return null;
}

pub fn recordUpdateCompletionAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?RecordUpdateCompletionTarget {
    if (expired(budget)) return null;
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        if (recordUpdateCompletionInFields(budget, record.fields.items, offset)) |target| return target;
    }
    for (program.constants.items) |constant_decl| {
        if (expired(budget)) return null;
        if (recordUpdateCompletionInExpr(budget, constant_decl.value, offset)) |target| return target;
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        for (func.params.items) |param| {
            if (expired(budget)) return null;
            if (param.default_value) |default_value| {
                if (recordUpdateCompletionInExpr(budget, default_value.*, offset)) |target| return target;
            }
        }
        if (recordUpdateCompletionInStatements(budget, func.statements.items, offset)) |target| return target;
    }
    if (recordUpdateCompletionInStatements(budget, program.document_statements.items, offset)) |target| return target;
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (recordUpdateCompletionInStatements(budget, page.statements.items, offset)) |target| return target;
    }
    return null;
}

pub fn memberAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?MemberTarget {
    if (expired(budget)) return null;
    for (program.types.items) |record| {
        if (expired(budget)) return null;
        if (memberInFields(budget, record.fields.items, offset)) |target| return target;
    }
    for (program.constants.items) |constant_decl| {
        if (expired(budget)) return null;
        if (memberInExpr(budget, constant_decl.value, offset)) |target| return target;
    }
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        for (func.params.items) |param| {
            if (expired(budget)) return null;
            if (param.default_value) |default_value| {
                if (memberInExpr(budget, default_value.*, offset)) |target| return target;
            }
        }
        if (memberInStatements(budget, func.statements.items, offset)) |target| return target;
    }
    if (memberInStatements(budget, program.document_statements.items, offset)) |target| return target;
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (memberInStatements(budget, page.statements.items, offset)) |target| return target;
    }
    return null;
}

pub fn visibleLetBindingAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize, name: []const u8) ?LetBindingTarget {
    if (expired(budget)) return null;
    for (program.functions.items) |func| {
        if (expired(budget)) return null;
        if (!spanContainsOffset(func.span, offset)) continue;
        return visibleLetBindingInStatements(budget, func.statements.items, offset, name);
    }
    for (program.document_blocks.items) |block| {
        if (expired(budget)) return null;
        if (!spanContainsOffset(block.span, offset)) continue;
        const statements = program.document_statements.items[block.statement_start .. block.statement_start + block.statement_count];
        return visibleLetBindingInStatements(budget, statements, offset, name);
    }
    for (program.pages.items) |page| {
        if (expired(budget)) return null;
        if (!spanContainsOffset(page.span, offset)) continue;
        return visibleLetBindingInStatements(budget, page.statements.items, offset, name);
    }
    return null;
}

pub fn qualifiedCallableAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?QualifiedCallableTarget {
    if (expired(budget)) return null;
    const target = callableAt(budget, program, offset) orelse return null;
    const qualifier = target.callee.qualifier orelse return null;
    return .{
        .qualifier = qualifier,
        .name = target.callee.name,
        .role = target.role,
    };
}

pub fn qualifiedCallableQualifierForName(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?[]const u8 {
    if (expired(budget)) return null;
    const target = qualifiedCallableAt(budget, program, offset) orelse return null;
    if (target.role != .name) return null;
    return target.qualifier;
}

pub fn isQualifiedCallableQualifierAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) bool {
    if (expired(budget)) return false;
    const target = qualifiedCallableAt(budget, program, offset) orelse return false;
    return target.role == .qualifier;
}

pub fn isImportAliasAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) bool {
    if (expired(budget)) return false;
    for (program.imports.items) |import_decl| {
        if (expired(budget)) return false;
        const alias_span = import_decl.alias_span orelse continue;
        if (spanContainsOffset(alias_span, offset)) return true;
    }
    return false;
}

pub fn importSpecAt(budget: ?QueryBudget, program: *const ast.Module, offset: usize) ?[]const u8 {
    if (expired(budget)) return null;
    for (program.imports.items) |import_decl| {
        if (expired(budget)) return null;
        if (spanContainsOffset(import_decl.spec_span, offset)) return import_decl.spec;
    }
    return null;
}

fn callableInFields(budget: ?QueryBudget, fields: []const ast.FieldDecl, offset: usize) ?CallableTarget {
    if (expired(budget)) return null;
    for (fields) |field| {
        if (expired(budget)) return null;
        const default_value = field.default_value orelse continue;
        if (callableInExpr(budget, default_value.*, offset)) |target| return target;
    }
    return null;
}

fn sourceNameInFields(budget: ?QueryBudget, fields: []const ast.FieldDecl, offset: usize) ?SourceNameTarget {
    if (expired(budget)) return null;
    for (fields) |field| {
        if (expired(budget)) return null;
        if (sourceNameInType(budget, field.value_type, offset)) |target| return target;
        const default_value = field.default_value orelse continue;
        if (sourceNameInExpr(budget, default_value.*, offset)) |target| return target;
    }
    return null;
}

fn recordUpdatePathInFields(budget: ?QueryBudget, fields: []const ast.FieldDecl, offset: usize) ?RecordUpdatePathTarget {
    if (expired(budget)) return null;
    for (fields) |field| {
        if (expired(budget)) return null;
        const default_value = field.default_value orelse continue;
        if (recordUpdatePathInExpr(budget, default_value.*, offset)) |target| return target;
    }
    return null;
}

fn recordUpdateCompletionInFields(budget: ?QueryBudget, fields: []const ast.FieldDecl, offset: usize) ?RecordUpdateCompletionTarget {
    if (expired(budget)) return null;
    for (fields) |field| {
        if (expired(budget)) return null;
        const default_value = field.default_value orelse continue;
        if (recordUpdateCompletionInExpr(budget, default_value.*, offset)) |target| return target;
    }
    return null;
}

fn memberInFields(budget: ?QueryBudget, fields: []const ast.FieldDecl, offset: usize) ?MemberTarget {
    if (expired(budget)) return null;
    for (fields) |field| {
        if (expired(budget)) return null;
        const default_value = field.default_value orelse continue;
        if (memberInExpr(budget, default_value.*, offset)) |target| return target;
    }
    return null;
}

/// Search the statements whose span contains `offset`: first the names a
/// statement owns (`atStatement`), then its expressions and nested blocks.
fn StatementSearch(
    comptime T: type,
    comptime inExpr: fn (?QueryBudget, ast.Expr, usize) ?T,
    comptime atStatement: fn (?QueryBudget, ast.Statement, usize) ?T,
) type {
    return struct {
        fn statements(budget: ?QueryBudget, items: []const ast.Statement, offset: usize) ?T {
            if (expired(budget)) return null;
            for (items) |stmt| {
                if (expired(budget)) return null;
                if (!spanContainsOffset(stmt.span, offset)) continue;
                if (statement(budget, stmt, offset)) |target| return target;
            }
            return null;
        }

        fn statement(budget: ?QueryBudget, stmt: ast.Statement, offset: usize) ?T {
            if (expired(budget)) return null;
            if (atStatement(budget, stmt, offset)) |target| return target;
            var exprs = stmt.exprs();
            while (exprs.next()) |expr| if (inExpr(budget, expr.*, offset)) |target| return target;
            var blocks = stmt.blocks();
            while (blocks.next()) |block| if (statements(budget, block, offset)) |target| return target;
            return null;
        }
    };
}

fn noStatementTarget(comptime T: type) fn (?QueryBudget, ast.Statement, usize) ?T {
    return struct {
        fn find(_: ?QueryBudget, _: ast.Statement, _: usize) ?T {
            return null;
        }
    }.find;
}

const callableInStatements = StatementSearch(CallableTarget, callableInExpr, noStatementTarget(CallableTarget)).statements;
const sourceNameInStatements = StatementSearch(SourceNameTarget, sourceNameInExpr, sourceNameAtStatement).statements;
const recordUpdatePathInStatements = StatementSearch(RecordUpdatePathTarget, recordUpdatePathInExpr, noStatementTarget(RecordUpdatePathTarget)).statements;
const recordUpdateCompletionInStatements = StatementSearch(RecordUpdateCompletionTarget, recordUpdateCompletionInExpr, noStatementTarget(RecordUpdateCompletionTarget)).statements;
const memberInStatements = StatementSearch(MemberTarget, memberInExpr, memberAtStatement).statements;

fn visibleLetBindingInStatements(budget: ?QueryBudget, statements: []const ast.Statement, offset: usize, name: []const u8) ?LetBindingTarget {
    if (expired(budget)) return null;
    var best: ?LetBindingTarget = null;
    for (statements) |stmt| {
        if (expired(budget)) return null;
        if (stmt.span.start > offset) break;
        switch (stmt.kind) {
            .let_binding => |binding| {
                if (stmt.span.end <= offset and std.mem.eql(u8, binding.name, name)) {
                    best = .{ .expr = binding.expr };
                }
            },
            .if_stmt => |if_stmt| {
                if (spanContainsOffset(stmt.span, offset)) {
                    if (visibleLetBindingInStatements(budget, if_stmt.then_statements.items, offset, name)) |target| best = target;
                    if (visibleLetBindingInStatements(budget, if_stmt.else_statements.items, offset, name)) |target| best = target;
                }
            },
            else => {},
        }
    }
    return best;
}

fn sourceNameAtStatement(budget: ?QueryBudget, stmt: ast.Statement, offset: usize) ?SourceNameTarget {
    switch (stmt.kind) {
        .let_binding => |binding| {
            if (spanContainsOptional(binding.name_span, offset)) return .{
                .text = binding.name,
                .kind = .identifier,
            };
            if (binding.type_annotation) |annotation| return sourceNameInType(budget, annotation, offset);
        },
        .property_set => |property_set| if (pathSegmentAt(budget, property_set.path.items, offset)) |target| return .{
            .text = target.segment.name,
            .kind = .member_name,
        },
        else => {},
    }
    return null;
}

fn memberAtStatement(budget: ?QueryBudget, stmt: ast.Statement, offset: usize) ?MemberTarget {
    if (stmt.kind != .property_set) return null;
    const property_set = stmt.kind.property_set;
    const target = pathSegmentAt(budget, property_set.path.items, offset) orelse return null;
    // Only the first path segment is a member of the assignment target.
    if (target.index != 0) return null;
    return .{
        .target = property_set.target,
        .name = target.segment.name,
    };
}

fn callableInExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?CallableTarget {
    if (expired(budget)) return null;
    if (expr == .call) if (callableNameAt(expr.call.callee, offset)) |target| return target;
    var children = expr.children();
    while (children.next()) |child| if (callableInExpr(budget, child.*, offset)) |target| return target;
    return null;
}

fn sourceNameInType(budget: ?QueryBudget, ty: ast.Type, offset: usize) ?SourceNameTarget {
    if (expired(budget)) return null;
    for (ty.arguments) |argument| {
        if (sourceNameInType(budget, argument, offset)) |target| return target;
    }
    return switch (ty.kind) {
        .record, .parameter, .unresolved => if (spanContainsOptional(ty.type_name_span, offset)) .{
            .text = ty.type_name orelse "",
            .kind = .type_name,
        } else null,
        .enum_type => if (spanContainsOptional(ty.enum_name_span, offset)) .{
            .text = ty.enum_name orelse "",
            .kind = .type_name,
        } else null,
        .function => blk: {
            for (ty.fn_params) |param| {
                if (expired(budget)) return null;
                if (sourceNameInType(budget, param, offset)) |target| break :blk target;
            }
            if (ty.fn_result) |result| break :blk sourceNameInType(budget, result.*, offset);
            break :blk null;
        },
        .optional => if (ty.optional_child) |child| sourceNameInType(budget, child.*, offset) else null,
        else => null,
    };
}

fn sourceNameInExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?SourceNameTarget {
    if (expired(budget)) return null;
    if (sourceNameAtExpr(budget, expr, offset)) |target| return target;
    var children = expr.children();
    while (children.next()) |child| if (sourceNameInExpr(budget, child.*, offset)) |target| return target;
    return null;
}

/// Names that an expression owns itself, as opposed to names in its children.
fn sourceNameAtExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?SourceNameTarget {
    switch (expr) {
        .binding_ref => |ref| {
            const name = ref.ident.reference();
            const span = name.name_span orelse return null;
            if (spanContainsOffset(span, offset)) return .{ .text = name.name, .kind = .placement_reference, .reference_offset = span.start };
            if (spanContainsOptional(name.qualifier_span, offset)) return .{ .text = name.qualifier.?, .kind = .placement_page, .reference_offset = span.start };
        },
        .ident => |ident| {
            if (ident.reference().isQualified()) return sourceNameInCallable(ident.reference(), offset);
            if (spanContainsOptional(ident.name_span, offset)) return .{
                .text = ident.name,
                .kind = .identifier,
            };
        },
        .call => |call| {
            if (sourceNameInCallable(call.callee, offset)) |target| return target;
            for (call.type_args.items) |argument| {
                if (sourceNameInType(budget, argument, offset)) |target| return target;
            }
        },
        .lambda => |lambda| for (lambda.params.items) |param| {
            if (expired(budget)) return null;
            if (spanContainsOptional(param.name_span, offset)) return .{
                .text = param.name,
                .kind = .identifier,
            };
        },
        .member => |member| if (spanContainsOptional(member.name_span, offset)) return .{
            .text = member.name,
            .kind = .member_name,
            .qualifier = simpleIdentifierName(member.target.*),
        },
        .record => |record| {
            if (spanContainsOptional(record.type_name_span, offset)) return .{
                .text = record.type_name,
                .kind = .identifier,
            };
            for (record.type_args.items) |argument| {
                if (sourceNameInType(budget, argument, offset)) |target| return target;
            }
            for (record.fields.items) |field| {
                if (expired(budget)) return null;
                if (spanContainsOptional(field.name_span, offset)) return .{
                    .text = field.name,
                    .kind = .record_field_name,
                    .qualifier = record.type_name,
                    .construction = record,
                };
            }
        },
        .record_update => |update| if (pathSegmentNameAt(budget, update.fields.items, offset)) |target| return target,
        .patch => |literal| {
            if (spanContainsOffset(literal.keyword_span, offset)) return .{ .text = "with", .kind = .patch_keyword, .patch = literal };
            if (pathSegmentNameAt(budget, literal.fields.items, offset)) |target| return target;
        },
        .enum_case => |case| {
            if (spanContainsOptional(case.enum_name_span, offset)) return .{
                .text = case.enum_name,
                .kind = .enum_name,
            };
            if (spanContainsOptional(case.case_name_span, offset)) return .{
                .text = case.case_name,
                .kind = .enum_case_name,
            };
        },
        else => {},
    }
    return null;
}

fn pathSegmentNameAt(budget: ?QueryBudget, fields: []const ast.RecordUpdateFieldExpr, offset: usize) ?SourceNameTarget {
    for (fields) |field| {
        if (expired(budget)) return null;
        for (field.path.items) |segment| {
            if (spanContainsOffset(segment.span, offset)) return .{
                .text = segment.name,
                .kind = .record_update_path_segment,
            };
        }
    }
    return null;
}

/// The paths of `target with { … }` start at the target's type. Those of a
/// base-less `with { … }` start at the type it patches, so the patch itself
/// stands for its base.
fn recordUpdatePathInExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?RecordUpdatePathTarget {
    if (expired(budget)) return null;
    const body: ?struct { target: ast.Expr, fields: []const ast.RecordUpdateFieldExpr } = switch (expr) {
        .record_update => |update| .{ .target = update.target.*, .fields = update.fields.items },
        .patch => |literal| .{ .target = expr, .fields = literal.fields.items },
        else => null,
    };
    if (body) |found| for (found.fields) |field| {
        if (expired(budget)) return null;
        for (field.path.items, 0..) |segment, segment_index| {
            if (spanContainsOffset(segment.span, offset)) return .{
                .target = found.target,
                .path = field.path.items,
                .segment_index = segment_index,
            };
        }
    };
    var children = expr.children();
    while (children.next()) |child| if (recordUpdatePathInExpr(budget, child.*, offset)) |target| return target;
    return null;
}

fn recordUpdateCompletionInExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?RecordUpdateCompletionTarget {
    if (expired(budget)) return null;
    switch (expr) {
        .record_update => |update| {
            if (recordUpdateCompletionInExpr(budget, update.target.*, offset)) |target| return target;
            // `target with operand` has no entries to complete.
            if (update.operand) |operand| return recordUpdateCompletionInExpr(budget, operand.*, offset);
            return recordUpdateCompletionInBody(budget, update.target.*, update.fields.items, update.body_span, offset);
        },
        .patch => |literal| return recordUpdateCompletionInBody(budget, expr, literal.fields.items, literal.body_span, offset),
        else => {},
    }
    var children = expr.children();
    while (children.next()) |child| if (recordUpdateCompletionInExpr(budget, child.*, offset)) |target| return target;
    return null;
}

fn recordUpdateCompletionInBody(
    budget: ?QueryBudget,
    target: ast.Expr,
    fields: []const ast.RecordUpdateFieldExpr,
    body_span: ast.Span,
    offset: usize,
) ?RecordUpdateCompletionTarget {
    for (fields) |field| {
        if (expired(budget)) return null;
        for (field.path.items, 0..) |segment, segment_index| {
            if (expired(budget)) return null;
            if (spanContainsOffset(segment.span, offset)) return .{
                .target = target,
                .path_prefix = field.path.items[0..segment_index],
            };
        }
        if (spanContainsOffset(field.path_span, offset)) return .{
            .target = target,
            .path_prefix = field.path.items[0..(pathPrefixLengthAt(budget, field.path.items, offset) orelse return null)],
        };
        if (spanContainsOffset(field.value_span, offset)) {
            if (recordUpdateCompletionInExpr(budget, field.value, offset)) |found| return found;
            // At the end of a name the author may still be typing it.
            // After a finished literal or closing delimiter a new key can start.
            if (offset < field.value_span.end or field.value_unfinished or
                sourceNameInExpr(budget, field.value, offset) != null) return null;
        }
    }
    if (spanContainsOffset(body_span, offset)) return .{
        .target = target,
        .path_prefix = &.{},
    };
    return null;
}

fn pathPrefixLengthAt(budget: ?QueryBudget, path: []const ast.RecordPathSegment, offset: usize) ?usize {
    if (expired(budget)) return null;
    for (path, 0..) |segment, index| {
        if (expired(budget)) return null;
        if (offset <= segment.span.end) return index;
    }
    return path.len;
}

const PathSegmentTarget = struct {
    segment: ast.RecordPathSegment,
    index: usize,
};

fn pathSegmentAt(budget: ?QueryBudget, path: []const ast.RecordPathSegment, offset: usize) ?PathSegmentTarget {
    if (expired(budget)) return null;
    for (path, 0..) |segment, index| {
        if (expired(budget)) return null;
        if (spanContainsOffset(segment.span, offset)) return .{
            .segment = segment,
            .index = index,
        };
    }
    return null;
}

fn memberInExpr(budget: ?QueryBudget, expr: ast.Expr, offset: usize) ?MemberTarget {
    if (expired(budget)) return null;
    if (expr == .member) if (spanContainsOptional(expr.member.name_span, offset)) return .{
        .target = expr.member.target.*,
        .name = expr.member.name,
    };
    var children = expr.children();
    while (children.next()) |child| if (memberInExpr(budget, child.*, offset)) |target| return target;
    return null;
}

fn sourceNameInCallable(name: ast.CallableName, offset: usize) ?SourceNameTarget {
    if (name.qualifier_span) |qualifier_span| {
        if (spanContainsOffset(qualifier_span, offset)) return .{
            .text = name.qualifier orelse "",
            .kind = .callable_qualifier,
        };
    }
    const name_span = name.name_span orelse return null;
    if (spanContainsOffset(name_span, offset)) return .{
        .text = name.name,
        .kind = .callable_name,
        .qualifier = name.qualifier,
    };
    return null;
}

fn simpleIdentifierName(expr: ast.Expr) ?[]const u8 {
    return switch (expr) {
        .ident => |ident| ident.name,
        else => null,
    };
}

fn callableNameAt(name: ast.CallableName, offset: usize) ?CallableTarget {
    if (name.qualifier_span) |qualifier_span| {
        if (spanContainsOffset(qualifier_span, offset)) {
            return .{
                .callee = name,
                .role = .qualifier,
            };
        }
    }
    const name_span = name.name_span orelse return null;
    if (spanContainsOffset(name_span, offset)) {
        return .{
            .callee = name,
            .role = .name,
        };
    }
    return null;
}

fn spanContainsOffset(span: ast.Span, offset: usize) bool {
    return offset >= span.start and offset <= span.end;
}

fn spanContainsOptional(span: ?ast.Span, offset: usize) bool {
    return if (span) |value| spanContainsOffset(value, offset) else false;
}

fn expired(budget: ?QueryBudget) bool {
    return if (budget) |value| value.expired() else false;
}
