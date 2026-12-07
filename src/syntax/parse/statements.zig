//! Statements: bodies, expression statements, member assignments and
//! constraints.
const std = @import("std");
const ast = @import("ast").Surface;
const diagnostics = @import("../diagnostics.zig");
const scanner = @import("../scanner.zig");
const names = @import("../../language/names.zig");
const utils = @import("utils");
const source = utils.source;
const Statement = ast.Statement;
const Expr = ast.Expr;
const ConstraintDecl = ast.ConstraintDecl;
const parser = @import("../parse.zig");
const lexical_parser = @import("lexical.zig");
const Parser = parser.Parser;
const foundAt = parser.foundAt;
const pointSpan = parser.pointSpan;
const ParsedName = lexical_parser.ParsedName;

pub fn parseBodyStatements(self: *Parser) !std.ArrayList(Statement) {
    source.skipInlineSpaces(self.source, &self.pos);
    try self.expectLineBreakAfterHeader();
    return try self.parseStatementsUntilEnd(null);
}

pub fn parseStatementsUntilEnd(self: *Parser, stages: ?*?ast.StagesDecl) !std.ArrayList(Statement) {
    var statements = std.ArrayList(Statement).empty;
    errdefer {
        for (statements.items) |*stmt| stmt.deinit(self.allocator);
        statements.deinit(self.allocator);
    }

    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof()) {
        if (self.peekStandaloneKeyword("end")) {
            try self.consumeStandaloneKeyword("end");
            return statements;
        }
        const statement_start = self.pos;
        self.appendParsedStatement(&statements, stages) catch |err| {
            if (!self.recovering or err == error.OutOfMemory or err == error.Canceled) return err;
            var hole_statement = try self.makeHoleStatementForError(err, statement_start);
            var hole_statement_moved = false;
            errdefer if (!hole_statement_moved) hole_statement.deinit(self.allocator);
            try statements.append(self.allocator, hole_statement);
            hole_statement_moved = true;
            self.synchronizeStatement(statement_start);
            source.skipTriviaFrom(self.source, &self.pos);
            continue;
        };
        source.skipTriviaFrom(self.source, &self.pos);
    }
    if (self.recovering and self.unterminated_block_string) return statements;
    return self.fail(error.ExpectedEnd);
}

pub const StatementTerminator = enum {
    end,
    @"else",
};

pub const StatementBlock = struct {
    statements: std.ArrayList(Statement),
    terminator: StatementTerminator,
};

pub fn parseStatementsUntilElseOrEnd(self: *Parser) anyerror!StatementBlock {
    var statements = std.ArrayList(Statement).empty;
    errdefer {
        for (statements.items) |*stmt| stmt.deinit(self.allocator);
        statements.deinit(self.allocator);
    }

    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof()) {
        if (self.peekStandaloneKeyword("else")) {
            try self.consumeStandaloneKeyword("else");
            return .{ .statements = statements, .terminator = .@"else" };
        }
        if (self.peekStandaloneKeyword("end")) {
            try self.consumeStandaloneKeyword("end");
            return .{ .statements = statements, .terminator = .end };
        }
        const statement_start = self.pos;
        self.appendParsedStatement(&statements, null) catch |err| {
            if (!self.recovering or err == error.OutOfMemory or err == error.Canceled) return err;
            var hole_statement = try self.makeHoleStatementForError(err, statement_start);
            var hole_statement_moved = false;
            errdefer if (!hole_statement_moved) hole_statement.deinit(self.allocator);
            try statements.append(self.allocator, hole_statement);
            hole_statement_moved = true;
            self.synchronizeStatement(statement_start);
            source.skipTriviaFrom(self.source, &self.pos);
            continue;
        };
        source.skipTriviaFrom(self.source, &self.pos);
    }
    if (self.recovering and self.unterminated_block_string) return .{ .statements = statements, .terminator = .end };
    return self.fail(error.ExpectedEnd);
}

pub fn appendParsedStatement(self: *Parser, statements: *std.ArrayList(Statement), stages: ?*?ast.StagesDecl) anyerror!void {
    try self.checkCanceled();
    if (stages) |declaration| {
        if (self.peekKeyword("stages")) {
            if (declaration.* != null) return self.fail(error.DuplicateStagesDeclaration);
            declaration.* = try self.parseStages();
            return;
        }
    }
    var statement = try self.parseStatement();
    errdefer statement.deinit(self.allocator);
    try statements.append(self.allocator, statement);
}

pub fn parseStatement(self: *Parser) anyerror!Statement {
    try self.checkCanceled();
    source.skipTriviaFrom(self.source, &self.pos);
    const start = self.pos;

    if (try self.consumeKeyword("show")) {
        source.skipInlineSpaces(self.source, &self.pos);
        const condition_start = self.pos;
        var condition = try self.parseExpr();
        errdefer condition.deinit(self.allocator);
        const condition_span = ast.Span{ .start = condition_start, .end = self.pos };
        source.skipInlineSpaces(self.source, &self.pos);
        try self.expectLineBreakAfterHeader();
        const body = try self.parseStatementsUntilEnd(null);
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .show = .{
            .condition = condition,
            .condition_span = condition_span,
            .statements = body,
        } } };
    }
    if (self.peekKeyword("stages")) return self.failAt(start, error.InvalidStagesLocation);
    if (try self.consumeKeyword("if")) {
        var condition = try self.parseExpr();
        errdefer condition.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        try self.expectLineBreakAfterHeader();
        var then_block = try self.parseStatementsUntilElseOrEnd();
        errdefer {
            for (then_block.statements.items) |*statement| statement.deinit(self.allocator);
            then_block.statements.deinit(self.allocator);
        }
        var else_statements = std.ArrayList(Statement).empty;
        errdefer {
            for (else_statements.items) |*statement| statement.deinit(self.allocator);
            else_statements.deinit(self.allocator);
        }
        if (then_block.terminator == .@"else") {
            const else_block = try self.parseStatementsUntilElseOrEnd();
            else_statements = else_block.statements;
            if (else_block.terminator == .@"else") return self.fail(error.ExpectedEnd);
        }
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .if_stmt = .{
            .condition = condition,
            .then_statements = then_block.statements,
            .else_statements = else_statements,
        } } };
    }
    if (try self.consumeKeyword("return")) {
        if (self.atStatementBoundary()) {
            try self.consumeStatementTerminator();
            return .{ .span = .{ .start = start, .end = self.pos }, .kind = .return_void };
        }
        var expr = try self.parseExpr();
        errdefer expr.deinit(self.allocator);
        try self.consumeStatementTerminator();
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .return_expr = expr } };
    }
    if (try self.consumeKeyword("let")) {
        const name = try self.parseBindingNameWithSpan();
        errdefer self.allocator.free(name.text);
        var type_annotation: ?ast.Type = null;
        errdefer if (type_annotation) |*annotation| annotation.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == ':') {
            self.pos += 1;
            type_annotation = try self.parseTypeAnnotation();
        }
        source.skipTriviaFrom(self.source, &self.pos);
        try self.expectChar('=');
        var expr = try self.parseExpr();
        errdefer expr.deinit(self.allocator);
        try self.consumeStatementTerminator();
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .let_binding = .{ .name = name.text, .name_span = name.span, .type_annotation = type_annotation, .expr = expr } } };
    }
    if (self.consumeConstraintUpdateMarker()) {
        var decl = try self.parseConstraintUpdate();
        errdefer decl.deinit(self.allocator);
        try self.consumeStatementTerminator();
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .constrain = decl } };
    }
    if (self.consumeConstraintMarker()) {
        var decl = try self.parseConstraintAddition();
        errdefer decl.deinit(self.allocator);
        try self.consumeStatementTerminator();
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .constrain = decl } };
    }
    if (try self.parseMemberAssignmentStatement(start)) |stmt| {
        return stmt;
    }
    if (self.peekSimpleAssignment()) {
        return self.fail(error.AssignmentRequiresLet);
    }

    return try self.parseCallSugarStatement(start);
}

pub fn parseCallSugarStatement(self: *Parser, start: usize) !Statement {
    if (!self.eof() and !source.isIdentifierStart(self.source[self.pos])) {
        return self.parseExpressionStatement(start);
    }
    var name = try self.parseCallableName();
    var name_owned = true;
    errdefer if (name_owned) name.deinit(self.allocator);
    const name_end = self.pos;
    source.skipInlineSpaces(self.source, &self.pos);

    if (try self.startsExpressionAfterName(name, name_end)) {
        name.deinit(self.allocator);
        name_owned = false;
        self.pos = start;
        return self.parseExpressionStatement(start);
    }

    if (self.atStatementBoundary()) return self.failSpan(.{ .start = start, .end = start + name.name.len }, error.ZeroArgCallRequiresParens);

    const text = try self.parseLineTextLiteral();
    name_owned = false;
    var call = try self.makeUnaryStringCall(name, text);
    errdefer call.deinit(self.allocator);
    try self.consumeStatementTerminator();
    return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .expr_stmt = .{ .call = call } } };
}

pub fn startsExpressionAfterName(self: *Parser, name: ast.CallableName, name_end: usize) !bool {
    if (self.pos >= self.source.len) return false;
    if (self.source[self.pos] == '(' or self.source[self.pos] == '"' or
        source.startsWithAt(self.source, self.pos, "<<")) return true;
    var probe = self.*;
    if (try probe.parseTypeApplication()) |arguments| {
        var owned = arguments;
        for (owned.items) |*argument| argument.deinit(self.allocator);
        owned.deinit(self.allocator);
        return true;
    }
    // A bang callable cannot be a bare operand. Its remaining line is
    // therefore still a text argument, including leading operator marks.
    if (std.mem.endsWith(u8, name.name, "!")) return false;
    var continuation = self.pos;
    source.skipTriviaFrom(self.source, &continuation);
    if (self.peekCompositionOperatorAt(continuation) != null or source.startsWithAt(self.source, self.pos, "??")) return true;
    if (self.peekSelectionOperator('|') or self.peekSelectionOperator('&')) return true;
    // Keep spaced punctuation in line text. A member or optional operand
    // can use adjacent punctuation, parentheses, or a lexical binding.
    if (self.source[self.pos] == '~') return true;
    if (self.pos != name_end) return false;
    return switch (self.source[self.pos]) {
        '.', '?', '{' => true,
        else => false,
    };
}

pub fn parseExpressionStatement(self: *Parser, start: usize) !Statement {
    var expr = try self.parseExpr();
    errdefer expr.deinit(self.allocator);
    source.skipInlineSpaces(self.source, &self.pos);
    const expression_end = start + std.mem.trimEnd(u8, self.source[start..self.pos], " \t\r\n").len;
    const same_line = std.mem.indexOfScalar(u8, self.source[expression_end..self.pos], '\n') == null;
    // The page of a constraint is inferred from its endpoints, so a
    // registration page cannot be written before '~'.
    if (same_line and !self.eof() and self.source[self.pos] == '~') {
        return self.failSpan(.{ .start = self.pos, .end = self.pos + 1 }, error.ExplicitConstraintPage);
    }
    // A missing expression may leave its delimiter for an enclosing parser.
    // At statement level, recovery must consume it before trying again.
    if (self.pos == start) return self.fail(error.ExpectedExpression);
    try self.consumeStatementTerminator();
    return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .expr_stmt = expr } };
}

pub const PropertySetTarget = struct {
    target: Expr,
    path: std.ArrayList(ast.RecordPathSegment),
};

pub fn propertySetTargetFromMember(self: *Parser, target: Expr, member_name: ParsedName) !PropertySetTarget {
    var path = std.ArrayList(ast.RecordPathSegment).empty;
    errdefer {
        for (path.items) |*segment| segment.deinit(self.allocator);
        path.deinit(self.allocator);
    }
    var root = try self.clonePropertySetRoot(target, &path);
    errdefer root.deinit(self.allocator);
    try path.ensureUnusedCapacity(self.allocator, 1);
    path.appendAssumeCapacity(.{
        .name = try self.allocator.dupe(u8, member_name.text),
        .span = member_name.span,
    });
    return .{
        .target = root,
        .path = path,
    };
}

pub fn clonePropertySetRoot(self: *Parser, target: Expr, path: *std.ArrayList(ast.RecordPathSegment)) !Expr {
    return switch (target) {
        .member => |member| blk: {
            if (member.optional) break :blk try target.clone(self.allocator);
            var root = try self.clonePropertySetRoot(member.target.*, path);
            errdefer root.deinit(self.allocator);
            const span = member.name_span orelse return error.ExpectedMemberName;
            try path.ensureUnusedCapacity(self.allocator, 1);
            path.appendAssumeCapacity(.{
                .name = try self.allocator.dupe(u8, member.name),
                .span = span,
                .name_hole = member.name_hole,
            });
            break :blk root;
        },
        else => try target.clone(self.allocator),
    };
}

pub fn parseMemberAssignmentStatement(self: *Parser, start: usize) !?Statement {
    const saved = self.pos;
    var target = self.parseCallTargetExpr() catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        self.pos = saved;
        return null;
    };
    errdefer target.deinit(self.allocator);
    const spaced_member_candidate = switch (target) {
        .ident => |ident| if (ident.name_span) |span| self.pos > span.end else false,
        else => false,
    };

    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != '.') {
            target.deinit(self.allocator);
            self.pos = saved;
            return null;
        }
        if (spaced_member_candidate) {
            var probe = self.pos + 1;
            source.skipInlineSpaces(self.source, &probe);
            if (!scanner.scanIdentifier(self.source, &probe)) {
                target.deinit(self.allocator);
                self.pos = saved;
                return null;
            }
        }
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] == '\n' or source.lineCommentMarkerLength(self.source, self.pos) != null) {
            if (self.recovering) {
                const span = pointSpan(self.pos);
                const id = try self.addHole(.member_name, .member_name, span, error.ExpectedMemberName, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end));
                const missing_name: ParsedName = .{
                    .text = try self.allocator.dupe(u8, ""),
                    .span = span,
                };
                var missing_name_owned = true;
                errdefer if (missing_name_owned) self.allocator.free(missing_name.text);
                target = try self.makeMemberExpr(target, missing_name, id);
                missing_name_owned = false;
                try self.consumeStatementTerminator();
                return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .expr_stmt = target } };
            }
            return self.failAt(self.pos, error.ExpectedMemberName);
        }
        const member_name = try self.parseIdentifierWithSpan();
        errdefer self.allocator.free(member_name.text);
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '=' and (self.pos + 1 >= self.source.len or self.source[self.pos + 1] != '=')) {
            self.pos += 1;
            var value = try self.parseExpr();
            errdefer value.deinit(self.allocator);
            try self.consumeStatementTerminator();
            const property_target = try self.propertySetTargetFromMember(target, member_name);
            target.deinit(self.allocator);
            self.allocator.free(member_name.text);
            return .{ .span = .{ .start = start, .end = self.pos }, .kind = .{ .property_set = .{
                .target = property_target.target,
                .path = property_target.path,
                .value = value,
            } } };
        }
        target = try self.makeMemberExpr(target, member_name, null);
    }
}

pub fn parseConstraintValue(self: *Parser) !Expr {
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.atStatementBoundary()) {
        if (!self.recovering) return self.fail(error.ExpectedExpression);
        return self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
    }
    return self.parseExpr();
}

/// `~ e`: `e` is an ordinary expression typed as `Constraints`.
pub fn parseConstraintAddition(self: *Parser) !ConstraintDecl {
    var expr = try self.parseConstraintValue();
    errdefer expr.deinit(self.allocator);
    return .{ .action = .add, .expr = expr, .syntax = self.relationSyntax(expr) };
}

/// `~!~ m [== e]`: `m` is a member expression naming an anchor or a
/// dimension; `e` is parsed as the right operand of a comparison.
pub fn parseConstraintUpdate(self: *Parser) !ConstraintDecl {
    source.skipInlineSpaces(self.source, &self.pos);
    const target_start = self.pos;
    var target = try self.parsePostfixExpr(true);
    errdefer target.deinit(self.allocator);
    const target_span = self.trimExpressionSpan(target_start, self.pos);
    if (target != .member or target.member.optional) return self.failSpan(target_span, error.ExpectedConstraintMember);
    if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) {
        const syntax: ?ConstraintDecl.Syntax = if (endpointSpan(target)) |span| .{ .target = span } else null;
        return .{ .action = .update, .expr = target, .syntax = syntax };
    }
    try self.expectEqualityOperator();
    source.skipInlineSpaces(self.source, &self.pos);
    const replacement_start = self.pos;
    var replacement = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
        if (!self.recovering) return self.fail(error.ExpectedExpression);
        break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
    } else try self.parseConcatExpr();
    errdefer replacement.deinit(self.allocator);
    const replacement_span = self.trimExpressionSpan(replacement_start, self.pos);
    return .{
        .action = .update,
        .expr = target,
        .replacement = replacement,
        .syntax = self.relationSides(target, replacement, replacement_span),
    };
}

/// Record the source spans of `target == right` for source edits. The
/// relation remains an ordinary expression; these spans are only a view.
pub fn relationSyntax(self: *const Parser, expr: Expr) ?ConstraintDecl.Syntax {
    if (expr != .operation or expr.operation.operator != .eq or expr.operation.args.items.len != 2) return null;
    if (expr.operation.arg_spans.items.len != 2) return null;
    return self.relationSides(expr.operation.args.items[0], expr.operation.args.items[1], expr.operation.arg_spans.items[1]);
}

pub fn relationSides(self: *const Parser, target: Expr, right: Expr, right_span: ast.Span) ?ConstraintDecl.Syntax {
    const target_span = endpointSpan(target) orelse return null;
    // The leftmost operand of an additive chain is its endpoint; the rest
    // of the chain, including its first operator, is the offset text.
    var leftmost = right;
    while (leftmost == .operation and (leftmost.operation.operator == .add or leftmost.operation.operator == .sub) and
        leftmost.operation.args.items.len == 2) leftmost = leftmost.operation.args.items[0];
    if (endpointSpan(leftmost)) |source_span| {
        if (source_span.start != right_span.start or source_span.end > right_span.end) return null;
        var offset_start = source_span.end;
        source.skipInlineSpaces(self.source, &offset_start);
        return .{
            .target = target_span,
            .source = source_span,
            .offset = if (offset_start < right_span.end) .{ .start = offset_start, .end = right_span.end } else null,
        };
    }
    // A dimension can equal a plain number expression.
    if (!isDimensionName(target.member.name) or right_span.start >= right_span.end) return null;
    return .{ .target = target_span, .offset = right_span };
}

/// The span of `root.path.member` when the member names an anchor or a
/// dimension.
pub fn endpointSpan(expr: Expr) ?ast.Span {
    if (expr != .member or expr.member.optional) return null;
    const name = expr.member.name;
    if (names.parseAnchorName(name) == null and !isDimensionName(name)) return null;
    const end = (expr.member.name_span orelse return null).end;
    var root = expr.member.target.*;
    while (root == .member and !root.member.optional) root = root.member.target.*;
    if (root != .ident) return null;
    const start = (root.ident.name_span orelse return null).start;
    return .{ .start = start, .end = end };
}

pub fn isDimensionName(name: []const u8) bool {
    return std.mem.eql(u8, name, "width") or std.mem.eql(u8, name, "height");
}
