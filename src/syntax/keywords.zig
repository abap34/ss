// The single keyword table of the surface syntax. It is kept independent of
// the parser and diagnostics so that the parser, identifier validation,
// highlighting and completion share one vocabulary. Editor grammars are
// checked against this table by tests/editor/tree-sitter/keywords/spec.mjs.
const std = @import("std");

pub const Kind = enum {
    /// Never an identifier: names, members, aliases and fields reject it.
    reserved,
    /// Has a meaning in one position and is an ordinary identifier
    /// elsewhere: a word that introduces a top-level item, as in
    /// `page.left` or a parameter named `include`, or `using` after an
    /// import path.
    contextual,
    /// Spells a literal value. It never names a value, so `let true = 1`
    /// cannot shadow the literal, but it may name an enum case or a record
    /// field, which are always written after `.` or in a field path.
    literal,
};

pub const Keyword = struct {
    spelling: []const u8,
    kind: Kind,
};

pub const all = [_]Keyword{
    .{ .spelling = "import", .kind = .reserved },
    .{ .spelling = "include", .kind = .contextual },
    .{ .spelling = "as", .kind = .reserved },
    .{ .spelling = "using", .kind = .contextual },
    .{ .spelling = "with", .kind = .reserved },
    .{ .spelling = "const", .kind = .reserved },
    .{ .spelling = "document", .kind = .contextual },
    .{ .spelling = "page", .kind = .contextual },
    .{ .spelling = "fn", .kind = .reserved },
    // The paired-function declaration form is spelled as one keyword.
    .{ .spelling = "fn/!", .kind = .reserved },
    .{ .spelling = "let", .kind = .reserved },
    .{ .spelling = "return", .kind = .reserved },
    .{ .spelling = "end", .kind = .reserved },
    .{ .spelling = "type", .kind = .reserved },
    .{ .spelling = "enum", .kind = .reserved },
    .{ .spelling = "if", .kind = .reserved },
    .{ .spelling = "else", .kind = .reserved },
    // Logical operators are spelled as words; '!' marks placement only.
    .{ .spelling = "and", .kind = .reserved },
    .{ .spelling = "or", .kind = .reserved },
    .{ .spelling = "not", .kind = .reserved },
    // Statement-initial keywords are reserved: as identifiers they would make
    // a call statement such as `show(x)` ambiguous with the block form.
    .{ .spelling = "stages", .kind = .reserved },
    .{ .spelling = "show", .kind = .reserved },
};

/// The words that spell literal values. They are expressions rather than
/// keywords, so editors highlight them as constants. Enum cases such as
/// `FillKind.none` and record fields may still be spelled with them.
pub const literals = [_]Keyword{
    .{ .spelling = "true", .kind = .literal },
    .{ .spelling = "false", .kind = .literal },
    .{ .spelling = "none", .kind = .literal },
};

const spellings = blk: {
    var result: [all.len][]const u8 = undefined;
    for (all, &result) |keyword, *spelling| spelling.* = keyword.spelling;
    break :blk result;
};

pub fn lookup(text: []const u8) ?Keyword {
    for (all) |keyword| if (std.mem.eql(u8, text, keyword.spelling)) return keyword;
    return null;
}

/// Whether `text` is any keyword, reserved or contextual.
pub fn contains(text: []const u8) bool {
    return lookup(text) != null;
}

/// Whether `text` can never be used as an identifier.
pub fn isReserved(text: []const u8) bool {
    const keyword = lookup(text) orelse return false;
    return keyword.kind == .reserved;
}

/// Whether `text` spells a literal value, which no value may be named.
pub fn isLiteral(text: []const u8) bool {
    for (literals) |literal| if (std.mem.eql(u8, text, literal.spelling)) return true;
    return false;
}

/// Every keyword spelling, in table order.
pub fn labels() []const []const u8 {
    return &spellings;
}
