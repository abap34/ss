//! Text predicates of tree-sitter highlight queries.
//!
//! The tree-sitter runtime matches only the structure of a pattern and leaves
//! predicates such as `#eq?`, `#any-of?`, and `#match?` to the caller. A table
//! compiles the predicates of every pattern once per query, and a capture is
//! used only when its match satisfies them. Patterns with an unknown predicate,
//! malformed arguments, or an unsupported text pattern are disabled in the
//! query, so they never capture unconditionally.
//!
//! Supported predicates follow the tree-sitter and Neovim conventions:
//! `eq?`, `match?`, `lua-match?`, `any-of?`, `contains?`, `has-ancestor?`, and
//! `has-parent?`, each with a `not-` form and, except `any-of?`, an `any-` form
//! that accepts a match when one node of a quantified capture satisfies it.
//! Highlighting tracks no node properties, so `is?` never holds and `is-not?`
//! always holds. Directives such as `set!` do not filter matches.

const std = @import("std");
const ffi = @import("ffi.zig");
const text_pattern = @import("pattern.zig");
const Allocator = std.mem.Allocator;

pub const IssueReason = enum {
    unsupported_predicate,
    malformed_predicate,
    invalid_pattern,
    unsupported_pattern,

    pub fn describe(self: IssueReason) []const u8 {
        return switch (self) {
            .unsupported_predicate => "unsupported predicate",
            .malformed_predicate => "malformed predicate",
            .invalid_pattern => "invalid text pattern in predicate",
            .unsupported_pattern => "unsupported text pattern in predicate",
        };
    }
};

pub const Issue = struct {
    pattern_index: u32,
    reason: IssueReason,
    /// Predicate name without `#`, borrowed from the query's string storage.
    predicate: []const u8,
};

const Quantifier = enum { all, any };

const Operand = union(enum) {
    capture: u32,
    text: []const u8,
};

const Strings = struct { start: u32, len: u32 };

const Check = union(enum) {
    equal: Operand,
    one_of: Strings,
    contains: Strings,
    match: u32,
    ancestor: Strings,
    parent: Strings,
};

const CaptureTest = struct {
    capture: u32,
    check: Check,
    positive: bool,
    quantifier: Quantifier,
};

const Predicate = union(enum) {
    constant: bool,
    capture: CaptureTest,
};

const PatternPredicates = struct { start: u32, len: u32 };

const Kind = enum { equal, match, lua_match, one_of, contains, ancestor, parent };

const ParsedName = struct { kind: Kind, positive: bool, quantifier: Quantifier };

const kind_names = [_]struct { []const u8, Kind }{
    .{ "eq?", .equal },
    .{ "match?", .match },
    .{ "lua-match?", .lua_match },
    .{ "any-of?", .one_of },
    .{ "contains?", .contains },
    .{ "has-ancestor?", .ancestor },
    .{ "has-parent?", .parent },
};

fn parseName(full: []const u8) ?ParsedName {
    var name = full;
    var positive = true;
    var quantifier: Quantifier = .all;
    if (std.mem.startsWith(u8, name, "not-")) {
        positive = false;
        name = name["not-".len..];
    }
    if (!std.mem.eql(u8, name, "any-of?") and std.mem.startsWith(u8, name, "any-")) {
        quantifier = .any;
        name = name["any-".len..];
        if (positive and std.mem.startsWith(u8, name, "not-")) {
            positive = false;
            name = name["not-".len..];
        }
    }
    for (kind_names) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return .{ .kind = entry[1], .positive = positive, .quantifier = quantifier };
    }
    return null;
}

pub const Table = struct {
    patterns: []PatternPredicates,
    predicates: []Predicate,
    strings: [][]const u8,
    text_patterns: []text_pattern.Pattern,
    /// Number of `u32` scratch words `matches` needs.
    scratch_length: usize,
    disabled_patterns: u32,
    first_issue: ?Issue,

    pub fn compile(allocator: Allocator, query: *ffi.TSQuery) Allocator.Error!Table {
        var builder = Builder{ .allocator = allocator, .query = query };
        defer builder.deinit();
        const patterns = try allocator.alloc(PatternPredicates, ffi.ts_query_pattern_count(query));
        errdefer allocator.free(patterns);
        for (patterns, 0..) |*entry, index| entry.* = try builder.compilePattern(@intCast(index));
        const predicates = try builder.predicates.toOwnedSlice(allocator);
        errdefer allocator.free(predicates);
        const strings = try builder.strings.toOwnedSlice(allocator);
        errdefer allocator.free(strings);
        const text_patterns = try builder.text_patterns.toOwnedSlice(allocator);
        return .{
            .patterns = patterns,
            .predicates = predicates,
            .strings = strings,
            .text_patterns = text_patterns,
            .scratch_length = builder.scratch_length,
            .disabled_patterns = builder.disabled_patterns,
            .first_issue = builder.first_issue,
        };
    }

    pub fn deinit(self: *Table, allocator: Allocator) void {
        for (self.text_patterns) |*compiled| compiled.deinit(allocator);
        allocator.free(self.text_patterns);
        allocator.free(self.strings);
        allocator.free(self.predicates);
        allocator.free(self.patterns);
        self.* = undefined;
    }

    /// Reports whether `match` satisfies its pattern's predicates. `content`
    /// is the parsed source, and `scratch` holds `scratch_length` words.
    pub fn matches(self: *const Table, match: *const ffi.TSQueryMatch, content: []const u8, scratch: []u32) bool {
        const entry = self.patterns[match.pattern_index];
        for (self.predicates[entry.start..][0..entry.len]) |predicate| {
            const test_case = switch (predicate) {
                .constant => |value| if (value) continue else return false,
                .capture => |value| value,
            };
            if (!self.holds(test_case, match, content, scratch)) return false;
        }
        return true;
    }

    fn holds(self: *const Table, test_case: CaptureTest, match: *const ffi.TSQueryMatch, content: []const u8, scratch: []u32) bool {
        for (match.captureSlice()) |capture| {
            if (capture.index != test_case.capture) continue;
            const satisfied = self.check(test_case.check, capture.node, match, content, scratch) == test_case.positive;
            switch (test_case.quantifier) {
                .all => if (!satisfied) return false,
                .any => if (satisfied) return true,
            }
        }
        // An absent optional capture satisfies every node vacuously.
        return test_case.quantifier == .all;
    }

    fn check(self: *const Table, kind: Check, node: ffi.TSNode, match: *const ffi.TSQueryMatch, content: []const u8, scratch: []u32) bool {
        const text = nodeText(node, content);
        return switch (kind) {
            .equal => |operand| switch (operand) {
                .text => |expected| std.mem.eql(u8, text, expected),
                .capture => |other| for (match.captureSlice()) |capture| {
                    if (capture.index == other) break std.mem.eql(u8, text, nodeText(capture.node, content));
                } else false,
            },
            .one_of => |strings| for (self.stringSlice(strings)) |value| {
                if (std.mem.eql(u8, text, value)) break true;
            } else false,
            .contains => |strings| for (self.stringSlice(strings)) |value| {
                if (std.mem.indexOf(u8, text, value) != null) break true;
            } else false,
            .match => |index| self.text_patterns[index].isMatch(scratch, text),
            .ancestor => |strings| self.hasAncestor(node, strings, false),
            .parent => |strings| self.hasAncestor(node, strings, true),
        };
    }

    fn hasAncestor(self: *const Table, node: ffi.TSNode, strings: Strings, parent_only: bool) bool {
        var current = ffi.ts_node_parent(node);
        while (!ffi.ts_node_is_null(current)) : (current = ffi.ts_node_parent(current)) {
            const type_name = std.mem.span(ffi.ts_node_type(current) orelse "");
            for (self.stringSlice(strings)) |value| {
                if (std.mem.eql(u8, type_name, value)) return true;
            }
            if (parent_only) return false;
        }
        return false;
    }

    fn stringSlice(self: *const Table, strings: Strings) []const []const u8 {
        return self.strings[strings.start..][0..strings.len];
    }
};

fn nodeText(node: ffi.TSNode, content: []const u8) []const u8 {
    const start: usize = ffi.ts_node_start_byte(node);
    const end: usize = ffi.ts_node_end_byte(node);
    if (start > end or end > content.len) return "";
    return content[start..end];
}

const Rejection = struct {
    reason: IssueReason,
    predicate: []const u8,
};

const Builder = struct {
    allocator: Allocator,
    query: *ffi.TSQuery,
    predicates: std.ArrayList(Predicate) = .empty,
    strings: std.ArrayList([]const u8) = .empty,
    text_patterns: std.ArrayList(text_pattern.Pattern) = .empty,
    scratch_length: usize = 0,
    disabled_patterns: u32 = 0,
    first_issue: ?Issue = null,

    fn deinit(self: *Builder) void {
        for (self.text_patterns.items) |*compiled| compiled.deinit(self.allocator);
        self.text_patterns.deinit(self.allocator);
        self.strings.deinit(self.allocator);
        self.predicates.deinit(self.allocator);
    }

    fn compilePattern(self: *Builder, pattern_index: u32) Allocator.Error!PatternPredicates {
        const predicate_start = self.predicates.items.len;
        const string_start = self.strings.items.len;
        const text_pattern_start = self.text_patterns.items.len;
        var step_count: u32 = 0;
        const steps_pointer = ffi.ts_query_predicates_for_pattern(self.query, pattern_index, &step_count);
        const steps: []const ffi.TSQueryPredicateStep = if (steps_pointer) |pointer| pointer[0..step_count] else &.{};
        var cursor: usize = 0;
        while (cursor < steps.len) {
            var end = cursor;
            while (end < steps.len and steps[end].type != .done) end += 1;
            if (try self.compilePredicate(steps[cursor..end])) |rejection| {
                for (self.text_patterns.items[text_pattern_start..]) |*compiled| compiled.deinit(self.allocator);
                self.text_patterns.shrinkRetainingCapacity(text_pattern_start);
                self.strings.shrinkRetainingCapacity(string_start);
                self.predicates.shrinkRetainingCapacity(predicate_start);
                ffi.ts_query_disable_pattern(self.query, pattern_index);
                self.disabled_patterns += 1;
                if (self.first_issue == null) self.first_issue = .{
                    .pattern_index = pattern_index,
                    .reason = rejection.reason,
                    .predicate = rejection.predicate,
                };
                return .{ .start = @intCast(predicate_start), .len = 0 };
            }
            cursor = end + 1;
        }
        return .{ .start = @intCast(predicate_start), .len = @intCast(self.predicates.items.len - predicate_start) };
    }

    fn compilePredicate(self: *Builder, steps: []const ffi.TSQueryPredicateStep) Allocator.Error!?Rejection {
        if (steps.len == 0 or steps[0].type != .string) return .{ .reason = .malformed_predicate, .predicate = "" };
        const name = self.stringValue(steps[0].value_id);
        const malformed = Rejection{ .reason = .malformed_predicate, .predicate = name };
        if (std.mem.endsWith(u8, name, "!")) return null;
        if (std.mem.eql(u8, name, "is?") or std.mem.eql(u8, name, "is-not?")) {
            try self.predicates.append(self.allocator, .{ .constant = std.mem.eql(u8, name, "is-not?") });
            return null;
        }
        const parsed = parseName(name) orelse return .{ .reason = .unsupported_predicate, .predicate = name };
        const arguments = steps[1..];
        if (arguments.len == 0 or arguments[0].type != .capture) return malformed;
        const operands = arguments[1..];
        const kind: Check = switch (parsed.kind) {
            .equal => blk: {
                if (operands.len != 1) return malformed;
                break :blk .{ .equal = switch (operands[0].type) {
                    .capture => .{ .capture = operands[0].value_id },
                    .string => .{ .text = self.stringValue(operands[0].value_id) },
                    .done => unreachable,
                } };
            },
            .match, .lua_match => blk: {
                if (operands.len != 1 or operands[0].type != .string) return malformed;
                const dialect: text_pattern.Dialect = if (parsed.kind == .match) .regex else .lua;
                var compiled = text_pattern.Pattern.compile(self.allocator, self.stringValue(operands[0].value_id), dialect) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidPattern => return .{ .reason = .invalid_pattern, .predicate = name },
                    error.UnsupportedPattern, error.PatternTooLarge => return .{ .reason = .unsupported_pattern, .predicate = name },
                };
                errdefer compiled.deinit(self.allocator);
                try self.text_patterns.append(self.allocator, compiled);
                self.scratch_length = @max(self.scratch_length, compiled.scratchLength());
                break :blk .{ .match = @intCast(self.text_patterns.items.len - 1) };
            },
            .one_of, .contains, .ancestor, .parent => blk: {
                const strings = (try self.appendStrings(operands)) orelse return malformed;
                break :blk switch (parsed.kind) {
                    .one_of => .{ .one_of = strings },
                    .contains => .{ .contains = strings },
                    .ancestor => .{ .ancestor = strings },
                    .parent => .{ .parent = strings },
                    else => unreachable,
                };
            },
        };
        try self.predicates.append(self.allocator, .{ .capture = .{
            .capture = arguments[0].value_id,
            .check = kind,
            .positive = parsed.positive,
            .quantifier = parsed.quantifier,
        } });
        return null;
    }

    fn appendStrings(self: *Builder, operands: []const ffi.TSQueryPredicateStep) Allocator.Error!?Strings {
        for (operands) |operand| if (operand.type != .string) return null;
        const start = self.strings.items.len;
        for (operands) |operand| try self.strings.append(self.allocator, self.stringValue(operand.value_id));
        return .{ .start = @intCast(start), .len = @intCast(operands.len) };
    }

    fn stringValue(self: *const Builder, id: u32) []const u8 {
        var length: u32 = 0;
        const pointer = ffi.ts_query_string_value_for_id(self.query, id, &length) orelse return "";
        return pointer[0..length];
    }
};
