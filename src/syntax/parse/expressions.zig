//! Expressions: binary operators by precedence, postfix forms, patches,
//! arguments, primary expressions and lambdas.
const std = @import("std");
const ast = @import("ast").Surface;
const diagnostics = @import("../diagnostics.zig");
const scanner = @import("../scanner.zig");
const utils = @import("utils");
const source = utils.source;
const Expr = ast.Expr;
const parser = @import("../parse.zig");
const lexical_parser = @import("lexical.zig");
const Parser = parser.Parser;
const foundAt = parser.foundAt;
const pointSpan = parser.pointSpan;
const ParsedName = lexical_parser.ParsedName;

pub fn parseExpr(self: *Parser) anyerror!Expr {
    try self.checkCanceled();
    return self.parseCompositionExpr();
}

pub const CompositionOperator = enum {
    horizontal,
    vertical,
    equal_horizontal,
    equal_vertical,

    fn equal(self: CompositionOperator) bool {
        return self == .equal_horizontal or self == .equal_vertical;
    }

    fn spelling(self: CompositionOperator) []const u8 {
        return switch (self) {
            .horizontal => "||",
            .vertical => "//",
            .equal_horizontal => "|=|",
            .equal_vertical => "/=/",
        };
    }

    fn mixedMessage(first: CompositionOperator, second: CompositionOperator) []const u8 {
        inline for (comptime std.meta.tags(CompositionOperator)) |a| {
            inline for (comptime std.meta.tags(CompositionOperator)) |b| {
                if (first == a and second == b) return comptime std.fmt.comptimePrint("mixed '{s}' and '{s}' compositions require parentheses; write 'a {s} (b {s} c)' or '(a {s} b) {s} c'", .{ a.spelling(), b.spelling(), a.spelling(), b.spelling(), a.spelling(), b.spelling() });
            }
        }
        unreachable;
    }
};

pub fn peekCompositionOperator(self: *const Parser) ?CompositionOperator {
    return self.peekCompositionOperatorAt(self.pos);
}

pub fn peekCompositionOperatorAt(self: *const Parser, pos: usize) ?CompositionOperator {
    if (source.startsWithAt(self.source, pos, "|=|")) return .equal_horizontal;
    if (source.startsWithAt(self.source, pos, "/=/")) return .equal_vertical;
    if (source.startsWithAt(self.source, pos, "||")) return .horizontal;
    if (source.startsWithAt(self.source, pos, "//")) return .vertical;
    return null;
}

pub fn parseCompositionExpr(self: *Parser) anyerror!Expr {
    source.skipInlineSpaces(self.source, &self.pos);
    const left_start = self.pos;
    var left = try self.parseOrExpr();
    errdefer left.deinit(self.allocator);
    var direction: ?CompositionOperator = null;
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        const boundary = self.pos;
        source.skipTriviaFrom(self.source, &self.pos);
        const operator = self.peekCompositionOperator() orelse {
            // Newlines separate statements unless the next token continues
            // this composition. Do not consume the following statement.
            self.pos = boundary;
            return left;
        };
        const operator_span = ast.Span{ .start = self.pos, .end = self.pos + @as(usize, if (operator.equal()) 3 else 2) };
        if (direction != null and direction.? != operator) {
            if (self.recovering) try self.skipMixedCompositionTail();
            const err = self.failSpan(operator_span, error.MixedCompositionDirections);
            self.error_detail = CompositionOperator.mixedMessage(direction.?, operator);
            return err;
        }
        const first = direction == null;
        direction = operator;
        const left_span = self.trimExpressionSpan(left_start, self.pos);
        self.pos = operator_span.end;
        source.skipTriviaFrom(self.source, &self.pos);
        const right_start = self.pos;
        var right = try self.parseCompositionOperand();
        errdefer right.deinit(self.allocator);
        if (operator.equal() and !first) {
            // Only this unparenthesized chain is extended. Nested input
            // groups remain separate children, even with the same mode.
            try left.operation.args.ensureUnusedCapacity(self.allocator, 1);
            try left.operation.arg_spans.ensureUnusedCapacity(self.allocator, 1);
            left.operation.args.appendAssumeCapacity(right);
            left.operation.arg_spans.appendAssumeCapacity(self.trimExpressionSpan(right_start, self.pos));
        } else {
            left = try self.makeCompositionCall(operator, operator_span, &.{ left, right }, &.{ left_span, self.trimExpressionSpan(right_start, self.pos) });
        }
    }
}

pub fn skipMixedCompositionTail(self: *Parser) !void {
    // Consume the rest of this expression before statement recovery, so
    // multiline operands do not become unrelated statement diagnostics.
    while (self.peekCompositionOperator()) |operator| {
        self.pos += if (operator.equal()) @as(usize, 3) else 2;
        const operator_end = self.pos;
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof() or self.startsKeyword()) {
            self.pos = operator_end;
            return;
        }
        var discarded = self.parseCompositionOperand() catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return,
        };
        discarded.deinit(self.allocator);
        const boundary = self.pos;
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.peekCompositionOperator() == null) {
            self.pos = boundary;
            return;
        }
    }
}

pub fn parseCompositionOperand(self: *Parser) !Expr {
    if (self.eof() or self.source[self.pos] == ';' or self.source[self.pos] == ',' or
        self.source[self.pos] == ')' or self.source[self.pos] == '}' or
        self.source[self.pos] == '~' or self.startsKeyword())
    {
        if (self.recovering) return self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
        return self.fail(error.ExpectedExpression);
    }
    return self.parseOrExpr();
}

/// Whether a keyword that cannot begin an expression starts here.
pub fn startsKeyword(self: *const Parser) bool {
    var end = self.pos;
    if (!scanner.scanIdentifier(self.source, &end)) return false;
    const word = self.source[self.pos..end];
    return scanner.isKeyword(word) and !std.mem.eql(u8, word, "not") and !self.startsPatchLiteral();
}

/// Whether a base-less patch literal `with { ... }` starts here.
pub fn startsPatchLiteral(self: *const Parser) bool {
    var probe = self.pos;
    if (!scanner.consumeKeywordNoTrivia(self.source, &probe, "with")) return false;
    source.skipTriviaFrom(self.source, &probe);
    return probe < self.source.len and self.source[probe] == '{';
}

/// Logical operators bind weaker than selections and comparisons and
/// stronger than composition: `or` < `and` < `not` < `|`.
pub fn parseOrExpr(self: *Parser) anyerror!Expr {
    return self.parseLogicalExpr("or", .logical_or);
}

pub fn parseAndExpr(self: *Parser) anyerror!Expr {
    return self.parseLogicalExpr("and", .logical_and);
}

pub fn parseLogicalExpr(self: *Parser, comptime keyword: []const u8, comptime operation: ast.Operator) anyerror!Expr {
    var left = if (operation == .logical_or) try self.parseAndExpr() else try self.parseNotExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        const operator_start = self.pos;
        if (!self.consumeKeywordNoTrivia(keyword)) return left;
        source.skipInlineSpaces(self.source, &self.pos);
        var right = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
            if (!self.recovering) return self.fail(error.ExpectedExpression);
            break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
        } else if (operation == .logical_or) try self.parseAndExpr() else try self.parseNotExpr();
        errdefer right.deinit(self.allocator);
        left = try self.makeOperation(operation, &.{ left, right }, .{ .start = operator_start, .end = operator_start + keyword.len });
    }
}

pub fn parseNotExpr(self: *Parser) anyerror!Expr {
    try self.checkCanceled();
    source.skipInlineSpaces(self.source, &self.pos);
    const operator_start = self.pos;
    if (!self.consumeKeywordNoTrivia("not")) return self.parseSelectionUnionExpr();
    source.skipInlineSpaces(self.source, &self.pos);
    var operand = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
        if (!self.recovering) return self.fail(error.ExpectedExpression);
        break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
    } else try self.parseNotExpr();
    errdefer operand.deinit(self.allocator);
    return self.makeOperation(.logical_not, &.{operand}, .{ .start = operator_start, .end = operator_start + "not".len });
}

pub fn trimExpressionSpan(self: *const Parser, start: usize, end: usize) ast.Span {
    var trimmed_end = end;
    while (trimmed_end > start and source.isInlineSpace(self.source[trimmed_end - 1])) trimmed_end -= 1;
    return .{ .start = start, .end = trimmed_end };
}

pub fn makeCompositionCall(self: *Parser, operator: CompositionOperator, operator_span: ast.Span, operands: []const Expr, spans: []const ast.Span) !Expr {
    var result = try self.makeOperation(switch (operator) {
        .horizontal => .horizontal,
        .vertical => .vertical,
        .equal_horizontal => .equal_horizontal,
        .equal_vertical => .equal_vertical,
    }, operands, operator_span);
    errdefer result.operation.args.deinit(self.allocator);
    try result.operation.arg_spans.appendSlice(self.allocator, spans);
    return result;
}

pub fn peekSelectionOperator(self: *const Parser, operator: u8) bool {
    if (self.pos >= self.source.len or self.source[self.pos] != operator) return false;
    return operator != '|' or (self.peekCompositionOperator() == null and
        !source.startsWithAt(self.source, self.pos, "|->"));
}

pub fn parseSelectionUnionExpr(self: *Parser) anyerror!Expr {
    return self.parseSelectionExpr('|', .selection_union);
}

pub fn parseSelectionIntersectionExpr(self: *Parser) anyerror!Expr {
    return self.parseSelectionExpr('&', .selection_intersection);
}

pub fn parseSelectionExpr(self: *Parser, comptime operator: u8, comptime operation: ast.Operator) anyerror!Expr {
    var left = if (operator == '|') try self.parseSelectionIntersectionExpr() else try self.parseComparisonExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.peekSelectionOperator(operator)) return left;
        const operator_start = self.pos;
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        var right = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
            if (!self.recovering) return self.fail(error.ExpectedExpression);
            break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
        } else if (operator == '|') try self.parseSelectionIntersectionExpr() else try self.parseComparisonExpr();
        errdefer right.deinit(self.allocator);
        left = try self.makeOperation(operation, &.{ left, right }, .{ .start = operator_start, .end = operator_start + 1 });
    }
}

pub fn parseComparisonExpr(self: *Parser) anyerror!Expr {
    source.skipInlineSpaces(self.source, &self.pos);
    const left_start = self.pos;
    var left = try self.parseCoalesceExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        const operators = .{ "==", "!=", "<=", ">=", "<", ">" };
        const comparison_ops = .{ ast.Operator.eq, .ne, .le, .ge, .lt, .gt };
        var matched = false;
        inline for (operators, comparison_ops) |operator, operation| {
            if (!matched and source.startsWithAt(self.source, self.pos, operator)) {
                const left_span = self.trimExpressionSpan(left_start, self.pos);
                const operator_start = self.pos;
                self.pos += operator.len;
                source.skipInlineSpaces(self.source, &self.pos);
                const right_start = self.pos;
                var right = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
                    if (!self.recovering) return self.fail(error.ExpectedExpression);
                    break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
                } else try self.parseCoalesceExpr();
                errdefer right.deinit(self.allocator);
                // Operand spans let a constraint statement locate the
                // sides of its relation, including inside parentheses.
                var spans = std.ArrayList(ast.Span).empty;
                errdefer spans.deinit(self.allocator);
                try spans.appendSlice(self.allocator, &.{ left_span, self.trimExpressionSpan(right_start, self.pos) });
                left = try self.makeOperation(operation, &.{ left, right }, .{ .start = operator_start, .end = operator_start + operator.len });
                left.operation.arg_spans = spans;
                matched = true;
            }
        }
        if (!matched) return left;
    }
}

/// `a ?? b` is right-associative and binds weaker than `++` and stronger
/// than comparisons: `a ?? b ++ c` is `a ?? (b ++ c)`, `c + a ?? b` is
/// `(c + a) ?? b`, `a ?? b ?? c` is `a ?? (b ?? c)` and `a ?? b == c` is
/// `(a ?? b) == c`.
pub fn parseCoalesceExpr(self: *Parser) anyerror!Expr {
    var left = try self.parseConcatExpr();
    errdefer left.deinit(self.allocator);
    source.skipInlineSpaces(self.source, &self.pos);
    if (!source.startsWithAt(self.source, self.pos, "??")) return left;
    self.pos += 2;
    source.skipInlineSpaces(self.source, &self.pos);
    var fallback = if (self.atStatementBoundary() or source.lineCommentMarkerLength(self.source, self.pos) != null) blk: {
        if (!self.recovering) return self.fail(error.ExpectedExpression);
        break :blk try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
    } else try self.parseCoalesceExpr();
    errdefer fallback.deinit(self.allocator);
    return self.makeCoalesceExpr(left, fallback);
}

pub fn parseConcatExpr(self: *Parser) anyerror!Expr {
    var left = try self.parseAddSubExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "++")) return left;
        const operator_start = self.pos;
        self.pos += 2;
        var right = try self.parseAddSubExpr();
        errdefer right.deinit(self.allocator);
        left = try self.makeOperation(.concat, &.{ left, right }, .{ .start = operator_start, .end = operator_start + 2 });
    }
}

pub fn parseAddSubExpr(self: *Parser) anyerror!Expr {
    var left = try self.parseMulDivExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof()) return left;
        if (source.startsWithAt(self.source, self.pos, "++")) return left;
        const op = self.source[self.pos];
        if (op != '+' and op != '-') return left;
        const operator_start = self.pos;
        self.pos += 1;
        var right = try self.parseMulDivExpr();
        errdefer right.deinit(self.allocator);
        left = try self.makeOperation(if (op == '+') .add else .sub, &.{ left, right }, .{ .start = operator_start, .end = operator_start + 1 });
    }
}

pub fn parseMulDivExpr(self: *Parser) anyerror!Expr {
    var left = try self.parseUnaryExpr();
    errdefer left.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof()) return left;
        if (source.startsWithAt(self.source, self.pos, "//") or source.startsWithAt(self.source, self.pos, "/=/")) return left;
        const op = self.source[self.pos];
        if (op != '*' and op != '/') return left;
        const operator_start = self.pos;
        self.pos += 1;
        var right = try self.parseUnaryExpr();
        errdefer right.deinit(self.allocator);
        left = try self.makeOperation(if (op == '*') .mul else .div, &.{ left, right }, .{ .start = operator_start, .end = operator_start + 1 });
    }
}

pub fn parseUnaryExpr(self: *Parser) anyerror!Expr {
    return self.parseUnaryExprWith(true);
}

/// The operand of `e with p` stops before the next `with`, so `with`
/// associates to the left: `t with p with q` is `(t with p) with q`.
pub fn parseUnaryExprWith(self: *Parser, allow_with: bool) anyerror!Expr {
    try self.checkCanceled();
    source.skipInlineSpaces(self.source, &self.pos);
    if (!self.eof() and self.source[self.pos] == '&') {
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        const name = try self.parseQualifiedTypeNameWithSpan();
        return .{ .binding_ref = .{ .ident = .{ .name = name.text, .name_span = name.span } } };
    }
    if (!self.eof() and self.source[self.pos] == '*') {
        self.pos += 1;
        const operand = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(operand);
        operand.* = try self.parseUnaryExprWith(allow_with);
        return .{ .dereference = .{ .target = operand } };
    }
    if (!self.eof() and self.source[self.pos] == '!' and !source.startsWithAt(self.source, self.pos, "!=")) {
        // '!' only marks placing functions; negation is spelled `not`.
        return self.failSpan(.{ .start = self.pos, .end = self.pos + 1 }, error.PrefixBangNegation);
    }
    if (!self.eof() and self.source[self.pos] == '-') {
        const operator_start = self.pos;
        self.pos += 1;
        var arg = try self.parseUnaryExprWith(allow_with);
        errdefer arg.deinit(self.allocator);
        return self.makeOperation(.neg, &.{arg}, .{ .start = operator_start, .end = operator_start + 1 });
    }
    return self.parsePostfixExpr(allow_with);
}

pub fn parsePostfixExpr(self: *Parser, allow_with: bool) anyerror!Expr {
    var expr = try self.parsePrimaryExpr();
    errdefer expr.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof()) return expr;
        if (allow_with and self.consumeKeywordNoTrivia("with")) {
            expr = try self.parseRecordUpdateAfterTarget(expr);
            continue;
        }
        if (source.startsWithAt(self.source, self.pos, "?.")) {
            self.pos += 1;
            expr = try self.parseMemberExprAfterTarget(expr);
            expr.member.optional = true;
            continue;
        }
        if (source.startsWithAt(self.source, self.pos, "??")) return expr;
        switch (self.source[self.pos]) {
            '(' => expr = try self.parseApplyAfterCallee(expr),
            '.' => expr = try self.parseMemberExprAfterTarget(expr),
            '?' => {
                self.pos += 1;
                expr = try self.makeOptionalCheckExpr(expr);
            },
            else => return expr,
        }
    }
}

/// `target with { entries }` or `target with operand`.
/// The caller keeps `target_expr` when this fails.
pub fn parseRecordUpdateAfterTarget(self: *Parser, target_expr: Expr) !Expr {
    const target = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(target);

    var probe = self.pos;
    source.skipTriviaFrom(self.source, &probe);
    if (probe >= self.source.len or self.source[probe] != '{') {
        self.pos = probe;
        const operand_start = self.pos;
        const operand = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(operand);
        operand.* = try self.parseUnaryExprWith(false);
        target.* = target_expr;
        return .{ .record_update = .{
            .target = target,
            .fields = .empty,
            .body_span = self.trimExpressionSpan(operand_start, self.pos),
            .operand = operand,
        } };
    }
    const body = try self.parsePatchBody();
    target.* = target_expr;
    return .{ .record_update = .{
        .target = target,
        .fields = body.fields,
        .body_span = body.span,
    } };
}

/// A base-less `with { entries }`; the `with` keyword is at `keyword_start`.
pub fn parsePatchLiteral(self: *Parser, keyword_start: usize) anyerror!Expr {
    const keyword_span: ast.Span = .{ .start = keyword_start, .end = keyword_start + "with".len };
    const body = try self.parsePatchBody();
    return .{ .patch = .{ .keyword_span = keyword_span, .fields = body.fields, .body_span = body.span } };
}

pub const PatchBody = struct {
    fields: std.ArrayList(ast.RecordUpdateFieldExpr),
    span: ast.Span,

    fn deinit(self: *PatchBody, allocator: std.mem.Allocator) void {
        for (self.fields.items) |*field| field.deinit(allocator);
        self.fields.deinit(allocator);
    }
};

/// `{ path = value, path with patch, ... }`. A comma or a line break
/// separates the entries; see `skipFieldSeparator`.
pub fn parsePatchBody(self: *Parser) anyerror!PatchBody {
    try self.expectChar('{');
    const body_start = self.pos;
    var fields = std.ArrayList(ast.RecordUpdateFieldExpr).empty;
    errdefer {
        for (fields.items) |*field| field.deinit(self.allocator);
        fields.deinit(self.allocator);
    }

    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof() and !self.peekChar('}')) {
        try fields.ensureUnusedCapacity(self.allocator, 1);
        const path_start = self.pos;
        var path = std.ArrayList(ast.RecordPathSegment).empty;
        // `fields` owns the path once the entry is appended.
        var path_owned = true;
        errdefer if (path_owned) {
            for (path.items) |*segment| segment.deinit(self.allocator);
            path.deinit(self.allocator);
        };
        try path.ensureUnusedCapacity(self.allocator, 1);
        path.appendAssumeCapacity(try self.parseRecordPathSegment());
        while (true) {
            source.skipInlineSpaces(self.source, &self.pos);
            if (self.eof() or self.source[self.pos] != '.') break;
            self.pos += 1;
            source.skipInlineSpaces(self.source, &self.pos);
            try path.ensureUnusedCapacity(self.allocator, 1);
            path.appendAssumeCapacity(try self.parseRecordPathSegment());
        }
        const path_span: ast.Span = .{ .start = path_start, .end = self.pos };
        source.skipInlineSpaces(self.source, &self.pos);
        const ParsedRecordUpdateValue = struct {
            expr: Expr,
            span: ast.Span,
            unfinished: bool,
        };
        var op: ast.RecordUpdateFieldExpr.Op = .set;
        const assigns = !self.eof() and self.source[self.pos] == '=' and !source.startsWithAt(self.source, self.pos, "==");
        const applies = !assigns and self.consumeKeywordNoTrivia("with");
        if (applies) op = .apply;
        const value: ParsedRecordUpdateValue = if (assigns or applies) blk: {
            if (assigns) self.pos += 1;
            // `path with { entries }` reads its body as a base-less patch.
            if (applies) {
                var probe = self.pos;
                source.skipTriviaFrom(self.source, &probe);
                if (probe < self.source.len and self.source[probe] == '{') {
                    const literal = try self.parsePatchLiteral(self.pos - "with".len);
                    break :blk .{ .expr = literal, .span = .{ .start = probe, .end = self.pos }, .unfinished = false };
                }
            }
            const value_start = self.pos;
            const hole_count = if (self.holes) |holes| holes.holes.items.len else 0;
            const parsed_value = try self.parseExpr();
            const span = self.trimExpressionSpan(value_start, self.pos);
            // A trailing operand or member that is still missing belongs to
            // the value, including the whitespace where it can be typed.
            const new_holes = if (self.holes) |holes| holes.holes.items[hole_count..] else &.{};
            const unfinished = new_holes.len != 0 and new_holes[new_holes.len - 1].span.start >= span.end;
            break :blk .{
                .expr = parsed_value,
                .span = if (unfinished) .{ .start = value_start, .end = self.pos } else span,
                .unfinished = unfinished,
            };
        } else blk: {
            if (!self.recovering) return self.fail(error.ExpectedPunctuation);
            const span = pointSpan(self.pos);
            _ = try self.addHole(.record_field_path, .record_field_path, span, error.ExpectedPunctuation, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end));
            break :blk .{
                .expr = try self.makeHoleExpr(.expr, .expression, span, error.ExpectedExpression, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end)),
                .span = span,
                .unfinished = true,
            };
        };
        fields.appendAssumeCapacity(.{
            .path = path,
            .path_span = path_span,
            .op = op,
            .value = value.expr,
            .value_span = value.span,
            .value_unfinished = value.unfinished,
        });
        path_owned = false;
        if (self.recovering and fields.items[fields.items.len - 1].value == .hole) {
            var close_probe = self.pos;
            source.skipTriviaFrom(self.source, &close_probe);
            if (close_probe >= self.source.len or self.source[close_probe] == '}') {
                self.pos = close_probe;
                break;
            }
            const before_recovery_skip = self.pos;
            source.skipTriviaFrom(self.source, &self.pos);
            if (!self.eof() and self.source[self.pos] == ',') {
                self.pos += 1;
                source.skipTriviaFrom(self.source, &self.pos);
                continue;
            }
            if (self.pos != before_recovery_skip) continue;
            break;
        }
        try skipFieldSeparator(self, value.span.end);
    }
    const body_end = self.pos;
    if (self.eof() or !self.peekChar('}')) {
        if (!self.recovering) return self.fail(error.ExpectedPunctuation);
    } else {
        try self.expectChar('}');
    }
    return .{ .fields = fields, .span = .{ .start = body_start, .end = body_end } };
}

pub fn parseRecordPathSegment(self: *Parser) !ast.RecordPathSegment {
    if (!self.recovering or (!self.eof() and source.isIdentifierStart(self.source[self.pos]))) {
        const name = try self.parseIdentifierWithSpan();
        return .{ .name = name.text, .span = name.span };
    }
    const span = pointSpan(self.pos);
    const line = source.lineAt(self.source, self.pos);
    const id = try self.addHole(.record_field_path, .record_field_path, span, error.ExpectedIdentifier, foundAt(self.source, self.pos, line.span.end));
    return .{
        .name = try self.allocator.dupe(u8, ""),
        .span = span,
        .name_hole = id,
    };
}

pub fn parseApplyAfterCallee(self: *Parser, expr: Expr) !Expr {
    const callee = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(callee);
    callee.* = expr;
    var parsed = try self.parseArguments(.inline_only);
    return .{ .apply = .{ .callee = callee, .args = parsed.args, .arg_spans = parsed.spans, .arg_names = parsed.takeNames() } };
}

pub const ParsedArguments = struct {
    args: std.ArrayList(Expr) = .empty,
    spans: std.ArrayList(ast.Span) = .empty,
    names: ast.ArgumentNames = .{},

    fn deinit(self: *ParsedArguments, allocator: std.mem.Allocator) void {
        for (self.args.items) |*arg| arg.deinit(allocator);
        self.args.deinit(allocator);
        self.spans.deinit(allocator);
        self.names.deinit(allocator);
    }

    /// Takes ownership of `expr` and `name` once the argument is stored.
    fn append(self: *ParsedArguments, allocator: std.mem.Allocator, expr: Expr, span: ast.Span, name: ?ast.ArgumentName) !void {
        try self.args.ensureUnusedCapacity(allocator, 1);
        try self.spans.ensureUnusedCapacity(allocator, 1);
        if (name != null or self.names.any()) {
            try self.names.entries.ensureTotalCapacity(allocator, self.args.items.len + 1);
            while (self.names.entries.items.len < self.args.items.len) self.names.entries.appendAssumeCapacity(null);
            self.names.entries.appendAssumeCapacity(name);
        }
        self.args.appendAssumeCapacity(expr);
        self.spans.appendAssumeCapacity(span);
    }

    fn named(self: *const ParsedArguments, name: []const u8) bool {
        for (self.names.entries.items) |entry| if (entry) |existing| if (std.mem.eql(u8, existing.name, name)) return true;
        return false;
    }

    fn takeNames(self: *ParsedArguments) ast.ArgumentNames {
        const taken = self.names;
        self.names = .{};
        return taken;
    }
};

pub const ArgumentLayout = enum { inline_only, multiline };

/// `( [Arg {, Arg}] )` where `Arg = Expression | Identifier "=" Expression`.
/// Positional arguments precede named ones and each name occurs once.
pub fn parseArguments(self: *Parser, comptime layout: ArgumentLayout) !ParsedArguments {
    var parsed = ParsedArguments{};
    errdefer parsed.deinit(self.allocator);
    try self.expectChar('(');
    self.skipArgumentTrivia(layout);
    while (!self.eof() and self.source[self.pos] != ')') {
        if (self.reject_empty_args and self.source[self.pos] == ',') {
            if (!self.recovering) return self.failAt(self.pos, error.ExpectedExpression);
            const span = pointSpan(self.pos);
            try parsed.append(self.allocator, try self.makeHoleExpr(.call_arg, .call_arg, span, error.ExpectedExpression, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end)), span, null);
            self.pos += 1;
            self.skipArgumentTrivia(layout);
            continue;
        }
        var name = try self.parseArgumentName(layout);
        var owned = true;
        errdefer if (owned) if (name) |*argument_name| argument_name.deinit(self.allocator);
        if (name) |argument_name| if (parsed.named(argument_name.name)) return self.failSpan(argument_name.span, error.DuplicateArgument);
        const arg_start = self.pos;
        var value = try self.parseExpr();
        errdefer if (owned) value.deinit(self.allocator);
        const span = ast.Span{ .start = arg_start, .end = self.pos };
        if (name == null and value != .hole and parsed.names.first() != null) {
            return self.failSpan(self.trimExpressionSpan(arg_start, self.pos), error.PositionalAfterNamedArgument);
        }
        try parsed.append(self.allocator, value, span, name);
        owned = false;
        self.skipArgumentTrivia(layout);
        if (!self.eof() and self.source[self.pos] == ',') {
            self.pos += 1;
            self.skipArgumentTrivia(layout);
            if (self.reject_empty_args and (self.eof() or self.source[self.pos] == ')')) {
                if (!self.recovering) return self.failAt(self.pos, error.ExpectedExpression);
                const hole_span = pointSpan(self.pos);
                try parsed.append(self.allocator, try self.makeHoleExpr(.call_arg, .call_arg, hole_span, error.ExpectedExpression, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end)), hole_span, null);
            }
            continue;
        }
        break;
    }
    try self.expectCallClose();
    return parsed;
}

pub fn skipArgumentTrivia(self: *Parser, comptime layout: ArgumentLayout) void {
    switch (layout) {
        .inline_only => source.skipInlineSpaces(self.source, &self.pos),
        .multiline => source.skipTriviaFrom(self.source, &self.pos),
    }
}

/// Consumes `name =` when an argument is named. A single `=` cannot occur
/// in an expression, so an identifier followed by `=` but not `==` names
/// a parameter.
pub fn parseArgumentName(self: *Parser, comptime layout: ArgumentLayout) !?ast.ArgumentName {
    var probe = self.pos;
    if (!scanner.scanIdentifier(self.source, &probe)) return null;
    const name_end = probe;
    while (probe < self.source.len and source.isInlineSpace(self.source[probe])) probe += 1;
    if (probe >= self.source.len or self.source[probe] != '=') return null;
    if (probe + 1 < self.source.len and self.source[probe + 1] == '=') return null;
    const span = ast.Span{ .start = self.pos, .end = name_end };
    const text = self.source[span.start..span.end];
    if (source.isReservedIdentifier(text)) return self.failSpan(span, error.ReservedIdentifier);
    try self.rejectLiteralName(span);
    const name = ast.ArgumentName{ .name = try self.allocator.dupe(u8, text), .span = span };
    self.pos = probe + 1;
    self.skipArgumentTrivia(layout);
    return name;
}

/// The literal word (`true`, `false` or `none`) at the current position.
fn literalWord(self: *const Parser) ?[]const u8 {
    var end = self.pos;
    if (!scanner.scanIdentifier(self.source, &end)) return null;
    const word = self.source[self.pos..end];
    return if (utils.syntax_keywords.isLiteral(word)) word else null;
}

pub fn parsePrimaryExpr(self: *Parser) anyerror!Expr {
    try self.checkCanceled();
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.peekCompositionOperator() != null) return self.fail(error.ExpectedExpression);
    if (self.reject_empty_args) {
        if (self.eof()) {
            if (self.recovering) return try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, "end of file");
            return self.fail(error.ExpectedExpression);
        }
        if (self.source[self.pos] == '\n' or self.source[self.pos] == ',' or self.source[self.pos] == ')' or self.source[self.pos] == '}') {
            if (self.recovering) return try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end));
            return self.fail(error.ExpectedExpression);
        }
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) {
            if (self.recovering) return try self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end));
            return self.fail(error.ExpectedExpression);
        }
    }
    if (!self.eof() and self.source[self.pos] == '(') {
        if (self.startsLambdaExpr()) return try self.parseLambdaExpr();
        self.pos += 1;
        source.skipTriviaFrom(self.source, &self.pos);
        var expr = try self.parseExpr();
        errdefer expr.deinit(self.allocator);
        try self.expectChar(')');
        return expr;
    }
    if (self.startsColorLiteral()) {
        return .{ .color = try self.parseColorLiteralString() };
    }
    if (!self.eof() and self.source[self.pos] == '"') {
        return .{ .string = try self.parseStringLiteral() };
    }
    if (source.startsWithAt(self.source, self.pos, "<<")) {
        return .{ .string = try self.parseChevronBlockStringLiteral() };
    }
    if (self.startsNumberLiteral()) {
        return .{ .number = try self.parseNumber() };
    }
    if (self.startsPatchLiteral()) {
        const keyword_start = self.pos;
        _ = self.consumeKeywordNoTrivia("with");
        return self.parsePatchLiteral(keyword_start);
    }
    // `true`, `false` and `none` are literals and never name a value, so a
    // call, member or qualified name that starts with one is rejected.
    if (literalWord(self)) |word| {
        const span = ast.Span{ .start = self.pos, .end = self.pos + word.len };
        var after = span.end;
        source.skipInlineSpaces(self.source, &after);
        const placing = span.end < self.source.len and self.source[span.end] == '!' and !source.startsWithAt(self.source, span.end, "!=");
        const named = after < self.source.len and (self.source[after] == '(' or self.source[after] == '.' or source.startsWithAt(self.source, after, "::"));
        if (placing or named) try self.rejectLiteralName(span);
        self.pos = after;
        if (std.mem.eql(u8, word, "none")) return .none;
        return .{ .boolean = std.mem.eql(u8, word, "true") };
    }
    var name = try self.parseCallableName();
    var name_owned = true;
    errdefer if (name_owned) name.deinit(self.allocator);
    source.skipInlineSpaces(self.source, &self.pos);
    var type_args = (try self.parseTypeApplication()) orelse std.ArrayList(ast.Type).empty;
    defer {
        for (type_args.items) |*argument| argument.deinit(self.allocator);
        type_args.deinit(self.allocator);
    }
    if (!self.eof() and self.source[self.pos] == '{') {
        const type_name_span = name.span;
        name_owned = false;
        const type_name = try self.takeQualifiedNameText(name);
        var result = try self.parseRecordLiteralAfterName(type_name, type_name_span);
        result.record.type_args = type_args;
        type_args = .empty;
        return result;
    }
    if (!self.eof() and self.source[self.pos] == '(') {
        name_owned = false;
        var result = try self.parseCallAfterName(name);
        result.type_args = type_args;
        type_args = .empty;
        return .{ .call = result };
    }
    if (source.startsWithAt(self.source, self.pos, "<<")) {
        const text = try self.parseChevronBlockStringLiteral();
        name_owned = false;
        return .{ .call = try self.makeUnaryStringCall(name, text) };
    }
    if (!self.eof() and self.source[self.pos] == '"') {
        const text = try self.parseStringLiteral();
        name_owned = false;
        return .{ .call = try self.makeUnaryStringCall(name, text) };
    }
    const name_span = name.span;
    name_owned = false;
    const text = try self.takeQualifiedNameText(name);
    return .{ .ident = .{ .name = text, .name_span = name_span } };
}

pub fn takeQualifiedNameText(self: *Parser, name: ast.CallableName) ![]const u8 {
    if (name.qualifier) |qualifier| {
        defer self.allocator.free(qualifier);
        defer self.allocator.free(name.name);
        return try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ qualifier, name.name });
    }
    return name.name;
}

pub fn parseRecordLiteralAfterName(self: *Parser, type_name: []const u8, type_name_span: ?ast.Span) !Expr {
    var fields = std.ArrayList(ast.RecordFieldExpr).empty;
    errdefer {
        self.allocator.free(type_name);
        for (fields.items) |*field| field.deinit(self.allocator);
        fields.deinit(self.allocator);
    }
    try self.expectChar('{');
    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof() and !self.peekChar('}')) {
        try fields.ensureUnusedCapacity(self.allocator, 1);
        const field_name = try self.parseIdentifierWithSpan();
        // `fields` owns the name once the field is appended.
        var name_owned = true;
        errdefer if (name_owned) self.allocator.free(field_name.text);
        source.skipInlineSpaces(self.source, &self.pos);
        try self.expectChar('=');
        const value_start = self.pos;
        const value = try self.parseExpr();
        fields.appendAssumeCapacity(.{
            .name = field_name.text,
            .name_span = field_name.span,
            .value = value,
        });
        name_owned = false;
        try skipFieldSeparator(self, self.trimExpressionSpan(value_start, self.pos).end);
    }
    try self.expectChar('}');
    return .{ .record = .{
        .type_name = type_name,
        .type_name_span = type_name_span,
        .fields = fields,
    } };
}

/// Moves past what follows a field of a record literal or a patch whose
/// value ends at `value_end`. A comma, which may also trail the last field,
/// or a line break separates the field from the next one, so the fields of
/// `T { a = 1, b = 2 }` read apart without knowing where `1` ends; a field
/// that follows on the same line without a comma is an error.
fn skipFieldSeparator(self: *Parser, value_end: usize) !void {
    source.skipTriviaFrom(self.source, &self.pos);
    if (self.eof() or self.source[self.pos] == '}') return;
    if (self.source[self.pos] == ',') {
        self.pos += 1;
        source.skipTriviaFrom(self.source, &self.pos);
        return;
    }
    const gap = self.source[@min(value_end, self.pos)..self.pos];
    if (std.mem.indexOfScalar(u8, gap, '\n') != null) return;
    return self.fail(error.ExpectedFieldSeparator);
}

pub fn startsLambdaExpr(self: *Parser) bool {
    if (self.eof() or self.source[self.pos] != '(') return false;
    var probe = self.pos + 1;
    source.skipTriviaFrom(self.source, &probe);
    if (probe < self.source.len and self.source[probe] == ')') {
        probe += 1;
        source.skipTriviaFrom(self.source, &probe);
        return source.startsWithAt(self.source, probe, "|->");
    }
    if (!scanner.scanIdentifier(self.source, &probe)) return false;
    source.skipInlineSpaces(self.source, &probe);
    if (probe < self.source.len and self.source[probe] == ':' and !source.startsWithAt(self.source, probe, "::")) return true;

    var depth: usize = 1;
    while (probe < self.source.len) : (probe += 1) {
        switch (self.source[probe]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    probe += 1;
                    source.skipTriviaFrom(self.source, &probe);
                    return source.startsWithAt(self.source, probe, "|->");
                }
            },
            '\n' => return false,
            else => {},
        }
    }
    return false;
}

pub fn parseLambdaExpr(self: *Parser) !Expr {
    const start = self.pos;
    try self.expectChar('(');
    var params = std.ArrayList(ast.ParamDecl).empty;
    errdefer {
        for (params.items) |*param| param.deinit(self.allocator);
        params.deinit(self.allocator);
    }
    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof() and !self.peekChar(')')) {
        try params.ensureUnusedCapacity(self.allocator, 1);
        const param_name = try self.parseBindingNameWithSpan();
        errdefer self.allocator.free(param_name.text);
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != ':') return self.fail(error.ExpectedTypeAnnotation);
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        var param_type = try self.parseTypeAnnotation();
        errdefer param_type.deinit(self.allocator);
        params.appendAssumeCapacity(.{
            .name = param_name.text,
            .name_span = param_name.span,
            .ty = param_type,
            .default_value = null,
        });
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == ',') {
            self.pos += 1;
            source.skipTriviaFrom(self.source, &self.pos);
            continue;
        }
        break;
    }
    try self.expectChar(')');
    source.skipTriviaFrom(self.source, &self.pos);
    if (!source.startsWithAt(self.source, self.pos, "|->")) return self.fail(error.ExpectedPunctuation);
    self.pos += 3;
    source.skipTriviaFrom(self.source, &self.pos);
    const body = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(body);
    body.* = try self.parseExpr();
    errdefer body.deinit(self.allocator);
    return .{ .lambda = .{
        .params = params,
        .body = body,
        .span = .{ .start = start, .end = self.pos },
    } };
}

pub fn parseCallAfterName(self: *Parser, name: ast.CallableName) anyerror!ast.CallExpr {
    var callee = name;
    errdefer callee.deinit(self.allocator);
    var parsed = try self.parseArguments(.multiline);
    return .{ .callee = callee, .args = parsed.args, .arg_spans = parsed.spans, .arg_names = parsed.takeNames() };
}

pub fn expectCallClose(self: *Parser) !void {
    self.expectChar(')') catch |err| {
        if (!self.recovering or err != error.ExpectedPunctuation) return err;
        _ = try self.addHole(.call_arg, .call_arg, self.currentErrorSpan(), err, diagnostics.foundToken(self.source, self.pos));
    };
}

pub fn makeUnaryStringCall(self: *Parser, name: ast.CallableName, text: ast.StringLiteral) !ast.CallExpr {
    var callee = name;
    errdefer callee.deinit(self.allocator);
    var literal = text;
    errdefer literal.deinit(self.allocator);
    var args = std.ArrayList(Expr).empty;
    errdefer args.deinit(self.allocator);
    try args.ensureTotalCapacity(self.allocator, 1);
    args.appendAssumeCapacity(.{ .string = literal });
    return .{ .callee = callee, .args = args };
}

pub fn parseCallTargetExpr(self: *Parser) !Expr {
    var expr = try self.parsePrimaryExpr();
    errdefer expr.deinit(self.allocator);
    while (true) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != '(') return expr;
        expr = try self.parseApplyAfterCallee(expr);
    }
}

pub fn parseMemberExprAfterTarget(self: *Parser, target: Expr) !Expr {
    try self.expectChar('.');
    const member_start = self.pos;
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.eof() or self.source[self.pos] == '\n' or self.source[self.pos] == ',' or self.source[self.pos] == ')' or self.source[self.pos] == '}' or source.lineCommentMarkerLength(self.source, self.pos) != null) {
        if (self.recovering) {
            const span = pointSpan(member_start);
            const id = try self.addHole(.member_name, .member_name, span, error.ExpectedMemberName, foundAt(self.source, self.pos, source.lineAt(self.source, self.pos).span.end));
            const missing_name: ParsedName = .{
                .text = try self.allocator.dupe(u8, ""),
                .span = span,
            };
            errdefer self.allocator.free(missing_name.text);
            return try self.makeMemberExpr(target, missing_name, id);
        }
        return self.failAt(self.pos, error.ExpectedMemberName);
    }
    const member_name = try self.parseIdentifierWithSpan();
    errdefer self.allocator.free(member_name.text);
    return try self.makeMemberExpr(target, member_name, null);
}

pub fn makeMemberExpr(self: *Parser, target: Expr, member_name: ParsedName, name_hole: ?ast.HoleId) !Expr {
    const target_ptr = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(target_ptr);
    target_ptr.* = target;
    return .{ .member = .{ .target = target_ptr, .name = member_name.text, .name_span = member_name.span, .name_hole = name_hole } };
}

pub fn makeOptionalCheckExpr(self: *Parser, target: Expr) !Expr {
    const target_ptr = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(target_ptr);
    target_ptr.* = target;
    return .{ .optional_check = .{ .target = target_ptr } };
}

pub fn makeCoalesceExpr(self: *Parser, target: Expr, fallback: Expr) !Expr {
    const target_ptr = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(target_ptr);
    const fallback_ptr = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(fallback_ptr);
    target_ptr.* = target;
    fallback_ptr.* = fallback;
    return .{ .coalesce = .{ .target = target_ptr, .fallback = fallback_ptr } };
}

pub fn makeOperation(self: *Parser, operator: ast.Operator, operands: []const Expr, span: ?ast.Span) !Expr {
    var args = std.ArrayList(Expr).empty;
    errdefer args.deinit(self.allocator);
    try args.appendSlice(self.allocator, operands);
    return .{ .operation = .{ .operator = operator, .args = args, .span = span } };
}
