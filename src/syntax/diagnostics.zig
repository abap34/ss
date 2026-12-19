const std = @import("std");
const ast = @import("ast");

pub const ParseDiagnostic = struct {
    err: anyerror,
    span: ast.Span,
    expected: ?[]const u8 = null,
    found: ?[]const u8 = null,
    detail: ?[]const u8 = null,
};

pub fn expected(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.IncludeCycle => "an include path without a cycle",
        error.DuplicateInclude => "each physical source file included once per module",
        error.IncludeRequiresSourceLoader => "a source loader to resolve include paths",
        error.InvalidIncludePath => "a non-empty file path relative to the containing source file",
        error.IncludeLimitExceeded => "at most 128 nested includes and 16 MiB of source per module",
        error.EmptyStages => "at least one stage name or integer inside 'stages name { ... }'",
        error.DuplicateStageName => "a unique name for each stage",
        error.DuplicateStageValue => "a unique integer for each stage",
        error.InvalidStageInteger => "an integer literal between -16777216 and 16777216",
        error.InvalidStageRange => "a nonzero integer step pointing from the first value toward the last value",
        error.MixedStageEntries => "stage names or integers in a single declaration",
        error.DuplicateStagesDeclaration => "only one stages declaration per page",
        error.UnknownStage => "a stage name declared in this page's stages list",
        error.InvalidStagesLocation => "a stages declaration directly inside a page",
        error.ExpectedString => "string or page name",
        error.ExpectedIdentifier => "identifier",
        error.ExpectedExpression => "expression",
        error.PositionalAfterNamedArgument => "positional arguments before named arguments",
        error.DuplicateArgument => "each parameter named once in a call",
        error.PrefixBangNegation => "'not' before a Bool operand; '!' only marks placing functions",
        error.MixedCompositionDirections => "parentheses around mixed '||', '//', '|=|' and '/=/' compositions",
        error.ExpectedMemberName => "member name",
        error.ReservedIdentifier => "non-keyword identifier",
        error.LiteralName => "a name other than true, false or none",
        error.InvalidImportSpec => "import path without a file extension",
        error.InvalidImportAlias => "valid import alias; use 'as name' or 'using { ... }'",
        error.ExpectedImportedNames => "'*' or '{ name, ... }' after 'using'",
        error.ImportRenameChangesPlacement => "a new name ending in '!' exactly when the imported name does",
        error.DuplicateImportedName => "distinct names in a selected import",
        error.ExpectedComma => "comma between imported names",
        error.ExpectedFieldSeparator => "',' or a line break between fields",
        error.ImportMustBeAtTop => "import before other top-level items",
        error.ExpectedKeyword => "keyword",
        error.ExpectedPunctuation => "punctuation",
        error.ExpectedLineBreak => "line break after block header",
        error.ExpectedEnd => "'end'",
        error.ExpectedNumber => "number",
        error.NumberLiteralOutOfRange => "a number literal within the range of finite numbers",
        error.UnterminatedString => "closing string delimiter",
        error.UnterminatedBlockString => "'>>' at the start of a line (indentation is allowed)",
        error.InvalidColorLiteral => "valid color literal",
        error.InvalidValueTag => "runtime value type",
        error.InvalidTypeAnnotation => "type annotation",
        error.ExpectedTypeAnnotation => "type annotation",
        error.DuplicateTypeParameter => "unique type parameter name",
        error.AssignmentRequiresLet => "'let name = expr' for variable bindings",
        error.ZeroArgCallRequiresParens => "a call with parentheses or a value passed to a placing function",
        error.RequiredParameterAfterDefault => "defaulted parameters must trail required parameters",
        error.ExpectedReturn => "return statement",
        error.ExpectedEqualityOperator => "'=='",
        error.ExpectedConstraintMember => "an anchor or dimension member such as 'item.left' or 'item.width'",
        error.ReservedPageNamePrefix => "page name not starting with '#'",
        error.PairedFunctionNameCannotEndWithBang => "function name without '!'",
        error.ReservedParameterName => "a parameter name other than 'target', which 'fn/!' adds to the placing function",
        else => null,
    };
}

pub fn foundToken(source: []const u8, pos: usize) []const u8 {
    if (pos >= source.len) return "end of file";
    return switch (source[pos]) {
        '\n' => "line break",
        '\r' => "carriage return",
        '\t' => "tab",
        ' ' => "space",
        else => blk: {
            for ([_][]const u8{ "|=|", "/=/", "|->", "~!~", "||", "//", "<<", ">>", "++", "??", "==", "::", "->", ";;" }) |operator| {
                if (std.mem.startsWith(u8, source[pos..], operator)) break :blk source[pos .. pos + operator.len];
            }
            if (std.ascii.isAlphanumeric(source[pos]) or source[pos] == '_') {
                var end = pos + 1;
                while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '_')) : (end += 1) {}
                if (end < source.len and source[end] == '!') end += 1;
                break :blk source[pos..end];
            }
            const len = std.unicode.utf8ByteSequenceLength(source[pos]) catch 1;
            break :blk source[pos..@min(pos + len, source.len)];
        },
    };
}

pub fn foundSpan(source: []const u8, pos: usize) ast.Span {
    if (pos >= source.len) return .{ .start = source.len, .end = source.len };
    const len = if (std.ascii.isWhitespace(source[pos])) 1 else foundToken(source, pos).len;
    return .{ .start = pos, .end = @min(pos + len, source.len) };
}
