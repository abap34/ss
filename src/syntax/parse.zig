const std = @import("std");
const ast = @import("ast").Surface;
const diagnostics = @import("diagnostics.zig");
const hole = @import("hole.zig");
const scanner = @import("scanner.zig");
const utils = @import("utils");
const source = utils.source;
const declaration_parser = @import("parse/declarations.zig");
const type_parser = @import("parse/types.zig");
const statement_parser = @import("parse/statements.zig");
const expression_parser = @import("parse/expressions.zig");
const lexical_parser = @import("parse/lexical.zig");

const Allocator = std.mem.Allocator;
const Module = ast.Module;
const Statement = ast.Statement;
const Expr = ast.Expr;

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

pub const Parser = struct {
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

    pub fn checkCanceled(self: *const Parser) !void {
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

    pub fn currentErrorSpan(self: *Parser) ast.Span {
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

    pub fn makeHoleStatementForError(self: *Parser, err: anyerror, statement_start: usize) !Statement {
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

    pub fn makeHoleExpr(self: *Parser, kind: hole.HoleKind, expected: hole.ExpectedSyntax, span: ast.Span, err: anyerror, found: ?[]const u8) !Expr {
        const id = try self.addHole(kind, expected, span, err, found);
        return .{ .hole = id };
    }

    pub fn addHole(self: *Parser, kind: hole.HoleKind, expected: hole.ExpectedSyntax, span: ast.Span, err: anyerror, found: ?[]const u8) !ast.HoleId {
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

    pub fn synchronizeStatement(self: *Parser, start: usize) void {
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

    pub const parseFunctionAfterKeyword = declaration_parser.parseFunctionAfterKeyword;
    pub const parseFunctionBody = declaration_parser.parseFunctionBody;
    pub const parseInlineFunctionBody = declaration_parser.parseInlineFunctionBody;
    pub const parseConstAfterKeyword = declaration_parser.parseConstAfterKeyword;
    pub const parseTypeAfterKeyword = declaration_parser.parseTypeAfterKeyword;
    pub const parseEnumAfterKeyword = declaration_parser.parseEnumAfterKeyword;
    pub const parseTypeDeclBody = declaration_parser.parseTypeDeclBody;
    pub const parseRecordMembers = declaration_parser.parseRecordMembers;
    pub const parseFieldDefault = declaration_parser.parseFieldDefault;
    pub const parsePage = declaration_parser.parsePage;
    pub const parseStages = declaration_parser.parseStages;
    pub const parseStageInteger = declaration_parser.parseStageInteger;
    pub const parsePageNameWithSpan = declaration_parser.parsePageNameWithSpan;
    pub const resolvePageName = declaration_parser.resolvePageName;
    pub const generatedPageName = declaration_parser.generatedPageName;
    pub const parseImportSpec = declaration_parser.parseImportSpec;
    pub const parseImportMode = declaration_parser.parseImportMode;
    pub const parseSelectedImportNames = declaration_parser.parseSelectedImportNames;
    pub const validateImportSpec = declaration_parser.validateImportSpec;
    pub const defaultImportAlias = declaration_parser.defaultImportAlias;

    pub const parseTypeAnnotation = type_parser.parseTypeAnnotation;
    pub const parseTypeHoleAtBoundary = type_parser.parseTypeHoleAtBoundary;
    pub const makeHoleType = type_parser.makeHoleType;
    pub const parseFunctionTypeAnnotation = type_parser.parseFunctionTypeAnnotation;
    pub const parsePrimaryTypeAnnotation = type_parser.parsePrimaryTypeAnnotation;
    pub const parseQualifiedTypeNameWithSpan = type_parser.parseQualifiedTypeNameWithSpan;
    pub const parseTypeParameters = type_parser.parseTypeParameters;
    pub const parseTypeArguments = type_parser.parseTypeArguments;
    pub const parseNamedTypeArguments = type_parser.parseNamedTypeArguments;
    pub const parseTypeApplication = type_parser.parseTypeApplication;

    pub const parseBodyStatements = statement_parser.parseBodyStatements;
    pub const parseStatementsUntilEnd = statement_parser.parseStatementsUntilEnd;
    pub const parseStatementBlock = statement_parser.parseStatementBlock;
    pub const appendParsedStatement = statement_parser.appendParsedStatement;
    pub const parseStatement = statement_parser.parseStatement;
    pub const parseCallSugarStatement = statement_parser.parseCallSugarStatement;
    pub const startsExpressionAfterName = statement_parser.startsExpressionAfterName;
    pub const parseExpressionStatement = statement_parser.parseExpressionStatement;
    pub const propertySetTargetFromMember = statement_parser.propertySetTargetFromMember;
    pub const clonePropertySetRoot = statement_parser.clonePropertySetRoot;
    pub const parseMemberAssignmentStatement = statement_parser.parseMemberAssignmentStatement;
    pub const parseConstraintValue = statement_parser.parseConstraintValue;
    pub const parseConstraintAddition = statement_parser.parseConstraintAddition;
    pub const parseConstraintUpdate = statement_parser.parseConstraintUpdate;
    pub const relationSyntax = statement_parser.relationSyntax;
    pub const relationSides = statement_parser.relationSides;

    pub const parseExpr = expression_parser.parseExpr;
    pub const peekCompositionOperator = expression_parser.peekCompositionOperator;
    pub const peekCompositionOperatorAt = expression_parser.peekCompositionOperatorAt;
    pub const parseCompositionExpr = expression_parser.parseCompositionExpr;
    pub const skipMixedCompositionTail = expression_parser.skipMixedCompositionTail;
    pub const parseCompositionOperand = expression_parser.parseCompositionOperand;
    pub const startsKeyword = expression_parser.startsKeyword;
    pub const startsPatchLiteral = expression_parser.startsPatchLiteral;
    pub const parseOperand = expression_parser.parseOperand;
    pub const parseOrExpr = expression_parser.parseOrExpr;
    pub const parseAndExpr = expression_parser.parseAndExpr;
    pub const parseLogicalExpr = expression_parser.parseLogicalExpr;
    pub const parseNotExpr = expression_parser.parseNotExpr;
    pub const trimExpressionSpan = expression_parser.trimExpressionSpan;
    pub const makeCompositionCall = expression_parser.makeCompositionCall;
    pub const peekSelectionOperator = expression_parser.peekSelectionOperator;
    pub const parseSelectionUnionExpr = expression_parser.parseSelectionUnionExpr;
    pub const parseSelectionIntersectionExpr = expression_parser.parseSelectionIntersectionExpr;
    pub const parseSelectionExpr = expression_parser.parseSelectionExpr;
    pub const parseComparisonExpr = expression_parser.parseComparisonExpr;
    pub const parseCoalesceExpr = expression_parser.parseCoalesceExpr;
    pub const parseConcatExpr = expression_parser.parseConcatExpr;
    pub const parseAddSubExpr = expression_parser.parseAddSubExpr;
    pub const parseMulDivExpr = expression_parser.parseMulDivExpr;
    pub const parseUnaryExpr = expression_parser.parseUnaryExpr;
    pub const parseUnaryExprWith = expression_parser.parseUnaryExprWith;
    pub const parsePostfixExpr = expression_parser.parsePostfixExpr;
    pub const parseRecordUpdateAfterTarget = expression_parser.parseRecordUpdateAfterTarget;
    pub const parsePatchLiteral = expression_parser.parsePatchLiteral;
    pub const parsePatchBody = expression_parser.parsePatchBody;
    pub const parseRecordPathSegment = expression_parser.parseRecordPathSegment;
    pub const parseApplyAfterCallee = expression_parser.parseApplyAfterCallee;
    pub const parseArguments = expression_parser.parseArguments;
    pub const skipArgumentTrivia = expression_parser.skipArgumentTrivia;
    pub const parseArgumentName = expression_parser.parseArgumentName;
    pub const parsePrimaryExpr = expression_parser.parsePrimaryExpr;
    pub const takeQualifiedNameText = expression_parser.takeQualifiedNameText;
    pub const parseRecordLiteralAfterName = expression_parser.parseRecordLiteralAfterName;
    pub const startsLambdaExpr = expression_parser.startsLambdaExpr;
    pub const parseLambdaExpr = expression_parser.parseLambdaExpr;
    pub const parseCallAfterName = expression_parser.parseCallAfterName;
    pub const expectCallClose = expression_parser.expectCallClose;
    pub const makeUnaryStringCall = expression_parser.makeUnaryStringCall;
    pub const parseCallTargetExpr = expression_parser.parseCallTargetExpr;
    pub const parseMemberExprAfterTarget = expression_parser.parseMemberExprAfterTarget;
    pub const makeMemberExpr = expression_parser.makeMemberExpr;
    pub const makeOptionalCheckExpr = expression_parser.makeOptionalCheckExpr;
    pub const makeCoalesceExpr = expression_parser.makeCoalesceExpr;
    pub const makeOperation = expression_parser.makeOperation;

    pub const parseLineTextLiteral = lexical_parser.parseLineTextLiteral;
    pub const parseChevronBlockStringLiteral = lexical_parser.parseChevronBlockStringLiteral;
    pub const parseNumber = lexical_parser.parseNumber;
    pub const startsNumberLiteral = lexical_parser.startsNumberLiteral;
    pub const parseString = lexical_parser.parseString;
    pub const parseStringLiteral = lexical_parser.parseStringLiteral;
    pub const startsColorLiteral = lexical_parser.startsColorLiteral;
    pub const parseColorLiteralString = lexical_parser.parseColorLiteralString;
    pub const parseIdentifier = lexical_parser.parseIdentifier;
    pub const parseIdentifierWithSpan = lexical_parser.parseIdentifierWithSpan;
    pub const parseCallableDeclNameWithSpan = lexical_parser.parseCallableDeclNameWithSpan;
    pub const parseBindingNameWithSpan = lexical_parser.parseBindingNameWithSpan;
    pub const rejectLiteralName = lexical_parser.rejectLiteralName;
    pub const parseCallableName = lexical_parser.parseCallableName;
    pub const parseName = lexical_parser.parseName;
    pub const parseNameWithSpan = lexical_parser.parseNameWithSpan;

    pub fn expectKeyword(self: *Parser, keyword: []const u8) !void {
        if (!try self.consumeKeyword(keyword)) return self.fail(error.ExpectedKeyword);
    }

    pub fn consumeKeyword(self: *Parser, keyword: []const u8) !bool {
        try self.checkCanceled();
        source.skipTriviaFrom(self.source, &self.pos);
        return self.consumeKeywordNoTrivia(keyword);
    }

    pub fn consumeKeywordNoTrivia(self: *Parser, keyword: []const u8) bool {
        return scanner.consumeKeywordNoTrivia(self.source, &self.pos, keyword);
    }

    fn consumePairedFunctionMarker(self: *Parser) bool {
        if (!source.startsWithAt(self.source, self.pos, "/!")) return false;
        self.pos += 2;
        return true;
    }

    pub fn expectChar(self: *Parser, comptime ch: u8) !void {
        try self.checkCanceled();
        source.skipTriviaFrom(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != ch) {
            const err = self.fail(error.ExpectedPunctuation);
            self.error_expected = std.fmt.comptimePrint("'{c}'", .{ch});
            return err;
        }
        self.pos += 1;
    }

    pub fn expectEqualityOperator(self: *Parser) !void {
        source.skipTriviaFrom(self.source, &self.pos);
        if (source.startsWithAt(self.source, self.pos, "==")) {
            self.pos += 2;
            return;
        }
        return self.fail(error.ExpectedEqualityOperator);
    }

    pub fn consumeConstraintMarker(self: *Parser) bool {
        source.skipInlineSpaces(self.source, &self.pos);
        if (self.eof() or self.source[self.pos] != '~') return false;
        self.pos += 1;
        return true;
    }

    pub fn consumeConstraintUpdateMarker(self: *Parser) bool {
        source.skipInlineSpaces(self.source, &self.pos);
        if (!source.startsWithAt(self.source, self.pos, "~!~")) return false;
        self.pos += "~!~".len;
        return true;
    }

    pub fn expectLineBreakAfterHeader(self: *Parser) !void {
        source.skipInlineSpaces(self.source, &self.pos);
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) source.skipLineComment(self.source, &self.pos);
        try self.expectLineBreak();
    }

    fn expectLineBreak(self: *Parser) !void {
        if (self.eof()) return;
        if (self.source[self.pos] != '\n') return self.fail(error.ExpectedLineBreak);
        self.pos += 1;
    }

    pub fn consumeStatementTerminator(self: *Parser) !void {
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

    pub fn atStatementBoundary(self: *Parser) bool {
        return scanner.atStatementBoundary(self.source, self.pos);
    }

    pub fn peekSimpleAssignment(self: *Parser) bool {
        var probe = self.pos;
        source.skipTriviaFrom(self.source, &probe);
        if (!scanner.scanIdentifier(self.source, &probe)) return false;
        while (probe < self.source.len and source.isInlineSpace(self.source[probe])) probe += 1;
        if (probe >= self.source.len or self.source[probe] != '=') return false;
        if (probe + 1 < self.source.len and self.source[probe + 1] == '=') return false;
        return true;
    }

    pub fn peekKeyword(self: *Parser, keyword: []const u8) bool {
        var probe = self.pos;
        source.skipTriviaFrom(self.source, &probe);
        return scanner.consumeKeywordNoTrivia(self.source, &probe, keyword);
    }

    pub fn peekStandaloneKeyword(self: *Parser, keyword: []const u8) bool {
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

    pub fn consumeStandaloneKeyword(self: *Parser, keyword: []const u8) !void {
        source.skipTriviaFrom(self.source, &self.pos);
        if (!self.consumeKeywordNoTrivia(keyword)) return self.fail(error.ExpectedKeyword);
        source.skipInlineSpaces(self.source, &self.pos);
        if (source.lineCommentMarkerLength(self.source, self.pos) != null) source.skipLineComment(self.source, &self.pos);
        if (!self.eof() and self.source[self.pos] == '\n') self.pos += 1;
    }

    pub fn peekChar(self: *Parser, ch: u8) bool {
        source.skipTriviaFrom(self.source, &self.pos);
        return !self.eof() and self.source[self.pos] == ch;
    }

    pub fn eof(self: *Parser) bool {
        return self.pos >= self.source.len;
    }

    pub fn fail(self: *Parser, err: anyerror) anyerror {
        return self.failAt(self.pos, err);
    }

    pub fn failAt(self: *Parser, pos: usize, err: anyerror) anyerror {
        return self.failSpan(diagnostics.foundSpan(self.source, pos), err);
    }

    pub fn failSpan(self: *Parser, span: ast.Span, err: anyerror) anyerror {
        self.error_pos = @min(span.start, self.source.len);
        self.error_span = span;
        self.error_expected = null;
        self.error_detail = null;
        return err;
    }
};

pub fn standaloneKeywordAt(text: []const u8, pos: usize, keyword: []const u8) bool {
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

pub fn foundAt(text: []const u8, pos: usize, line_end: usize) []const u8 {
    if (pos >= text.len) return "end of file";
    if (pos >= line_end or text[pos] == '\n') return "line break";
    return diagnostics.foundToken(text, pos);
}

pub fn pointSpan(pos: usize) ast.Span {
    return .{ .start = pos, .end = pos };
}
