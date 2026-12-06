const std = @import("std");
const core = @import("core");
const ast = @import("ast").Surface;
const diagnostics = @import("diagnostics.zig");
const hole = @import("hole.zig");
const scanner = @import("scanner.zig");
const names = @import("../language/names.zig");
const builtin_types = @import("../language/builtin_types.zig");
const utils = @import("utils");
const source = utils.source;
const color_utils = utils.color;

const Allocator = std.mem.Allocator;
const Module = ast.Module;
const EnumDecl = ast.EnumDecl;
const TypeDecl = ast.TypeDecl;
const ConstDecl = ast.ConstDecl;
const FunctionDecl = ast.FunctionDecl;
const PageDecl = ast.PageDecl;
const Statement = ast.Statement;
const Expr = ast.Expr;
const ConstraintDecl = ast.ConstraintDecl;

pub const ParseDiagnostic = diagnostics.ParseDiagnostic;

pub const ParseOptions = struct {
    failure: ?*ParseFailure = null,
    cancellation: ?utils.Cancellation = null,
};

pub const ParseFailure = struct {
    diagnostic: ?ParseDiagnostic = null,
};

pub fn parse(allocator: Allocator, text: []const u8) !Module {
    return parseWithSourceName(allocator, text, "", null);
}

pub fn parseWithSourceName(allocator: Allocator, text: []const u8, source_name: []const u8, failure: ?*ParseFailure) !Module {
    if (failure) |out| out.* = .{};
    var parser = initParser(allocator, text, source_name);
    return parser.parseModule() catch |err| {
        const pos = @min(parser.error_pos, text.len);
        const span = if (parser.error_span) |span|
            ast.Span{
                .start = @min(span.start, text.len),
                .end = @min(@max(span.end, span.start + 1), text.len),
            }
        else
            ast.Span{ .start = pos, .end = @min(pos + 1, text.len) };
        if (failure) |out| {
            out.diagnostic = .{
                .err = err,
                .span = span,
                .expected = parser.error_expected orelse diagnostics.expected(err),
                .found = diagnostics.foundToken(text, pos),
                .detail = parser.error_detail,
            };
        }
        return err;
    };
}

// Included files share hole IDs with their entry module. Only diagnostics use
// virtual offsets here; the include expander relocates the AST spans separately.
pub fn parseRecoveringInto(allocator: Allocator, text: []const u8, source_name: []const u8, options: ParseOptions, builder: *hole.Builder, source_offset: usize) !Module {
    if (options.failure) |out| out.* = .{};
    if (options.cancellation) |cancellation| try cancellation.check();
    var parser = initParser(allocator, text, source_name);
    parser.hole_offset = source_offset;
    parser.cancellation = options.cancellation;
    parser.recovering = true;
    parser.reject_empty_args = true;
    parser.holes = builder;

    return parser.parseModule() catch |err| {
        if (options.failure) |out| out.diagnostic = .{
            .err = err,
            .span = parser.error_span orelse .{ .start = @min(parser.error_pos, text.len), .end = @min(parser.error_pos + 1, text.len) },
            .expected = parser.error_expected orelse diagnostics.expected(err),
            .found = diagnostics.foundToken(text, @min(parser.error_pos, text.len)),
            .detail = parser.error_detail,
        };
        return err;
    };
}

fn initParser(allocator: Allocator, text: []const u8, source_name: []const u8) Parser {
    return .{
        .allocator = allocator,
        .source = text,
        .source_name = source_name,
        .pos = 0,
        .error_pos = 0,
        .error_span = null,
        .generated_page_count = 0,
        .recovering = false,
        .reject_empty_args = false,
        .holes = null,
    };
}

const Parser = struct {
    allocator: Allocator,
    source: []const u8,
    source_name: []const u8,
    pos: usize,
    error_pos: usize,
    error_span: ?ast.Span,
    error_expected: ?[]const u8 = null,
    error_detail: ?[]const u8 = null,
    unterminated_block_string: bool = false,
    generated_page_count: usize,
    recovering: bool,
    reject_empty_args: bool,
    holes: ?*hole.Builder,
    hole_offset: usize = 0,
    cancellation: ?utils.Cancellation = null,

    fn checkCanceled(self: *const Parser) !void {
        if (self.cancellation) |cancellation| try cancellation.check();
    }

    fn parseModule(self: *Parser) !Module {
        var module = Module.init();
        errdefer module.deinit(self.allocator);
        var imports_allowed = true;

        source.skipTriviaFrom(self.source, &self.pos);
        while (!self.eof()) {
            const item_start = self.pos;
            self.parseTopLevelItem(&module, &imports_allowed) catch |err| {
                if (!self.recovering or err == error.OutOfMemory or err == error.Canceled) return err;
                try self.addTopLevelHole(err, item_start);
                self.synchronizeTopLevelItem(item_start);
            };
            source.skipTriviaFrom(self.source, &self.pos);
        }
        return module;
    }

    fn parseTopLevelItem(self: *Parser, module: *Module, imports_allowed: *bool) !void {
        try self.checkCanceled();
        const item_start = self.pos;
        if (self.source[self.pos] == '@') return self.fail(error.ExpectedKeyword);

        if (try self.consumeKeyword("import")) {
            if (!imports_allowed.*) return self.failAt(item_start, error.ImportMustBeAtTop);
            const spec = try self.parseImportSpec();
            var spec_moved = false;
            errdefer if (!spec_moved) self.allocator.free(spec.text);
            try self.validateImportSpec(spec.text);
            var mode = try self.parseImportMode(spec.text);
            var mode_moved = false;
            errdefer if (!mode_moved) mode.mode.deinit(self.allocator);
            try self.consumeStatementTerminator();
            const import_index = module.imports.items.len;
            try module.imports.append(self.allocator, .{
                .spec = spec.text,
                .spec_span = spec.span,
                .mode = mode.mode,
                .alias_span = mode.alias_span,
                .span = .{ .start = item_start, .end = self.pos },
            });
            spec_moved = true;
            mode_moved = true;
            try module.top_level_items.append(self.allocator, .{ .import = import_index });
        } else if (try self.consumeKeyword("include")) {
            imports_allowed.* = false;
            source.skipTriviaFrom(self.source, &self.pos);
            if (self.pos >= self.source.len or self.source[self.pos] != '"') return self.fail(error.ExpectedString);
            const spec = try self.parseImportSpec();
            var moved = false;
            errdefer if (!moved) self.allocator.free(spec.text);
            try self.consumeStatementTerminator();
            try module.top_level_items.append(self.allocator, .{ .include = module.includes.items.len });
            try module.includes.append(self.allocator, .{
                .path = spec.text,
                .path_span = spec.span,
                .span = .{ .start = item_start, .end = self.pos },
            });
            moved = true;
        } else if (try self.consumeKeyword("fn")) {
            imports_allowed.* = false;
            const paired = self.consumePairedFunctionMarker();
            var func = try self.parseFunctionAfterKeyword(item_start, .{ .paired = paired });
            var func_moved = false;
            errdefer if (!func_moved) func.deinit(self.allocator);
            func.paired = paired;
            try module.functions.append(self.allocator, func);
            func_moved = true;
        } else if (try self.consumeKeyword("const")) {
            imports_allowed.* = false;
            var constant = try self.parseConstAfterKeyword(item_start);
            var constant_moved = false;
            errdefer if (!constant_moved) constant.deinit(self.allocator);
            try module.constants.append(self.allocator, constant);
            constant_moved = true;
        } else if (try self.consumeKeyword("enum")) {
            imports_allowed.* = false;
            var decl = try self.parseEnumAfterKeyword(item_start);
            errdefer decl.deinit(self.allocator);
            try module.enums.append(self.allocator, decl);
        } else if (try self.consumeKeyword("type")) {
            imports_allowed.* = false;
            var decl = try self.parseTypeAfterKeyword(item_start);
            errdefer decl.deinit(self.allocator);
            try module.types.append(self.allocator, decl);
        } else if (try self.consumeKeyword("document")) {
            imports_allowed.* = false;
            var statements = try self.parseBodyStatements();
            var moved_statements = false;
            defer statements.deinit(self.allocator);
            errdefer {
                if (!moved_statements) {
                    for (statements.items) |*stmt| stmt.deinit(self.allocator);
                }
            }
            const statement_start = module.document_statements.items.len;
            try module.document_statements.appendSlice(self.allocator, statements.items);
            moved_statements = true;
            const document_index = module.document_blocks.items.len;
            try module.document_blocks.append(self.allocator, .{
                .statement_start = statement_start,
                .statement_count = statements.items.len,
                .span = .{ .start = item_start, .end = self.pos },
            });
            try module.top_level_items.append(self.allocator, .{ .document = document_index });
        } else {
            imports_allowed.* = false;
            var page = try self.parsePage();
            var page_moved = false;
            errdefer if (!page_moved) page.deinit(self.allocator);
            const page_index = module.pages.items.len;
            try module.pages.append(self.allocator, page);
            page_moved = true;
            try module.top_level_items.append(self.allocator, .{ .page = page_index });
        }
    }

    fn currentErrorSpan(self: *Parser) ast.Span {
        if (self.error_span) |span| return .{
            .start = @min(span.start, self.source.len),
            .end = @min(@max(span.end, span.start), self.source.len),
        };
        const pos = @min(self.error_pos, self.source.len);
        return pointSpan(pos);
    }

    fn addTopLevelHole(self: *Parser, err: anyerror, item_start: usize) !void {
        const span = self.currentErrorSpan();
        const line = source.lineAt(self.source, span.start);
        if (err == error.UnterminatedBlockString) {
            _ = try self.addHole(.block, .block, span, err, diagnostics.foundToken(self.source, span.start));
            return;
        }
        if (err == error.InvalidImportSpec or err == error.ExpectedString) {
            _ = try self.addHole(.import_spec, .import_spec, span, if (err == error.ExpectedString) error.InvalidImportSpec else err, foundAt(self.source, span.start, line.span.end));
            return;
        }
        _ = try self.addHole(.block, .block, .{ .start = item_start, .end = @max(item_start, span.end) }, err, foundAt(self.source, span.start, line.span.end));
    }

    fn makeHoleStatementForError(self: *Parser, err: anyerror, statement_start: usize) !Statement {
        const span = self.currentErrorSpan();
        const line = source.lineAt(self.source, span.start);
        const id = try self.addHoleForParseError(err, span, line.span);
        return .{
            .span = .{ .start = statement_start, .end = @max(statement_start, span.end) },
            .kind = .{ .hole = id },
        };
    }

    fn addHoleForParseError(self: *Parser, err: anyerror, span: ast.Span, line_span: source.ByteSpan) !ast.HoleId {
        const pos = span.start;
        if (err == error.UnterminatedBlockString or self.error_expected != null or self.error_detail != null) {
            return try self.addHole(.stmt, .statement, span, err, diagnostics.foundToken(self.source, pos));
        }
        if (previousSignificantByte(self.source, pos, line_span.start) == '.') {
            return try self.addHole(.member_name, .member_name, pointSpan(pos), error.ExpectedMemberName, foundAt(self.source, pos, line_span.end));
        }
        if (isCallArgumentHole(self.source, pos, line_span.start)) {
            return try self.addHole(.call_arg, .call_arg, pointSpan(pos), error.ExpectedExpression, foundAt(self.source, pos, line_span.end));
        }
        if (err == error.ExpectedExpression or err == error.ExpectedIdentifier or err == error.ExpectedString) {
            return try self.addHole(.expr, .expression, pointSpan(pos), error.ExpectedExpression, foundAt(self.source, pos, line_span.end));
        }
        return try self.addHole(.stmt, .statement, span, err, foundAt(self.source, pos, line_span.end));
    }

    fn makeHoleExpr(self: *Parser, kind: hole.HoleKind, expected: hole.ExpectedSyntax, span: ast.Span, err: anyerror, found: ?[]const u8) !Expr {
        const id = try self.addHole(kind, expected, span, err, found);
        return .{ .hole = id };
    }

    fn addHole(self: *Parser, kind: hole.HoleKind, expected: hole.ExpectedSyntax, span: ast.Span, err: anyerror, found: ?[]const u8) !ast.HoleId {
        const builder = self.holes orelse return err;
        const id = try builder.add(kind, expected, .{ .start = span.start + self.hole_offset, .end = span.end + self.hole_offset }, err, found);
        for (builder.diagnostics.items) |*diagnostic| {
            if (diagnostic.hole_id != id) continue;
            diagnostic.expected = diagnostics.expected(err) orelse diagnostic.expected;
            if (self.error_pos == span.start) {
                diagnostic.expected = self.error_expected orelse diagnostic.expected;
                diagnostic.detail = self.error_detail;
            }
            break;
        }
        self.error_expected = null;
        self.error_detail = null;
        return id;
    }

    fn synchronizeTopLevelItem(self: *Parser, start: usize) void {
        self.synchronizeToLineEnd(start);
    }

    fn synchronizeStatement(self: *Parser, start: usize) void {
        if (self.pos <= start and self.pos < self.source.len) self.pos += 1;
        while (self.pos < self.source.len) {
            if (self.source[self.pos] == '\n') {
                self.pos += 1;
                return;
            }
            if (standaloneKeywordAt(self.source, self.pos, "end") or standaloneKeywordAt(self.source, self.pos, "else")) return;
            self.pos += 1;
        }
    }

    fn synchronizeToLineEnd(self: *Parser, start: usize) void {
        if (self.pos <= start and self.pos < self.source.len) self.pos += 1;
        while (self.pos < self.source.len) : (self.pos += 1) {
            if (self.source[self.pos] == '\n') {
                self.pos += 1;
                return;
            }
        }
    }

    const FunctionParseOptions = struct {
        paired: bool = false,
    };

    fn parseFunctionAfterKeyword(self: *Parser, start: usize, options: FunctionParseOptions) !FunctionDecl {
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
            const param_name = try self.parseIdentifierWithSpan();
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

    fn parseFunctionBody(self: *Parser, expression_body: *bool) !std.ArrayList(Statement) {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '=') {
            expression_body.* = true;
            return try self.parseInlineFunctionBody();
        }
        return try self.parseBodyStatements();
    }

    fn parseInlineFunctionBody(self: *Parser) !std.ArrayList(Statement) {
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

    fn parseConstAfterKeyword(self: *Parser, start: usize) !ConstDecl {
        const parsed_name = try self.parseIdentifierWithSpan();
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

    fn parseTypeAfterKeyword(self: *Parser, start: usize) !TypeDecl {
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

    fn parseEnumAfterKeyword(self: *Parser, start: usize) !EnumDecl {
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

    fn parseTypeDeclBody(self: *Parser, start: usize, name: ParsedName) !TypeDecl {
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

    fn parseRecordMembers(self: *Parser, fields: *std.ArrayList(ast.FieldDecl)) !void {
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

    fn parseFieldDefault(self: *Parser) !*Expr {
        const expr = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(expr);
        expr.* = try self.parseExpr();
        errdefer expr.deinit(self.allocator);
        return expr;
    }

    fn parseTypeAnnotation(self: *Parser) anyerror!ast.Type {
        if (try self.parseTypeHoleAtBoundary()) |ty| return ty;
        var ty = try self.parseFunctionTypeAnnotation();
        errdefer ty.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '?') {
            self.pos += 1;
            const optional_ty = try ast.Type.optional(self.allocator, ty);
            ty.deinit(self.allocator);
            return optional_ty;
        }
        return ty;
    }

    fn parseTypeHoleAtBoundary(self: *Parser) !?ast.Type {
        if (!self.recovering) return null;
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof()) return try self.makeHoleType(pointSpan(self.pos), "end of file");
        if (!isTypeAnnotationBoundary(self.source, self.pos)) return null;
        const line = source.lineAt(self.source, self.pos);
        return try self.makeHoleType(pointSpan(self.pos), foundAt(self.source, self.pos, line.span.end));
    }

    fn makeHoleType(self: *Parser, span: ast.Span, found: ?[]const u8) !ast.Type {
        const id = try self.addHole(.type_expr, .type_expr, span, error.ExpectedTypeAnnotation, found);
        return ast.Type.hole(id);
    }

    fn parseFunctionTypeAnnotation(self: *Parser) anyerror!ast.Type {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '(') {
            const start = self.pos;
            try self.expectChar('(');
            var params = std.ArrayList(ast.Type).empty;
            errdefer {
                for (params.items) |*param| param.deinit(self.allocator);
                params.deinit(self.allocator);
            }
            source.skipInlineSpaces(self.source, &self.pos);
            while (!self.eof() and !self.peekChar(')')) {
                var param_type = try self.parseTypeAnnotation();
                errdefer param_type.deinit(self.allocator);
                try params.append(self.allocator, param_type);
                source.skipInlineSpaces(self.source, &self.pos);
                if (!self.eof() and self.source[self.pos] == ',') {
                    self.pos += 1;
                    source.skipInlineSpaces(self.source, &self.pos);
                    continue;
                }
                break;
            }
            try self.expectChar(')');
            source.skipInlineSpaces(self.source, &self.pos);
            if (source.startsWithAt(self.source, self.pos, "->")) {
                self.pos += 2;
                source.skipInlineSpaces(self.source, &self.pos);
                var result_type = try self.parseTypeAnnotation();
                defer result_type.deinit(self.allocator);
                const function_type = try ast.Type.functionType(self.allocator, params.items, result_type);
                for (params.items) |*param| param.deinit(self.allocator);
                params.deinit(self.allocator);
                return function_type;
            }
            if (params.items.len == 1) {
                const grouped = params.items[0];
                params.deinit(self.allocator);
                return grouped;
            }
            self.pos = start;
            return self.fail(error.ExpectedTypeAnnotation);
        }

        var left = try self.parsePrimaryTypeAnnotation();
        errdefer left.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "->")) return left;
        self.pos += 2;
        source.skipInlineSpaces(self.source, &self.pos);
        var result_type = try self.parseTypeAnnotation();
        defer result_type.deinit(self.allocator);
        const function_type = try ast.Type.functionType(self.allocator, &.{left}, result_type);
        left.deinit(self.allocator);
        return function_type;
    }

    fn parsePrimaryTypeAnnotation(self: *Parser) anyerror!ast.Type {
        try self.checkCanceled();
        const name = try self.parseQualifiedTypeNameWithSpan();
        if (builtin_types.isReservedName(name.text)) {
            const builtin = builtin_types.annotation(name.text);
            self.allocator.free(name.text);
            const ty = builtin orelse return self.fail(error.InvalidTypeAnnotation);
            source.skipInlineSpaces(self.source, &self.pos);
            if (!source.startsWithAt(self.source, self.pos, "<")) return ty.clone(self.allocator);
            // Written arguments replace the default arguments of the built-in.
            var base = ty;
            base.arguments = &.{};
            base.owns_arguments = false;
            return try self.parseNamedTypeArguments(base);
        }
        const type_name = self.source[name.span.start..name.span.end];
        self.allocator.free(name.text);
        return try self.parseNamedTypeArguments(ast.Type.unresolvedNameAt(type_name, name.span));
    }

    fn parseQualifiedTypeNameWithSpan(self: *Parser) anyerror!ParsedName {
        const first = try self.parseIdentifierWithSpan();
        errdefer self.allocator.free(first.text);
        if (!source.startsWithAt(self.source, self.pos, "::")) return first;
        self.pos += 2;
        const second = try self.parseIdentifierWithSpan();
        defer self.allocator.free(second.text);
        const text = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ first.text, second.text });
        self.allocator.free(first.text);
        return .{
            .text = text,
            .span = .{ .start = first.span.start, .end = second.span.end },
        };
    }

    fn parseTypeParameters(self: *Parser) !std.ArrayList(ast.TypeParameter) {
        var parameters = std.ArrayList(ast.TypeParameter).empty;
        errdefer parameters.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "<")) return parameters;
        self.pos += 1;
        while (true) {
            source.skipTriviaFrom(self.source, &self.pos);
            const name = try self.parseIdentifierWithSpan();
            defer self.allocator.free(name.text);
            for (parameters.items) |parameter| {
                if (std.mem.eql(u8, parameter.name, name.text)) return self.failSpan(name.span, error.DuplicateTypeParameter);
            }
            try parameters.append(self.allocator, .{ .name = self.source[name.span.start..name.span.end], .span = name.span });
            source.skipTriviaFrom(self.source, &self.pos);
            if (!self.peekChar(',')) break;
            self.pos += 1;
        }
        try self.expectChar('>');
        return parameters;
    }

    fn parseTypeArguments(self: *Parser) anyerror!std.ArrayList(ast.Type) {
        var arguments = std.ArrayList(ast.Type).empty;
        errdefer {
            for (arguments.items) |*argument| argument.deinit(self.allocator);
            arguments.deinit(self.allocator);
        }
        try self.expectChar('<');
        while (true) {
            source.skipTriviaFrom(self.source, &self.pos);
            if (self.peekChar('>')) return self.fail(error.ExpectedTypeAnnotation);
            try arguments.ensureUnusedCapacity(self.allocator, 1);
            arguments.appendAssumeCapacity(try self.parseTypeAnnotation());
            source.skipTriviaFrom(self.source, &self.pos);
            if (!self.peekChar(',')) break;
            self.pos += 1;
        }
        try self.expectChar('>');
        return arguments;
    }

    fn parseNamedTypeArguments(self: *Parser, base: ast.Type) !ast.Type {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "<")) return base;
        var arguments = try self.parseTypeArguments();
        errdefer {
            for (arguments.items) |*argument| argument.deinit(self.allocator);
            arguments.deinit(self.allocator);
        }
        var result = base;
        result.arguments = try arguments.toOwnedSlice(self.allocator);
        result.owns_arguments = true;
        return result;
    }

    fn parseTypeApplication(self: *Parser) !?std.ArrayList(ast.Type) {
        if (!source.startsWithAt(self.source, self.pos, "<") or source.startsWithAt(self.source, self.pos, "<<")) return null;
        var probe = self.*;
        probe.recovering = false;
        probe.holes = null;
        var arguments = probe.parseTypeArguments() catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return null,
        };
        var transferred = false;
        defer if (!transferred) {
            for (arguments.items) |*argument| argument.deinit(self.allocator);
            arguments.deinit(self.allocator);
        };
        source.skipInlineSpaces(self.source, &probe.pos);
        if (!source.startsWithAt(probe.source, probe.pos, "(") and !source.startsWithAt(probe.source, probe.pos, "{")) return null;
        self.pos = probe.pos;
        transferred = true;
        return arguments;
    }

    fn parsePage(self: *Parser) !PageDecl {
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

    fn parseStages(self: *Parser) !ast.StagesDecl {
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

    fn parseStageInteger(self: *Parser) !ast.StagesDecl.Integer {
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

    fn parsePageNameWithSpan(self: *Parser) !ParsedName {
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

    fn resolvePageName(self: *Parser, name: []const u8, name_start: usize) ![]const u8 {
        errdefer self.allocator.free(name);
        if (names.isAnonymousPageName(name)) {
            const generated = try self.generatedPageName();
            self.allocator.free(name);
            return generated;
        }
        if (std.mem.startsWith(u8, name, "#")) return self.failAt(name_start, error.ReservedPageNamePrefix);
        return name;
    }

    fn generatedPageName(self: *Parser) ![]const u8 {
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

    const ParsedImportSpec = struct {
        text: []const u8,
        span: ast.Span,
    };

    const ParsedImportMode = struct {
        mode: ast.ImportDecl.Mode,
        alias_span: ?ast.Span = null,
    };

    fn parseImportSpec(self: *Parser) !ParsedImportSpec {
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

    fn parseImportMode(self: *Parser, spec: []const u8) !ParsedImportMode {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.consumeKeywordNoTrivia("as")) {
            source.skipInlineSpaces(self.source, &self.pos);
            if (!self.eof() and self.source[self.pos] == '*') {
                self.pos += 1;
                return .{ .mode = .{ .unqualified = true } };
            }
            if (!self.eof() and self.source[self.pos] == '{') {
                self.pos += 1;
                return .{ .mode = .{ .selected = try self.parseSelectedImportNames() } };
            }
            const alias_start = self.pos;
            const alias = try self.parseIdentifier();
            return .{
                .mode = .{ .alias = alias },
                .alias_span = .{ .start = alias_start, .end = self.pos },
            };
        }
        return .{ .mode = .{ .alias = try self.defaultImportAlias(spec), .unqualified = true } };
    }

    fn parseSelectedImportNames(self: *Parser) ![]const ast.ImportDecl.SelectedName {
        var selected = std.ArrayList(ast.ImportDecl.SelectedName).empty;
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        errdefer {
            for (selected.items) |item| self.allocator.free(item.name);
            selected.deinit(self.allocator);
        }
        while (true) {
            try self.checkCanceled();
            const item = try self.parseCallableDeclNameWithSpan();
            var moved = false;
            errdefer if (!moved) self.allocator.free(item.text);
            const entry = try seen.getOrPut(item.text);
            if (entry.found_existing) return self.failAt(item.span.start, error.DuplicateImportedName);
            try selected.append(self.allocator, .{ .name = item.text, .span = item.span });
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

    fn validateImportSpec(self: *Parser, spec: []const u8) !void {
        if (names.importSpecHasFileExtension(spec)) return self.fail(error.InvalidImportSpec);
    }

    fn defaultImportAlias(self: *Parser, spec: []const u8) ![]const u8 {
        const base = names.defaultImportAlias(spec);
        if (!source.isValidIdentifier(base)) return self.fail(error.InvalidImportAlias);
        return self.allocator.dupe(u8, base);
    }

    fn parseBodyStatements(self: *Parser) !std.ArrayList(Statement) {
        source.skipInlineSpaces(self.source, &self.pos);
        try self.expectLineBreakAfterHeader();
        return try self.parseStatementsUntilEnd(null);
    }

    fn parseStatementsUntilEnd(self: *Parser, stages: ?*?ast.StagesDecl) !std.ArrayList(Statement) {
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

    const StatementTerminator = enum {
        end,
        @"else",
    };

    const StatementBlock = struct {
        statements: std.ArrayList(Statement),
        terminator: StatementTerminator,
    };

    fn parseStatementsUntilElseOrEnd(self: *Parser) anyerror!StatementBlock {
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

    fn appendParsedStatement(self: *Parser, statements: *std.ArrayList(Statement), stages: ?*?ast.StagesDecl) anyerror!void {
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

    fn parseStatement(self: *Parser) anyerror!Statement {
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
            const name = try self.parseIdentifierWithSpan();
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

    fn parseCallSugarStatement(self: *Parser, start: usize) !Statement {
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

    fn startsExpressionAfterName(self: *Parser, name: ast.CallableName, name_end: usize) !bool {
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

    fn parseExpressionStatement(self: *Parser, start: usize) !Statement {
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

    fn parseExpr(self: *Parser) anyerror!Expr {
        try self.checkCanceled();
        return self.parseCompositionExpr();
    }

    const CompositionOperator = enum {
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

    fn peekCompositionOperator(self: *const Parser) ?CompositionOperator {
        return self.peekCompositionOperatorAt(self.pos);
    }

    fn peekCompositionOperatorAt(self: *const Parser, pos: usize) ?CompositionOperator {
        if (source.startsWithAt(self.source, pos, "|=|")) return .equal_horizontal;
        if (source.startsWithAt(self.source, pos, "/=/")) return .equal_vertical;
        if (source.startsWithAt(self.source, pos, "||")) return .horizontal;
        if (source.startsWithAt(self.source, pos, "//")) return .vertical;
        return null;
    }

    fn parseCompositionExpr(self: *Parser) anyerror!Expr {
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

    fn skipMixedCompositionTail(self: *Parser) !void {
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

    fn parseCompositionOperand(self: *Parser) !Expr {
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
    fn startsKeyword(self: *const Parser) bool {
        var end = self.pos;
        if (!scanner.scanIdentifier(self.source, &end)) return false;
        const word = self.source[self.pos..end];
        return scanner.isKeyword(word) and !std.mem.eql(u8, word, "not") and !self.startsPatchLiteral();
    }

    /// Whether a base-less patch literal `with { ... }` starts here.
    fn startsPatchLiteral(self: *const Parser) bool {
        var probe = self.pos;
        if (!scanner.consumeKeywordNoTrivia(self.source, &probe, "with")) return false;
        source.skipTriviaFrom(self.source, &probe);
        return probe < self.source.len and self.source[probe] == '{';
    }

    /// Logical operators bind weaker than selections and comparisons and
    /// stronger than composition: `or` < `and` < `not` < `|`.
    fn parseOrExpr(self: *Parser) anyerror!Expr {
        return self.parseLogicalExpr("or", .logical_or);
    }

    fn parseAndExpr(self: *Parser) anyerror!Expr {
        return self.parseLogicalExpr("and", .logical_and);
    }

    fn parseLogicalExpr(self: *Parser, comptime keyword: []const u8, comptime operation: ast.Operator) anyerror!Expr {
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

    fn parseNotExpr(self: *Parser) anyerror!Expr {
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

    fn trimExpressionSpan(self: *const Parser, start: usize, end: usize) ast.Span {
        var trimmed_end = end;
        while (trimmed_end > start and source.isInlineSpace(self.source[trimmed_end - 1])) trimmed_end -= 1;
        return .{ .start = start, .end = trimmed_end };
    }

    fn makeCompositionCall(self: *Parser, operator: CompositionOperator, operator_span: ast.Span, operands: []const Expr, spans: []const ast.Span) !Expr {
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

    fn peekSelectionOperator(self: *const Parser, operator: u8) bool {
        if (self.pos >= self.source.len or self.source[self.pos] != operator) return false;
        return operator != '|' or (self.peekCompositionOperator() == null and
            !source.startsWithAt(self.source, self.pos, "|->"));
    }

    fn parseSelectionUnionExpr(self: *Parser) anyerror!Expr {
        return self.parseSelectionExpr('|', .selection_union);
    }

    fn parseSelectionIntersectionExpr(self: *Parser) anyerror!Expr {
        return self.parseSelectionExpr('&', .selection_intersection);
    }

    fn parseSelectionExpr(self: *Parser, comptime operator: u8, comptime operation: ast.Operator) anyerror!Expr {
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

    fn parseComparisonExpr(self: *Parser) anyerror!Expr {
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
    fn parseCoalesceExpr(self: *Parser) anyerror!Expr {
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

    fn parseConcatExpr(self: *Parser) anyerror!Expr {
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

    fn parseAddSubExpr(self: *Parser) anyerror!Expr {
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

    fn parseMulDivExpr(self: *Parser) anyerror!Expr {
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

    fn parseUnaryExpr(self: *Parser) anyerror!Expr {
        return self.parseUnaryExprWith(true);
    }

    /// The operand of `e with p` stops before the next `with`, so `with`
    /// associates to the left: `t with p with q` is `(t with p) with q`.
    fn parseUnaryExprWith(self: *Parser, allow_with: bool) anyerror!Expr {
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

    fn parsePostfixExpr(self: *Parser, allow_with: bool) anyerror!Expr {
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
    fn parseRecordUpdateAfterTarget(self: *Parser, target_expr: Expr) !Expr {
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
    fn parsePatchLiteral(self: *Parser, keyword_start: usize) anyerror!Expr {
        const keyword_span: ast.Span = .{ .start = keyword_start, .end = keyword_start + "with".len };
        const body = try self.parsePatchBody();
        return .{ .patch = .{ .keyword_span = keyword_span, .fields = body.fields, .body_span = body.span } };
    }

    const PatchBody = struct {
        fields: std.ArrayList(ast.RecordUpdateFieldExpr),
        span: ast.Span,

        fn deinit(self: *PatchBody, allocator: std.mem.Allocator) void {
            for (self.fields.items) |*field| field.deinit(allocator);
            self.fields.deinit(allocator);
        }
    };

    /// `{ path = value, path with patch, ... }`, separated by commas or lines.
    fn parsePatchBody(self: *Parser) anyerror!PatchBody {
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
            errdefer {
                for (path.items) |*segment| segment.deinit(self.allocator);
                path.deinit(self.allocator);
            }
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
            source.skipTriviaFrom(self.source, &self.pos);
            if (!self.eof() and self.source[self.pos] == ',') {
                self.pos += 1;
                source.skipTriviaFrom(self.source, &self.pos);
                continue;
            }
        }
        const body_end = self.pos;
        if (self.eof() or !self.peekChar('}')) {
            if (!self.recovering) return self.fail(error.ExpectedPunctuation);
        } else {
            try self.expectChar('}');
        }
        return .{ .fields = fields, .span = .{ .start = body_start, .end = body_end } };
    }

    fn parseRecordPathSegment(self: *Parser) !ast.RecordPathSegment {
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

    fn parseApplyAfterCallee(self: *Parser, expr: Expr) !Expr {
        const callee = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(callee);
        callee.* = expr;
        var parsed = try self.parseArguments(.inline_only);
        return .{ .apply = .{ .callee = callee, .args = parsed.args, .arg_spans = parsed.spans, .arg_names = parsed.takeNames() } };
    }

    const ParsedArguments = struct {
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

    const ArgumentLayout = enum { inline_only, multiline };

    /// `( [Arg {, Arg}] )` where `Arg = Expression | Identifier "=" Expression`.
    /// Positional arguments precede named ones and each name occurs once.
    fn parseArguments(self: *Parser, comptime layout: ArgumentLayout) !ParsedArguments {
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

    fn skipArgumentTrivia(self: *Parser, comptime layout: ArgumentLayout) void {
        switch (layout) {
            .inline_only => source.skipInlineSpaces(self.source, &self.pos),
            .multiline => source.skipTriviaFrom(self.source, &self.pos),
        }
    }

    /// Consumes `name =` when an argument is named. A single `=` cannot occur
    /// in an expression, so an identifier followed by `=` but not `==` names
    /// a parameter.
    fn parseArgumentName(self: *Parser, comptime layout: ArgumentLayout) !?ast.ArgumentName {
        var probe = self.pos;
        if (!scanner.scanIdentifier(self.source, &probe)) return null;
        const name_end = probe;
        while (probe < self.source.len and source.isInlineSpace(self.source[probe])) probe += 1;
        if (probe >= self.source.len or self.source[probe] != '=') return null;
        if (probe + 1 < self.source.len and self.source[probe + 1] == '=') return null;
        const span = ast.Span{ .start = self.pos, .end = name_end };
        const text = self.source[span.start..span.end];
        if (source.isReservedIdentifier(text)) return self.failSpan(span, error.ReservedIdentifier);
        const name = ast.ArgumentName{ .name = try self.allocator.dupe(u8, text), .span = span };
        self.pos = probe + 1;
        self.skipArgumentTrivia(layout);
        return name;
    }

    fn parsePrimaryExpr(self: *Parser) anyerror!Expr {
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
        var name = try self.parseCallableName();
        var name_owned = true;
        errdefer if (name_owned) name.deinit(self.allocator);
        source.skipInlineSpaces(self.source, &self.pos);
        if (!name.isQualified() and std.mem.eql(u8, name.name, "none")) {
            if (self.eof() or (self.source[self.pos] != '(' and self.source[self.pos] != '.')) {
                name.deinit(self.allocator);
                return .none;
            }
        }
        if (!name.isQualified() and (std.mem.eql(u8, name.name, "true") or std.mem.eql(u8, name.name, "false"))) {
            if (self.eof() or (self.source[self.pos] != '(' and self.source[self.pos] != '.')) {
                const value = std.mem.eql(u8, name.name, "true");
                name.deinit(self.allocator);
                return .{ .boolean = value };
            }
        }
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

    fn takeQualifiedNameText(self: *Parser, name: ast.CallableName) ![]const u8 {
        if (name.qualifier) |qualifier| {
            defer self.allocator.free(qualifier);
            defer self.allocator.free(name.name);
            return try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ qualifier, name.name });
        }
        return name.name;
    }

    fn parseRecordLiteralAfterName(self: *Parser, type_name: []const u8, type_name_span: ?ast.Span) !Expr {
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
            errdefer self.allocator.free(field_name.text);
            source.skipInlineSpaces(self.source, &self.pos);
            try self.expectChar('=');
            const value = try self.parseExpr();
            fields.appendAssumeCapacity(.{
                .name = field_name.text,
                .name_span = field_name.span,
                .value = value,
            });
            source.skipTriviaFrom(self.source, &self.pos);
            if (!self.eof() and self.source[self.pos] == ',') {
                self.pos += 1;
                source.skipTriviaFrom(self.source, &self.pos);
                continue;
            }
        }
        try self.expectChar('}');
        return .{ .record = .{
            .type_name = type_name,
            .type_name_span = type_name_span,
            .fields = fields,
        } };
    }

    fn startsLambdaExpr(self: *Parser) bool {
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

    fn parseLambdaExpr(self: *Parser) !Expr {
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
            const param_name = try self.parseIdentifierWithSpan();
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

    fn parseCallAfterName(self: *Parser, name: ast.CallableName) anyerror!ast.CallExpr {
        var callee = name;
        errdefer callee.deinit(self.allocator);
        var parsed = try self.parseArguments(.multiline);
        return .{ .callee = callee, .args = parsed.args, .arg_spans = parsed.spans, .arg_names = parsed.takeNames() };
    }

    fn expectCallClose(self: *Parser) !void {
        self.expectChar(')') catch |err| {
            if (!self.recovering or err != error.ExpectedPunctuation) return err;
            _ = try self.addHole(.call_arg, .call_arg, self.currentErrorSpan(), err, diagnostics.foundToken(self.source, self.pos));
        };
    }

    fn makeUnaryStringCall(self: *Parser, name: ast.CallableName, text: ast.StringLiteral) !ast.CallExpr {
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

    const PropertySetTarget = struct {
        target: Expr,
        path: std.ArrayList(ast.RecordPathSegment),
    };

    fn propertySetTargetFromMember(self: *Parser, target: Expr, member_name: ParsedName) !PropertySetTarget {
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

    fn clonePropertySetRoot(self: *Parser, target: Expr, path: *std.ArrayList(ast.RecordPathSegment)) !Expr {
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

    fn parseMemberAssignmentStatement(self: *Parser, start: usize) !?Statement {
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

    fn parseCallTargetExpr(self: *Parser) !Expr {
        var expr = try self.parsePrimaryExpr();
        errdefer expr.deinit(self.allocator);
        while (true) {
            source.skipInlineSpaces(self.source, &self.pos);
            if (self.eof() or self.source[self.pos] != '(') return expr;
            expr = try self.parseApplyAfterCallee(expr);
        }
    }

    fn parseMemberExprAfterTarget(self: *Parser, target: Expr) !Expr {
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

    fn makeMemberExpr(self: *Parser, target: Expr, member_name: ParsedName, name_hole: ?ast.HoleId) !Expr {
        const target_ptr = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(target_ptr);
        target_ptr.* = target;
        return .{ .member = .{ .target = target_ptr, .name = member_name.text, .name_span = member_name.span, .name_hole = name_hole } };
    }

    fn makeOptionalCheckExpr(self: *Parser, target: Expr) !Expr {
        const target_ptr = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(target_ptr);
        target_ptr.* = target;
        return .{ .optional_check = .{ .target = target_ptr } };
    }

    fn makeCoalesceExpr(self: *Parser, target: Expr, fallback: Expr) !Expr {
        const target_ptr = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(target_ptr);
        const fallback_ptr = try self.allocator.create(Expr);
        errdefer self.allocator.destroy(fallback_ptr);
        target_ptr.* = target;
        fallback_ptr.* = fallback;
        return .{ .coalesce = .{ .target = target_ptr, .fallback = fallback_ptr } };
    }

    fn makeOperation(self: *Parser, operator: ast.Operator, operands: []const Expr, span: ?ast.Span) !Expr {
        var args = std.ArrayList(Expr).empty;
        errdefer args.deinit(self.allocator);
        try args.appendSlice(self.allocator, operands);
        return .{ .operation = .{ .operator = operator, .args = args, .span = span } };
    }

    fn parseConstraintValue(self: *Parser) !Expr {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.atStatementBoundary()) {
            if (!self.recovering) return self.fail(error.ExpectedExpression);
            return self.makeHoleExpr(.expr, .expression, pointSpan(self.pos), error.ExpectedExpression, diagnostics.foundToken(self.source, self.pos));
        }
        return self.parseExpr();
    }

    /// `~ e`: `e` is an ordinary expression typed as `Constraints`.
    fn parseConstraintAddition(self: *Parser) !ConstraintDecl {
        var expr = try self.parseConstraintValue();
        errdefer expr.deinit(self.allocator);
        return .{ .action = .add, .expr = expr, .syntax = self.relationSyntax(expr) };
    }

    /// `~!~ m [== e]`: `m` is a member expression naming an anchor or a
    /// dimension; `e` is parsed as the right operand of a comparison.
    fn parseConstraintUpdate(self: *Parser) !ConstraintDecl {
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
    fn relationSyntax(self: *const Parser, expr: Expr) ?ConstraintDecl.Syntax {
        if (expr != .operation or expr.operation.operator != .eq or expr.operation.args.items.len != 2) return null;
        if (expr.operation.arg_spans.items.len != 2) return null;
        return self.relationSides(expr.operation.args.items[0], expr.operation.args.items[1], expr.operation.arg_spans.items[1]);
    }

    fn relationSides(self: *const Parser, target: Expr, right: Expr, right_span: ast.Span) ?ConstraintDecl.Syntax {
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
    fn endpointSpan(expr: Expr) ?ast.Span {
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

    fn isDimensionName(name: []const u8) bool {
        return std.mem.eql(u8, name, "width") or std.mem.eql(u8, name, "height");
    }

    fn parseLineTextLiteral(self: *Parser) !ast.StringLiteral {
        source.skipInlineSpaces(self.source, &self.pos);
        const start = self.pos;
        while (!self.eof() and self.source[self.pos] != '\n') {
            self.pos += 1;
        }
        const raw = trimRightSpaces(self.source[start..self.pos]);
        return .{
            .text = try self.allocator.dupe(u8, raw),
            .source_span = .{ .start = start, .end = start + raw.len },
        };
    }

    fn parseChevronBlockStringLiteral(self: *Parser) !ast.StringLiteral {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "<<")) return self.fail(error.ExpectedString);
        const opening = self.pos;
        self.pos += 2;
        try self.expectLineBreakAfterHeader();

        const content_start = self.pos;
        while (!self.eof()) {
            const raw_line_end = std.mem.indexOfScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len;
            if (source.chevronTerminatorEnd(self.source, self.pos)) |end| {
                const raw = self.source[content_start..self.pos];
                const bounds = normalizedBlockStringBounds(raw);
                self.pos = end;
                return .{
                    .text = try self.allocator.dupe(u8, raw[bounds.start..bounds.end]),
                    .source_span = .{
                        .start = content_start + bounds.start,
                        .end = content_start + bounds.end,
                    },
                };
            }
            self.pos = if (raw_line_end < self.source.len) raw_line_end + 1 else raw_line_end;
        }
        self.unterminated_block_string = true;
        return self.failSpan(.{ .start = opening, .end = opening + 2 }, error.UnterminatedBlockString);
    }

    fn parseNumber(self: *Parser) !f32 {
        source.skipTriviaFrom(self.source, &self.pos);
        const start = self.pos;
        var saw_dot = false;
        while (!self.eof()) {
            const ch = self.source[self.pos];
            if (std.ascii.isDigit(ch)) {
                self.pos += 1;
                continue;
            }
            if (ch == '.' and !saw_dot) {
                saw_dot = true;
                self.pos += 1;
                continue;
            }
            break;
        }
        if (start == self.pos) return self.fail(error.ExpectedNumber);
        const token = self.source[start..self.pos];
        const value = try std.fmt.parseFloat(f32, token);
        if (!std.math.isFinite(value)) return self.failSpan(.{ .start = start, .end = self.pos }, error.NumberLiteralOutOfRange);
        return value;
    }

    fn startsNumberLiteral(self: *Parser) bool {
        if (self.eof()) return false;
        const ch = self.source[self.pos];
        return std.ascii.isDigit(ch);
    }

    fn parseString(self: *Parser) ![]const u8 {
        const literal = try self.parseStringLiteral();
        return literal.text;
    }

    fn parseStringLiteral(self: *Parser) !ast.StringLiteral {
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != '"') return self.fail(error.ExpectedString);
        self.pos += 1;

        const start = self.pos;
        while (!self.eof()) {
            const ch = self.source[self.pos];
            self.pos += 1;
            if (ch == '"') {
                const end = self.pos - 1;
                return .{
                    .text = try self.allocator.dupe(u8, self.source[start..end]),
                    .source_span = .{ .start = start, .end = end },
                };
            }
        }
        return self.fail(error.UnterminatedString);
    }

    fn startsColorLiteral(self: *Parser) bool {
        return self.pos + 1 < self.source.len and self.source[self.pos] == 'c' and self.source[self.pos + 1] == '"';
    }

    fn parseColorLiteralString(self: *Parser) ![]const u8 {
        if (!self.startsColorLiteral()) return self.fail(error.ExpectedString);
        self.pos += 1;
        const raw = try self.parseString();
        errdefer self.allocator.free(raw);
        const normalized = (try color_utils.normalizeAlloc(self.allocator, raw)) orelse return self.fail(error.InvalidColorLiteral);
        self.allocator.free(raw);
        return normalized;
    }

    const NameKind = enum {
        identifier,
        callable,
    };

    const ParsedName = struct {
        text: []const u8,
        span: ast.Span,
    };

    fn parseIdentifier(self: *Parser) ![]const u8 {
        return (try self.parseIdentifierWithSpan()).text;
    }

    fn parseIdentifierWithSpan(self: *Parser) !ParsedName {
        return self.parseNameWithSpan(.identifier);
    }

    fn parseCallableDeclNameWithSpan(self: *Parser) !ParsedName {
        return self.parseNameWithSpan(.callable);
    }

    fn parseCallableName(self: *Parser) !ast.CallableName {
        source.skipTriviaFrom(self.source, &self.pos);
        const first_start = self.pos;
        const first = try self.parseName(.identifier);
        errdefer self.allocator.free(first);
        const first_span: ast.Span = .{ .start = first_start, .end = self.pos };
        if (source.startsWithAt(self.source, self.pos, "::")) {
            self.pos += 2;
            source.skipTriviaFrom(self.source, &self.pos);
            const name_start = self.pos;
            if (self.recovering and (self.eof() or !source.isIdentifierStart(self.source[self.pos]))) {
                const line = source.lineAt(self.source, name_start);
                const hole_id = try self.addHole(.name, .name, pointSpan(name_start), error.ExpectedIdentifier, foundAt(self.source, name_start, line.span.end));
                const name = try self.allocator.dupe(u8, "");
                return .{
                    .qualifier = first,
                    .name = name,
                    .name_hole = hole_id,
                    .qualifier_span = first_span,
                    .name_span = pointSpan(name_start),
                    .span = .{ .start = first_span.start, .end = name_start },
                };
            }
            const name = try self.parseName(.callable);
            return .{
                .qualifier = first,
                .name = name,
                .qualifier_span = first_span,
                .name_span = .{ .start = name_start, .end = self.pos },
                .span = .{ .start = first_span.start, .end = self.pos },
            };
        }
        if (!self.eof() and self.source[self.pos] == '!' and !source.startsWithAt(self.source, self.pos, "!=")) {
            self.pos += 1;
            const name = try std.fmt.allocPrint(self.allocator, "{s}!", .{first});
            self.allocator.free(first);
            return .{
                .name = name,
                .name_span = .{ .start = first_span.start, .end = self.pos },
                .span = .{ .start = first_span.start, .end = self.pos },
            };
        }
        return .{
            .name = first,
            .name_span = first_span,
            .span = first_span,
        };
    }

    fn parseName(self: *Parser, kind: NameKind) ![]const u8 {
        return (try self.parseNameWithSpan(kind)).text;
    }

    fn parseNameWithSpan(self: *Parser, kind: NameKind) !ParsedName {
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof()) return self.fail(error.ExpectedIdentifier);
        const start = self.pos;
        if (!source.isIdentifierStart(self.source[self.pos])) return self.fail(error.ExpectedIdentifier);
        self.pos += 1;
        while (!self.eof() and source.isIdentifierContinue(self.source[self.pos])) {
            self.pos += 1;
        }
        const ident_end = self.pos;
        if (kind == .callable and !self.eof() and self.source[self.pos] == '!' and !source.startsWithAt(self.source, self.pos, "!=")) {
            self.pos += 1;
        }
        const base = self.source[start..ident_end];
        const ident = self.source[start..self.pos];
        if (source.isReservedIdentifier(base)) return self.fail(error.ReservedIdentifier);
        return .{
            .text = try self.allocator.dupe(u8, ident),
            .span = .{ .start = start, .end = self.pos },
        };
    }

    fn expectKeyword(self: *Parser, keyword: []const u8) !void {
        if (!try self.consumeKeyword(keyword)) return self.fail(error.ExpectedKeyword);
    }

    fn consumeKeyword(self: *Parser, keyword: []const u8) !bool {
        try self.checkCanceled();
        source.skipTriviaFrom(self.source, &self.pos);
        return self.consumeKeywordNoTrivia(keyword);
    }

    fn consumeKeywordNoTrivia(self: *Parser, keyword: []const u8) bool {
        return scanner.consumeKeywordNoTrivia(self.source, &self.pos, keyword);
    }

    fn consumePairedFunctionMarker(self: *Parser) bool {
        if (!source.startsWithAt(self.source, self.pos, "/!")) return false;
        self.pos += 2;
        return true;
    }

    fn expectChar(self: *Parser, comptime ch: u8) !void {
        try self.checkCanceled();
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != ch) {
            const err = self.fail(error.ExpectedPunctuation);
            self.error_expected = std.fmt.comptimePrint("'{c}'", .{ch});
            return err;
        }
        self.pos += 1;
    }

    fn expectEqualityOperator(self: *Parser) !void {
        source.skipTriviaFrom(self.source, &self.pos);
        if (source.startsWithAt(self.source, self.pos, "==")) {
            self.pos += 2;
            return;
        }
        return self.fail(error.ExpectedEqualityOperator);
    }

    fn consumeConstraintMarker(self: *Parser) bool {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != '~') return false;
        self.pos += 1;
        return true;
    }

    fn consumeConstraintUpdateMarker(self: *Parser) bool {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "~!~")) return false;
        self.pos += "~!~".len;
        return true;
    }

    fn expectLineBreakAfterHeader(self: *Parser) !void {
        source.skipInlineSpaces(self.source, &self.pos);
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) source.skipLineComment(self.source, &self.pos);
        try self.expectLineBreak();
    }

    fn expectLineBreak(self: *Parser) !void {
        if (self.eof()) return;
        if (self.source[self.pos] != '\n') return self.fail(error.ExpectedLineBreak);
        self.pos += 1;
    }

    fn consumeStatementTerminator(self: *Parser) !void {
        source.skipInlineSpaces(self.source, &self.pos);
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) {
            source.skipLineComment(self.source, &self.pos);
            return;
        }
        if (!self.eof() and self.source[self.pos] == ';') {
            self.pos += 1;
            source.skipInlineSpaces(self.source, &self.pos);
        }
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) source.skipLineComment(self.source, &self.pos);
    }

    fn atStatementBoundary(self: *Parser) bool {
        return scanner.atStatementBoundary(self.source, self.pos);
    }

    fn peekSimpleAssignment(self: *Parser) bool {
        var probe = self.pos;
        source.skipTriviaFrom(self.source, &probe);
        if (!scanner.scanIdentifier(self.source, &probe)) return false;
        while (probe < self.source.len and source.isInlineSpace(self.source[probe])) probe += 1;
        if (probe >= self.source.len or self.source[probe] != '=') return false;
        if (probe + 1 < self.source.len and self.source[probe + 1] == '=') return false;
        return true;
    }

    fn peekKeyword(self: *Parser, keyword: []const u8) bool {
        var probe = self.pos;
        source.skipTriviaFrom(self.source, &probe);
        return scanner.consumeKeywordNoTrivia(self.source, &probe, keyword);
    }

    fn peekStandaloneKeyword(self: *Parser, keyword: []const u8) bool {
        var probe = self.pos;
        source.skipTriviaFrom(self.source, &probe);
        if (probe + keyword.len > self.source.len) return false;
        if (!std.mem.eql(u8, self.source[probe .. probe + keyword.len], keyword)) return false;
        const end = probe + keyword.len;
        if (end < self.source.len and source.isIdentifierContinue(self.source[end])) return false;
        probe = end;
        while (probe < self.source.len and source.isInlineSpace(self.source[probe])) probe += 1;
        return probe == self.source.len or self.source[probe] == '\n' or source.lineCommentMarkerLength(self.source, probe) != null;
    }

    fn consumeStandaloneKeyword(self: *Parser, keyword: []const u8) !void {
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.consumeKeywordNoTrivia(keyword)) return self.fail(error.ExpectedKeyword);
        source.skipInlineSpaces(self.source, &self.pos);
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) source.skipLineComment(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '\n') self.pos += 1;
    }

    fn peekChar(self: *Parser, ch: u8) bool {
        source.skipTriviaFrom(self.source, &self.pos);
        return !self.eof() and self.source[self.pos] == ch;
    }

    fn eof(self: *Parser) bool {
        return self.pos >= self.source.len;
    }

    fn fail(self: *Parser, err: anyerror) anyerror {
        return self.failAt(self.pos, err);
    }

    fn failAt(self: *Parser, pos: usize, err: anyerror) anyerror {
        return self.failSpan(diagnostics.foundSpan(self.source, pos), err);
    }

    fn failSpan(self: *Parser, span: ast.Span, err: anyerror) anyerror {
        self.error_pos = @min(span.start, self.source.len);
        self.error_span = span;
        self.error_expected = null;
        self.error_detail = null;
        return err;
    }
};

fn standaloneKeywordAt(text: []const u8, pos: usize, keyword: []const u8) bool {
    if (pos + keyword.len > text.len) return false;
    if (pos > 0 and source.isIdentifierContinue(text[pos - 1])) return false;
    if (!std.mem.eql(u8, text[pos .. pos + keyword.len], keyword)) return false;
    const after = pos + keyword.len;
    return after >= text.len or !source.isIdentifierContinue(text[after]);
}

fn previousSignificantByte(text: []const u8, pos: usize, lower_bound: usize) ?u8 {
    var cursor = @min(pos, text.len);
    while (cursor > lower_bound) {
        cursor -= 1;
        if (source.isInlineSpace(text[cursor])) continue;
        return text[cursor];
    }
    return null;
}

fn isCallArgumentHole(text: []const u8, pos: usize, lower_bound: usize) bool {
    const previous = previousSignificantByte(text, pos, lower_bound) orelse return false;
    if (previous == '(' or previous == ',') return true;
    if (pos < text.len and (text[pos] == ',' or text[pos] == ')')) return true;
    return false;
}

fn isTypeAnnotationBoundary(text: []const u8, pos: usize) bool {
    if (pos >= text.len) return true;
    if (source.lineCommentMarkerLength(text, pos) != null) return true;
    return switch (text[pos]) {
        '\n', ',', ')', '}', '>', '=' => true,
        else => standaloneKeywordAt(text, pos, "end") or standaloneKeywordAt(text, pos, "else"),
    };
}

fn foundAt(text: []const u8, pos: usize, line_end: usize) []const u8 {
    if (pos >= text.len) return "end of file";
    if (pos >= line_end or text[pos] == '\n') return "line break";
    return diagnostics.foundToken(text, pos);
}

fn pointSpan(pos: usize) ast.Span {
    return .{ .start = pos, .end = pos };
}

fn functionBodyReturns(statements: []const Statement) bool {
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

fn normalizedBlockStringBounds(raw: []const u8) ast.Span {
    var start: usize = 0;
    var end: usize = raw.len;
    if (start < end and raw[start] == '\n') start += 1;
    if (start < end and raw[end - 1] == '\n') end -= 1;
    return .{ .start = start, .end = end };
}

fn trimRightSpaces(raw: []const u8) []const u8 {
    var end = raw.len;
    while (end > 0 and source.isInlineSpace(raw[end - 1])) end -= 1;
    return raw[0..end];
}
