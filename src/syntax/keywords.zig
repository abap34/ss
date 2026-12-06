// The single keyword table of the surface syntax. It is kept independent of
// the parser and diagnostics so that the parser, identifier validation,
// highlighting and completion share one vocabulary. Editor grammars are
// checked against this table by tests/editor/tree-sitter/keywords/spec.mjs.
const std = @import("std");

pub const Kind = enum {
    /// Never an identifier: names, members, aliases and fields reject it.
    reserved,
    /// Introduces a top-level item and is an ordinary identifier elsewhere,
    /// for example `page.left` or a parameter named `include`.
    contextual,
};

pub const Keyword = struct {
    spelling: []const u8,
    kind: Kind,
};

pub const all = [_]Keyword{
    .{ .spelling = "import", .kind = .reserved },
    .{ .spelling = "include", .kind = .contextual },
    .{ .spelling = "as", .kind = .reserved },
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

/// Every keyword spelling, in table order.
pub fn labels() []const []const u8 {
    return &spellings;
}
