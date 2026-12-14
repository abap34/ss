const std = @import("std");
const allocation_testing = @import("allocation_testing");
const highlight_pattern = @import("highlight_pattern");
const testing = std.testing;
const Pattern = highlight_pattern.Pattern;
const Dialect = highlight_pattern.Dialect;

fn expectMatches(dialect: Dialect, source: []const u8, cases: []const struct { []const u8, bool }) !void {
    var pattern = try Pattern.compile(testing.allocator, source, dialect);
    defer pattern.deinit(testing.allocator);
    const scratch = try testing.allocator.alloc(u32, pattern.scratchLength());
    defer testing.allocator.free(scratch);
    @memset(scratch, 0);
    for (cases) |case| {
        if (pattern.isMatch(scratch, case[0]) != case[1]) {
            std.debug.print("pattern {s} on {s}: expected {}\n", .{ source, case[0], case[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "highlight patterns: regular expressions search with anchors classes and repetition" {
    try expectMatches(.regex, "^[A-Z]", &.{ .{ "Point", true }, .{ "point", false }, .{ "", false } });
    try expectMatches(.regex, "^[A-Z][A-Z\\d_]+$", &.{ .{ "MAX_2", true }, .{ "M", false }, .{ "MAX_x", false } });
    try expectMatches(.regex, "^_*[A-Z][A-Z\\d_]+$", &.{ .{ "__LIMIT", true }, .{ "_Limit", false } });
    try expectMatches(.regex, "lta", &.{ .{ "delta", true }, .{ "alt", false } });
    try expectMatches(.regex, "^--", &.{ .{ "--accent", true }, .{ "a--b", false } });
    try expectMatches(.regex, "^(abs|len|__import__)$", &.{ .{ "len", true }, .{ "__import__", true }, .{ "length", false }, .{ "lens", false } });
    try expectMatches(.regex, "^(\\+|-|\\*|/|>=|<=)$", &.{ .{ "*", true }, .{ ">=", true }, .{ ">", false }, .{ "**", false } });
    try expectMatches(.regex, "^(let\\*|boolean\\?|set!)$", &.{ .{ "let*", true }, .{ "boolean?", true }, .{ "set!", true }, .{ "let", false } });
    try expectMatches(.regex, "^a(?:bc)?d$", &.{ .{ "ad", true }, .{ "abcd", true }, .{ "abd", false } });
    try expectMatches(.regex, "^x{2,3}$", &.{ .{ "x", false }, .{ "xx", true }, .{ "xxx", true }, .{ "xxxx", false } });
    try expectMatches(.regex, "^x{2,}y{2}$", &.{ .{ "xxxyy", true }, .{ "xyy", false }, .{ "xxy", false } });
    try expectMatches(.regex, "^a.c$", &.{ .{ "abc", true }, .{ "a\nc", false }, .{ "aλc", true } });
    try expectMatches(.regex, "^[^A-Z\\D]+$", &.{ .{ "123", true }, .{ "12a", false } });
    try expectMatches(.regex, "^\\w+\\s\\S$", &.{ .{ "name x", true }, .{ "name  x", false } });
    try expectMatches(.regex, "^[α-ω]+λ$", &.{ .{ "αβλ", true }, .{ "abλ", false } });
    try expectMatches(.regex, "^[]a]+$", &.{ .{ "]a]", true }, .{ "b", false } });
    try expectMatches(.regex, "^a{x}$", &.{ .{ "a{x}", true }, .{ "ax", false } });
    try expectMatches(.regex, "^[A-Z][A-Z\\d_]+$'", &.{ .{ "MAX", false }, .{ "MAX'", false } });
}

test "highlight patterns: nested repetition stays linear on long subjects" {
    const subject: [4096]u8 = @splat('a');
    var terminated: [4097]u8 = @splat('a');
    terminated[4096] = 'b';
    try expectMatches(.regex, "(a*)*b", &.{ .{ &subject, false }, .{ &terminated, true } });
    try expectMatches(.regex, "(a|aa)+$", &.{.{ &subject, true }});
}

test "highlight patterns: Lua patterns support classes sets and quantifiers" {
    try expectMatches(.lua, "^[A-Z_][a-zA-Z0-9_]*", &.{ .{ "Allocator", true }, .{ "_private", true }, .{ "value", false } });
    try expectMatches(.lua, "^[A-Z][A-Z_0-9]+$", &.{ .{ "MAX_LEN", true }, .{ "Max", false } });
    try expectMatches(.lua, "^%u%w*$", &.{ .{ "Point2", true }, .{ "point", false }, .{ "Point_", false } });
    try expectMatches(.lua, "%d+%.%d", &.{ .{ "v1.2", true }, .{ "v12", false } });
    try expectMatches(.lua, "^a.-b$", &.{ .{ "a\nxb", true }, .{ "axc", false } });
    try expectMatches(.lua, "^[%a_][%w_]*$", &.{ .{ "_name1", true }, .{ "1name", false } });
    try expectMatches(.lua, "^%A+$", &.{ .{ "12 !", true }, .{ "1a", false } });
    try expectMatches(.lua, "^[^%s]+$", &.{ .{ "word", true }, .{ "two words", false } });
    try expectMatches(.lua, "a$b", &.{ .{ "a$b", true }, .{ "ab", false } });
    try expectMatches(.lua, "x^", &.{ .{ "x^", true }, .{ "x", false } });
}

test "highlight patterns: malformed and unsupported syntax is rejected" {
    const cases = .{
        .{ Dialect.regex, "(", error.InvalidPattern },
        .{ Dialect.regex, "a)", error.InvalidPattern },
        .{ Dialect.regex, "*a", error.InvalidPattern },
        .{ Dialect.regex, "a**", error.InvalidPattern },
        .{ Dialect.regex, "[abc", error.InvalidPattern },
        .{ Dialect.regex, "[z-a]", error.InvalidPattern },
        .{ Dialect.regex, "x{3,2}", error.InvalidPattern },
        .{ Dialect.regex, "\\bword", error.UnsupportedPattern },
        .{ Dialect.regex, "(?=x)", error.UnsupportedPattern },
        .{ Dialect.regex, "(a)\\1", error.UnsupportedPattern },
        .{ Dialect.regex, "[[:alpha:]]", error.UnsupportedPattern },
        .{ Dialect.regex, "a{1001}", error.PatternTooLarge },
        .{ Dialect.regex, "(a{1000}){1000}", error.PatternTooLarge },
        .{ Dialect.lua, "%b()", error.UnsupportedPattern },
        .{ Dialect.lua, "%f[%w]", error.UnsupportedPattern },
        .{ Dialect.lua, "(%d)", error.UnsupportedPattern },
        .{ Dialect.lua, "[a", error.InvalidPattern },
        .{ Dialect.lua, "a%", error.InvalidPattern },
    };
    inline for (cases) |case| {
        try testing.expectError(case[2], Pattern.compile(testing.allocator, case[1], case[0]));
    }
    var nested: [130]u8 = @splat('(');
    @memset(nested[65..], ')');
    try testing.expectError(error.PatternTooLarge, Pattern.compile(testing.allocator, &nested, .regex));
}

fn compileAndMatch(allocator: std.mem.Allocator) !void {
    var pattern = try Pattern.compile(allocator, "^(abs|len)[0-9]{1,2}$", .regex);
    defer pattern.deinit(allocator);
    var lua = try Pattern.compile(allocator, "^[%u_]%w*$", .lua);
    defer lua.deinit(allocator);
}

test "highlight patterns: allocation failures release partial programs" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, compileAndMatch, .{});
}
