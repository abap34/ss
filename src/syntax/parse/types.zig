//! Type annotations: function types, qualified type names, type parameters
//! and type applications.
const std = @import("std");
const ast = @import("ast").Surface;
const builtin_types = @import("../../language/builtin_types.zig");
const utils = @import("utils");
const source = utils.source;
const parser = @import("../parse.zig");
const lexical_parser = @import("lexical.zig");
const Parser = parser.Parser;
const standaloneKeywordAt = parser.standaloneKeywordAt;
const foundAt = parser.foundAt;
const pointSpan = parser.pointSpan;
const ParsedName = lexical_parser.ParsedName;

pub fn parseTypeAnnotation(self: *Parser) anyerror!ast.Type {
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

pub fn parseTypeHoleAtBoundary(self: *Parser) !?ast.Type {
    if (!self.recovering) return null;
    source.skipInlineSpaces(self.source, &self.pos);
    if (self.eof()) return try self.makeHoleType(pointSpan(self.pos), "end of file");
    if (!isTypeAnnotationBoundary(self.source, self.pos)) return null;
    const line = source.lineAt(self.source, self.pos);
    return try self.makeHoleType(pointSpan(self.pos), foundAt(self.source, self.pos, line.span.end));
}

pub fn makeHoleType(self: *Parser, span: ast.Span, found: ?[]const u8) !ast.Type {
    const id = try self.addHole(.type_expr, .type_expr, span, error.ExpectedTypeAnnotation, found);
    return ast.Type.hole(id);
}

pub fn parseFunctionTypeAnnotation(self: *Parser) anyerror!ast.Type {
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

pub fn parsePrimaryTypeAnnotation(self: *Parser) anyerror!ast.Type {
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

pub fn parseQualifiedTypeNameWithSpan(self: *Parser) anyerror!ParsedName {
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

pub fn parseTypeParameters(self: *Parser) !std.ArrayList(ast.TypeParameter) {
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

pub fn parseTypeArguments(self: *Parser) anyerror!std.ArrayList(ast.Type) {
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

pub fn parseNamedTypeArguments(self: *Parser, base: ast.Type) !ast.Type {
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

pub fn parseTypeApplication(self: *Parser) !?std.ArrayList(ast.Type) {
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

pub fn isTypeAnnotationBoundary(text: []const u8, pos: usize) bool {
    if (pos >= text.len) return true;
    if (source.lineCommentMarkerLength(text, pos) != null) return true;
    return switch (text[pos]) {
        '\n', ',', ')', '}', '>', '=' => true,
        else => standaloneKeywordAt(text, pos, "end") or standaloneKeywordAt(text, pos, "else"),
    };
}
