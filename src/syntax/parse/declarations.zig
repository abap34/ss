//! Declarations: functions, constants, types, enums, pages and imports.
const std = @import("std");
const ast = @import("ast").Surface;
const names = @import("../../language/names.zig");
const utils = @import("utils");
const source = utils.source;
const EnumDecl = ast.EnumDecl;
const TypeDecl = ast.TypeDecl;
const ConstDecl = ast.ConstDecl;
const FunctionDecl = ast.FunctionDecl;
const PageDecl = ast.PageDecl;
const Statement = ast.Statement;
const Expr = ast.Expr;
const parser = @import("../parse.zig");
const lexical_parser = @import("lexical.zig");
const Parser = parser.Parser;
const ParsedName = lexical_parser.ParsedName;

pub const FunctionParseOptions = struct {
    paired: bool = false,
};

pub fn parseFunctionAfterKeyword(self: *Parser, start: usize, options: FunctionParseOptions) !FunctionDecl {
    const parsed_name = try self.parseCallableDeclNameWithSpan();
    errdefer self.allocator.free(parsed_name.text);
    if (options.paired and names.hasBangSuffix(parsed_name.text)) {
        return self.failAt(self.pos - 1, error.PairedFunctionNameCannotEndWithBang);
    }
    var type_params = try self.parseTypeParameters();
    errdefer type_params.deinit(self.allocator);
    source.skipInlineSpaces(self.source, &self.pos);
    try self.expectChar('(');

    var params = std.ArrayList(ast.ParamDecl).empty;
    errdefer {
        for (params.items) |*param| param.deinit(self.allocator);
        params.deinit(self.allocator);
    }
    var seen_default = false;
    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof() and !self.peekChar(')')) {
        const param_name = try self.parseBindingNameWithSpan();
        var param_name_owned = true;
        errdefer if (param_name_owned) self.allocator.free(param_name.text);
        // The placing function of a pair adds this parameter itself.
        if (options.paired and std.mem.eql(u8, param_name.text, "target")) return self.failSpan(param_name.span, error.ReservedParameterName);
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != ':') return self.fail(error.ExpectedTypeAnnotation);
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        var param_type = try self.parseTypeAnnotation();
        var param_type_owned = true;
        errdefer if (param_type_owned) param_type.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        var default_value: ?*Expr = null;
        errdefer if (default_value) |expr| {
            expr.deinit(self.allocator);
            self.allocator.destroy(expr);
        };
        if (!self.eof() and self.source[self.pos] == '=') {
            self.pos += 1;
            const expr = try self.allocator.create(Expr);
            errdefer self.allocator.destroy(expr);
            expr.* = try self.parseExpr();
            default_value = expr;
            seen_default = true;
        } else if (seen_default) {
            return self.fail(error.RequiredParameterAfterDefault);
        }
        try params.append(self.allocator, .{
            .name = param_name.text,
            .name_span = param_name.span,
            .ty = param_type,
            .default_value = default_value,
        });
        param_name_owned = false;
        param_type_owned = false;
        default_value = null;
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == ',') {
            self.pos += 1;
            source.skipTriviaFrom(self.source, &self.pos);
            continue;
        }
        break;
    }
    try self.expectChar(')');
    source.skipInlineSpaces(self.source, &self.pos);
    if (!source.startsWithAt(self.source, self.pos, "->")) return self.fail(error.ExpectedTypeAnnotation);
    self.pos += 2;
    source.skipInlineSpaces(self.source, &self.pos);
    var result_type = try self.parseTypeAnnotation();
    errdefer result_type.deinit(self.allocator);
    var expression_body = false;
    var statements = try self.parseFunctionBody(&expression_body);
    errdefer {
        for (statements.items) |*statement| statement.deinit(self.allocator);
        statements.deinit(self.allocator);
    }
    if (result_type.kind != .void and !expression_body and !functionBodyReturns(statements.items) and !(self.recovering and self.unterminated_block_string)) return self.fail(error.ExpectedReturn);
    return .{ .name = parsed_name.text, .name_span = parsed_name.span, .span = .{ .start = start, .end = self.pos }, .type_params = type_params, .params = params, .result_type = result_type, .statements = statements, .expression_body = expression_body };
}

pub fn parseFunctionBody(self: *Parser, expression_body: *bool) !std.ArrayList(Statement) {
    source.skipInlineSpaces(self.source, &self.pos);
    if (!self.eof() and self.source[self.pos] == '=') {
        expression_body.* = true;
        return try self.parseInlineFunctionBody();
    }
    return try self.parseBodyStatements();
}

pub fn parseInlineFunctionBody(self: *Parser) !std.ArrayList(Statement) {
    var statements = std.ArrayList(Statement).empty;
    errdefer {
        for (statements.items) |*stmt| stmt.deinit(self.allocator);
        statements.deinit(self.allocator);
    }

    const start = self.pos;
    try self.expectChar('=');
    source.skipTriviaFrom(self.source, &self.pos);
    var expr = try self.parseExpr();
    var expr_moved = false;
    errdefer if (!expr_moved) expr.deinit(self.allocator);
    try self.consumeStatementTerminator();
    try statements.append(self.allocator, .{
        .span = .{ .start = start, .end = self.pos },
        .kind = .{ .expr_stmt = expr },
    });
    expr_moved = true;
    return statements;
}

pub fn parseConstAfterKeyword(self: *Parser, start: usize) !ConstDecl {
    const parsed_name = try self.parseBindingNameWithSpan();
    errdefer self.allocator.free(parsed_name.text);
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.eof() or self.source[self.pos] != ':') return self.fail(error.ExpectedTypeAnnotation);
    self.pos += 1;
    source.skipInlineSpaces(self.source, &self.pos);
    var result_type = try self.parseTypeAnnotation();
    errdefer result_type.deinit(self.allocator);
    source.skipTriviaFrom(self.source, &self.pos);
    try self.expectChar('=');
    var expr = try self.parseExpr();
    errdefer expr.deinit(self.allocator);
    try self.consumeStatementTerminator();

    return .{
        .name = parsed_name.text,
        .name_span = parsed_name.span,
        .span = .{ .start = start, .end = self.pos },
        .value_type = result_type,
        .value = expr,
    };
}

pub fn parseTypeAfterKeyword(self: *Parser, start: usize) !TypeDecl {
    const name = try self.parseIdentifierWithSpan();
    var name_moved = false;
    errdefer if (!name_moved) self.allocator.free(name.text);
    var parameters = try self.parseTypeParameters();
    defer parameters.deinit(self.allocator);
    source.skipTriviaFrom(self.source, &self.pos);
    if (self.peekChar('=')) return self.fail(error.ExpectedTypeAnnotation);
    if (!self.peekChar('{')) return self.fail(error.ExpectedPunctuation);
    name_moved = true;
    var decl = try self.parseTypeDeclBody(start, name);
    decl.type_params = parameters;
    parameters = .empty;
    return decl;
}

pub fn parseEnumAfterKeyword(self: *Parser, start: usize) !EnumDecl {
    const name = try self.parseIdentifierWithSpan();
    errdefer self.allocator.free(name.text);
    try self.expectChar('{');
    var cases = std.ArrayList(ast.EnumCaseDecl).empty;
    errdefer {
        for (cases.items) |*item| item.deinit(self.allocator);
        cases.deinit(self.allocator);
    }
    while (true) {
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof()) return self.fail(error.ExpectedPunctuation);
        if (self.source[self.pos] == '}') break;
        const item = try self.parseIdentifierWithSpan();
        errdefer self.allocator.free(item.text);
        try cases.append(self.allocator, .{
            .name = item.text,
            .name_span = item.span,
        });
    }
    if (cases.items.len == 0) return self.fail(error.ExpectedTypeAnnotation);
    try self.expectChar('}');
    const end = self.pos;
    try self.consumeStatementTerminator();
    return .{
        .name = name.text,
        .name_span = name.span,
        .cases = cases,
        .span = .{ .start = start, .end = end },
    };
}

pub fn parseTypeDeclBody(self: *Parser, start: usize, name: ParsedName) !TypeDecl {
    var name_moved = false;
    errdefer if (!name_moved) self.allocator.free(name.text);
    source.skipTriviaFrom(self.source, &self.pos);
    try self.expectChar('{');
    var decl = TypeDecl{
        .name = name.text,
        .name_span = name.span,
        .fields = .empty,
        .span = .{ .start = start, .end = start },
    };
    name_moved = true;
    errdefer decl.deinit(self.allocator);
    try self.parseRecordMembers(&decl.fields);
    decl.span.end = self.pos;
    return decl;
}

pub fn parseRecordMembers(self: *Parser, fields: *std.ArrayList(ast.FieldDecl)) !void {
    source.skipTriviaFrom(self.source, &self.pos);
    while (!self.eof() and !self.peekChar('}')) {
        const member_start = self.pos;
        const name = try self.parseIdentifierWithSpan();
        var name_moved = false;
        errdefer if (!name_moved) self.allocator.free(name.text);
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != ':') return self.fail(error.ExpectedTypeAnnotation);
        self.pos += 1;
        source.skipInlineSpaces(self.source, &self.pos);
        var field_type = try self.parseTypeAnnotation();
        errdefer field_type.deinit(self.allocator);
        var default_value: ?*Expr = null;
        errdefer {
            if (default_value) |expr| {
                expr.deinit(self.allocator);
                self.allocator.destroy(expr);
            }
        }
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '=') {
            self.pos += 1;
            source.skipInlineSpaces(self.source, &self.pos);
            default_value = try self.parseFieldDefault();
        }
        try fields.append(self.allocator, .{
            .name = name.text,
            .name_span = name.span,
            .value_type = field_type,
            .default_value = default_value,
            .span = .{ .start = member_start, .end = self.pos },
        });
        name_moved = true;
        field_type = ast.Type.none;
        default_value = null;
        try self.consumeStatementTerminator();
        source.skipTriviaFrom(self.source, &self.pos);
    }
    try self.expectChar('}');
    try self.consumeStatementTerminator();
}

pub fn parseFieldDefault(self: *Parser) !*Expr {
    const expr = try self.allocator.create(Expr);
    errdefer self.allocator.destroy(expr);
    expr.* = try self.parseExpr();
    errdefer expr.deinit(self.allocator);
    return expr;
}

pub fn parsePage(self: *Parser) !PageDecl {
    const start = self.pos;
    try self.expectKeyword("page");
    const name = try self.parsePageNameWithSpan();
    errdefer self.allocator.free(name.text);
    source.skipInlineSpaces(self.source, &self.pos);
    try self.expectLineBreakAfterHeader();
    var stages: ?ast.StagesDecl = null;
    errdefer if (stages) |*decl| decl.deinit(self.allocator);
    var statements = try self.parseStatementsUntilEnd(&stages);
    errdefer {
        for (statements.items) |*statement| statement.deinit(self.allocator);
        statements.deinit(self.allocator);
    }
    return .{
        .name = name.text,
        .name_span = name.span,
        .statements = statements,
        .stages = stages,
        .span = .{ .start = start, .end = self.pos },
    };
}

pub fn parseStages(self: *Parser) !ast.StagesDecl {
    const start = self.pos;
    try self.expectKeyword("stages");
    const name = try self.parseIdentifierWithSpan();
    var result = ast.StagesDecl{ .name = name.text, .name_span = name.span, .entries = .{ .names = .empty }, .span = undefined };
    errdefer result.deinit(self.allocator);
    source.skipTriviaFrom(self.source, &self.pos);
    try self.expectChar('{');
    source.skipTriviaFrom(self.source, &self.pos);
    if (self.startsNumberLiteral() or source.startsWithAt(self.source, self.pos, "-")) {
        result.entries = .{ .numbers = .empty };
        while (!self.eof() and !self.peekChar('}')) {
            if (self.eof()) break;
            if (source.isIdentifierStart(self.source[self.pos])) return self.fail(error.MixedStageEntries);
            const first = try self.parseStageInteger();
            var entry = ast.StagesDecl.NumberRange{ .first = first.value, .last = first.value, .span = first.span };
            if (self.peekChar(':')) {
                self.pos += 1;
                const second = try self.parseStageInteger();
                var last = second;
                if (self.peekChar(':')) {
                    self.pos += 1;
                    entry.step = second.value;
                    last = try self.parseStageInteger();
                }
                entry.last = last.value;
                entry.span.end = last.span.end;
                if (entry.step == 0) return self.failSpan(second.span, error.InvalidStageRange);
                if ((entry.first < entry.last and entry.step < 0) or (entry.first > entry.last and entry.step > 0))
                    return self.failSpan(entry.span, error.InvalidStageRange);
            }
            try result.entries.numbers.append(self.allocator, entry);
        }
    } else {
        while (!self.eof() and !self.peekChar('}')) {
            if (self.eof()) break;
            if (self.startsNumberLiteral() or self.source[self.pos] == '-') return self.fail(error.MixedStageEntries);
            const entry = try self.parseIdentifierWithSpan();
            var moved = false;
            errdefer if (!moved) self.allocator.free(entry.text);
            try result.entries.names.append(self.allocator, .{ .name = entry.text, .name_span = entry.span });
            moved = true;
            source.skipTriviaFrom(self.source, &self.pos);
        }
    }
    try self.expectChar('}');
    try self.consumeStatementTerminator();
    result.span = .{ .start = start, .end = self.pos };
    return result;
}

pub fn parseStageInteger(self: *Parser) !ast.StagesDecl.Integer {
    source.skipTriviaFrom(self.source, &self.pos);
    const start = self.pos;
    if (source.startsWithAt(self.source, self.pos, "-")) self.pos += 1;
    const digits = self.pos;
    while (!self.eof() and std.ascii.isDigit(self.source[self.pos])) self.pos += 1;
    if (self.pos == digits) return self.failAt(start, error.InvalidStageInteger);
    if (!self.eof() and !source.isInlineSpace(self.source[self.pos]) and self.source[self.pos] != '\n' and self.source[self.pos] != '}' and self.source[self.pos] != ':' and
        source.lineCommentMarkerLength(self.source, self.pos) == null)
        return self.failAt(start, error.InvalidStageInteger);
    const span: ast.Span = .{ .start = start, .end = self.pos };
    const value = std.fmt.parseInt(i32, self.source[start..self.pos], 10) catch return self.failSpan(span, error.InvalidStageInteger);
    if (value < -ast.StagesDecl.max_integer or value > ast.StagesDecl.max_integer) return self.failSpan(span, error.InvalidStageInteger);
    return .{ .value = value, .span = span };
}

pub fn parsePageNameWithSpan(self: *Parser) !ParsedName {
    source.skipInlineSpaces(self.source, &self.pos);
    if (!self.eof() and self.source[self.pos] == '"') {
        const name_start = self.pos;
        const name = try self.parseString();
        return .{
            .text = try self.resolvePageName(name, name_start),
            .span = .{ .start = name_start, .end = self.pos },
        };
    }
    if (!self.eof() and self.source[self.pos] == '#') return self.fail(error.ReservedPageNamePrefix);

    const start = self.pos;
    while (!self.eof()) {
        const ch = self.source[self.pos];
        if (source.isInlineSpace(ch) or ch == '\n') break;
        if (ch == ';' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == ';') break;
        if (ch == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') break;
        self.pos += 1;
    }
    if (start == self.pos) return self.fail(error.ExpectedString);
    const name = try self.allocator.dupe(u8, self.source[start..self.pos]);
    return .{
        .text = try self.resolvePageName(name, start),
        .span = .{ .start = start, .end = self.pos },
    };
}

pub fn resolvePageName(self: *Parser, name: []const u8, name_start: usize) ![]const u8 {
    errdefer self.allocator.free(name);
    if (names.isAnonymousPageName(name)) {
        const generated = try self.generatedPageName();
        self.allocator.free(name);
        return generated;
    }
    if (std.mem.startsWith(u8, name, "#")) return self.failAt(name_start, error.ReservedPageNamePrefix);
    return name;
}

pub fn generatedPageName(self: *Parser) ![]const u8 {
    self.generated_page_count += 1;
    var label = std.ArrayList(u8).empty;
    defer label.deinit(self.allocator);

    const raw = if (self.source_name.len != 0) self.source_name else "source";
    const base = std.fs.path.basename(raw);
    for (base) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
            try label.append(self.allocator, ch);
        } else {
            try label.append(self.allocator, '_');
        }
    }
    if (label.items.len == 0) try label.appendSlice(self.allocator, "source");
    const source_hash = std.hash.Wyhash.hash(0, raw);
    return std.fmt.allocPrint(self.allocator, "#gen_{s}_{x}_{d}", .{ label.items, source_hash, self.generated_page_count });
}

pub const ParsedImportSpec = struct {
    text: []const u8,
    span: ast.Span,
};

pub const ParsedImportMode = struct {
    mode: ast.ImportDecl.Mode,
    alias_span: ?ast.Span = null,
};

pub fn parseImportSpec(self: *Parser) !ParsedImportSpec {
    source.skipInlineSpaces(self.source, &self.pos);
    if (!self.eof() and self.source[self.pos] == '"') {
        const literal = try self.parseStringLiteral();
        return .{ .text = literal.text, .span = literal.source_span.? };
    }
    const start = self.pos;
    while (!self.eof()) {
        const ch = self.source[self.pos];
        if (source.isInlineSpace(ch) or ch == '\n') break;
        if (ch == ';' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == ';') break;
        if (ch == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') break;
        self.pos += 1;
    }
    if (start == self.pos) return self.fail(error.ExpectedString);
    return .{
        .text = try self.allocator.dupe(u8, self.source[start..self.pos]),
        .span = .{ .start = start, .end = self.pos },
    };
}

/// `import m [as alias] [using * | using { name [as alias], ... }]`. Without
/// either clause the module binds its default alias; with `using` alone it
/// binds no alias.
pub fn parseImportMode(self: *Parser, spec: []const u8) !ParsedImportMode {
    var result = ParsedImportMode{ .mode = .{} };
    errdefer result.mode.deinit(self.allocator);
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.consumeKeywordNoTrivia("as")) {
        source.skipInlineSpaces(self.source, &self.pos);
        const alias_start = self.pos;
        result.mode.alias = (try self.parseBindingNameWithSpan()).text;
        result.alias_span = .{ .start = alias_start, .end = self.pos };
        source.skipInlineSpaces(self.source, &self.pos);
    }
    if (self.consumeKeywordNoTrivia("using")) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '*') {
            self.pos += 1;
            result.mode.unqualified = true;
        } else if (!self.eof() and self.source[self.pos] == '{') {
            self.pos += 1;
            result.mode.selected = try self.parseSelectedImportNames();
        } else return self.fail(error.ExpectedImportedNames);
        return result;
    }
    if (result.mode.alias == null) result.mode.alias = try self.defaultImportAlias(spec);
    return result;
}

pub fn parseSelectedImportNames(self: *Parser) ![]const ast.ImportDecl.SelectedName {
    var selected = std.ArrayList(ast.ImportDecl.SelectedName).empty;
    var seen = std.StringHashMap(void).init(self.allocator);
    defer seen.deinit();
    errdefer {
        for (selected.items) |item| item.deinit(self.allocator);
        selected.deinit(self.allocator);
    }
    while (true) {
        try self.checkCanceled();
        source.skipTriviaFrom(self.source, &self.pos);
        const item = try self.parseCallableDeclNameWithSpan();
        var selection = ast.ImportDecl.SelectedName{ .name = item.text, .span = item.span };
        var moved = false;
        errdefer if (!moved) selection.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.consumeKeywordNoTrivia("as")) {
            source.skipInlineSpaces(self.source, &self.pos);
            const alias = try self.parseCallableDeclNameWithSpan();
            selection.alias = alias.text;
            selection.alias_span = alias.span;
            const placing = std.mem.endsWith(u8, item.text, "!");
            if (placing != std.mem.endsWith(u8, alias.text, "!")) return self.failAt(alias.span.start, error.ImportRenameChangesPlacement);
        }
        const entry = try seen.getOrPut(selection.local());
        if (entry.found_existing) return self.failAt((selection.alias_span orelse selection.span).start, error.DuplicateImportedName);
        try selected.append(self.allocator, selection);
        moved = true;
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '}') {
            self.pos += 1;
            break;
        }
        if (self.eof() or self.source[self.pos] != ',') return self.fail(error.ExpectedComma);
        self.pos += 1;
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '}') {
            self.pos += 1;
            break;
        }
    }
    return selected.toOwnedSlice(self.allocator);
}

pub fn validateImportSpec(self: *Parser, spec: []const u8) !void {
    if (names.importSpecHasFileExtension(spec)) return self.fail(error.InvalidImportSpec);
}

pub fn defaultImportAlias(self: *Parser, spec: []const u8) ![]const u8 {
    const base = names.defaultImportAlias(spec);
    if (!source.isValidIdentifier(base)) return self.fail(error.InvalidImportAlias);
    return self.allocator.dupe(u8, base);
}

pub fn functionBodyReturns(statements: []const Statement) bool {
    for (statements) |stmt| {
        if (statementReturns(stmt)) return true;
    }
    return false;
}

fn statementReturns(stmt: Statement) bool {
    return switch (stmt.kind) {
        .return_expr => true,
        .if_stmt => |if_stmt| functionBodyReturns(if_stmt.then_statements.items) and functionBodyReturns(if_stmt.else_statements.items),
        .show => |block| functionBodyReturns(block.statements.items),
        else => false,
    };
}
