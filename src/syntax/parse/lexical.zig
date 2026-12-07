//! Literals and names: line text, block strings, numbers, strings, colors
//! and identifiers.
const std = @import("std");
const ast = @import("ast").Surface;
const utils = @import("utils");
const source = utils.source;
const color_utils = utils.color;
const parser = @import("../parse.zig");
const Parser = parser.Parser;
const foundAt = parser.foundAt;
const pointSpan = parser.pointSpan;

pub fn parseLineTextLiteral(self: *Parser) !ast.StringLiteral {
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

pub fn parseChevronBlockStringLiteral(self: *Parser) !ast.StringLiteral {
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

pub fn parseNumber(self: *Parser) !f32 {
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

pub fn startsNumberLiteral(self: *Parser) bool {
    if (self.eof()) return false;
    const ch = self.source[self.pos];
    return std.ascii.isDigit(ch);
}

pub fn parseString(self: *Parser) ![]const u8 {
    const literal = try self.parseStringLiteral();
    return literal.text;
}

pub fn parseStringLiteral(self: *Parser) !ast.StringLiteral {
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

pub fn startsColorLiteral(self: *Parser) bool {
    return self.pos + 1 < self.source.len and self.source[self.pos] == 'c' and self.source[self.pos + 1] == '"';
}

pub fn parseColorLiteralString(self: *Parser) ![]const u8 {
    if (!self.startsColorLiteral()) return self.fail(error.ExpectedString);
    self.pos += 1;
    const raw = try self.parseString();
    errdefer self.allocator.free(raw);
    const normalized = (try color_utils.normalizeAlloc(self.allocator, raw)) orelse return self.fail(error.InvalidColorLiteral);
    self.allocator.free(raw);
    return normalized;
}

pub const NameKind = enum {
    identifier,
    callable,
};

pub const ParsedName = struct {
    text: []const u8,
    span: ast.Span,
};

pub fn parseIdentifier(self: *Parser) ![]const u8 {
    return (try self.parseIdentifierWithSpan()).text;
}

pub fn parseIdentifierWithSpan(self: *Parser) !ParsedName {
    return self.parseNameWithSpan(.identifier);
}

pub fn parseCallableDeclNameWithSpan(self: *Parser) !ParsedName {
    return parseValueNameWithSpan(self, .callable);
}

/// A name that binds a value: a `let`, `const`, parameter or import alias.
pub fn parseBindingNameWithSpan(self: *Parser) !ParsedName {
    return parseValueNameWithSpan(self, .identifier);
}

/// `true`, `false` and `none` spell literal values, so no name that binds or
/// refers to a value may be one of them. Enum cases and record fields may:
/// they are always written after `.` or in a field path.
fn parseValueNameWithSpan(self: *Parser, kind: NameKind) !ParsedName {
    const parsed = try self.parseNameWithSpan(kind);
    rejectLiteralName(self, parsed.span) catch |err| {
        self.allocator.free(parsed.text);
        return err;
    };
    return parsed;
}

/// Fails with `LiteralName` when `span` spells a literal, ignoring the `!`
/// of a placing name.
pub fn rejectLiteralName(self: *Parser, span: ast.Span) !void {
    var end = span.end;
    if (end > span.start and self.source[end - 1] == '!') end -= 1;
    const detail = literalNameDetail(self.source[span.start..end]) orelse return;
    const err = self.failSpan(span, error.LiteralName);
    self.error_detail = detail;
    return err;
}

fn literalNameDetail(word: []const u8) ?[]const u8 {
    inline for (utils.syntax_keywords.literals) |literal| {
        if (std.mem.eql(u8, word, literal.spelling))
            return "'" ++ literal.spelling ++ "' is a literal value and cannot be used as a name";
    }
    return null;
}

pub fn parseCallableName(self: *Parser) !ast.CallableName {
    source.skipTriviaFrom(self.source, &self.pos);
    const first_start = self.pos;
    const first = try self.parseName(.identifier);
    errdefer self.allocator.free(first);
    const first_span: ast.Span = .{ .start = first_start, .end = self.pos };
    try rejectLiteralName(self, first_span);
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

pub fn parseName(self: *Parser, kind: NameKind) ![]const u8 {
    return (try self.parseNameWithSpan(kind)).text;
}

pub fn parseNameWithSpan(self: *Parser, kind: NameKind) !ParsedName {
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

pub fn normalizedBlockStringBounds(raw: []const u8) ast.Span {
    var start: usize = 0;
    var end: usize = raw.len;
    if (start < end and raw[start] == '\n') start += 1;
    if (start < end and raw[end - 1] == '\n') end -= 1;
    return .{ .start = start, .end = end };
}

pub fn trimRightSpaces(raw: []const u8) []const u8 {
    var end = raw.len;
    while (end > 0 and source.isInlineSpace(raw[end - 1])) end -= 1;
    return raw[0..end];
}
