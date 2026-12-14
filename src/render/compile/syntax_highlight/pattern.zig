//! Text patterns for tree-sitter query predicates.
//!
//! `#match?` uses a regular-expression subset: anchors, character classes,
//! `\d`/`\w`/`\s` shorthands, groups, alternation, and repetition. `#lua-match?`
//! uses Lua patterns without captures, balanced matches, or frontiers. Both
//! dialects compile to one instruction program, which a Pike VM runs over
//! Unicode scalar values. Matching is an unanchored search, as in tree-sitter's
//! own predicate semantics, and its time is linear in the subject length.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Dialect = enum { regex, lua };

pub const Error = error{ OutOfMemory, InvalidPattern, UnsupportedPattern, PatternTooLarge };

const max_program_length = 1 << 16;
const max_repeat_count = 1000;
const max_group_depth = 64;
const max_codepoint: u21 = 0x10FFFF;

const Range = struct { first: u21, last: u21 };

fn range(first: u21, last: u21) Range {
    return .{ .first = first, .last = last };
}

const digit_ranges = [_]Range{range('0', '9')};
const word_ranges = [_]Range{ range('0', '9'), range('A', 'Z'), range('_', '_'), range('a', 'z') };
const space_ranges = [_]Range{ range('\t', '\r'), range(' ', ' ') };
const lua_alpha_ranges = [_]Range{ range('A', 'Z'), range('a', 'z') };
const lua_control_ranges = [_]Range{ range(0, 0x1F), range(0x7F, 0x7F) };
const lua_graph_ranges = [_]Range{range('!', '~')};
const lua_lower_ranges = [_]Range{range('a', 'z')};
const lua_punct_ranges = [_]Range{ range('!', '/'), range(':', '@'), range('[', '`'), range('{', '~') };
const lua_upper_ranges = [_]Range{range('A', 'Z')};
const lua_alnum_ranges = [_]Range{ range('0', '9'), range('A', 'Z'), range('a', 'z') };
const lua_hex_ranges = [_]Range{ range('0', '9'), range('A', 'F'), range('a', 'f') };

const Class = struct {
    start: u32,
    len: u32,
    negated: bool,
};

const Inst = union(enum) {
    char: u21,
    any,
    any_except_newline,
    class: Class,
    split: [2]u32,
    jump: u32,
    text_start,
    text_end,
    match,
};

const Children = struct { start: u32, len: u32 };

const Repeat = struct { child: u32, min: u32, max: ?u32 };

const Bounds = struct { min: u32, max: ?u32 };

const Node = union(enum) {
    empty,
    char: u21,
    any,
    any_except_newline,
    class: Class,
    text_start,
    text_end,
    concat: Children,
    alternate: Children,
    repeat: Repeat,
};

pub const Pattern = struct {
    program: []const Inst,
    ranges: []const Range,
    anchored: bool,

    pub fn compile(allocator: Allocator, source: []const u8, dialect: Dialect) Error!Pattern {
        var parser = Parser{ .allocator = allocator, .source = source };
        defer parser.deinit();
        const root = switch (dialect) {
            .regex => try parser.parseRegex(),
            .lua => try parser.parseLua(),
        };
        var compiler = Compiler{ .allocator = allocator, .nodes = parser.nodes.items, .children = parser.children.items };
        defer compiler.program.deinit(allocator);
        try compiler.emit(root);
        _ = try compiler.push(.match);
        const ranges = try allocator.dupe(Range, parser.ranges.items);
        errdefer allocator.free(ranges);
        const program = try allocator.dupe(Inst, compiler.program.items);
        return .{ .program = program, .ranges = ranges, .anchored = program[0] == .text_start };
    }

    pub fn deinit(self: *Pattern, allocator: Allocator) void {
        allocator.free(self.program);
        allocator.free(self.ranges);
        self.* = undefined;
    }

    /// Number of `u32` words `isMatch` needs as scratch space.
    pub fn scratchLength(self: Pattern) usize {
        return self.program.len * 5;
    }

    /// Reports whether the pattern matches anywhere in `text`. The scratch
    /// slice must hold at least `scratchLength()` initialized words.
    pub fn isMatch(self: Pattern, scratch: []u32, text: []const u8) bool {
        const n = self.program.len;
        std.debug.assert(scratch.len >= self.scratchLength());
        var current = ThreadSet{ .sparse = scratch[0..n], .dense = scratch[n .. 2 * n] };
        var next = ThreadSet{ .sparse = scratch[2 * n .. 3 * n], .dense = scratch[3 * n .. 4 * n] };
        const stack = scratch[4 * n .. 5 * n];
        var position: usize = 0;
        while (true) {
            if (!self.anchored or position == 0) self.addThread(&current, stack, 0, position, text.len);
            if (current.len == 0 and self.anchored) return false;
            const decoded: ?Decoded = if (position < text.len) decode(text, position) else null;
            next.len = 0;
            for (current.dense[0..current.len]) |pc| {
                const advances = switch (self.program[pc]) {
                    .match => return true,
                    .char => |expected| if (decoded) |value| value.codepoint == expected else false,
                    .any => decoded != null,
                    .any_except_newline => if (decoded) |value| value.codepoint != '\n' else false,
                    .class => |class| if (decoded) |value| self.classContains(class, value.codepoint) else false,
                    .split, .jump, .text_start, .text_end => false,
                };
                if (advances) self.addThread(&next, stack, pc + 1, position + decoded.?.len, text.len);
            }
            const value = decoded orelse return false;
            position += value.len;
            std.mem.swap(ThreadSet, &current, &next);
        }
    }

    // Follows the epsilon transitions from `start` at `position`. Each program
    // counter enters a set at most once, so the stack never exceeds its length.
    fn addThread(self: Pattern, set: *ThreadSet, stack: []u32, start: u32, position: usize, text_len: usize) void {
        if (set.contains(start)) return;
        set.insert(start);
        stack[0] = start;
        var top: usize = 1;
        while (top != 0) {
            top -= 1;
            const pc = stack[top];
            var targets: [2]?u32 = .{ null, null };
            switch (self.program[pc]) {
                .jump => |target| targets[0] = target,
                .split => |branches| targets = .{ branches[1], branches[0] },
                .text_start => if (position == 0) {
                    targets[0] = pc + 1;
                },
                .text_end => if (position == text_len) {
                    targets[0] = pc + 1;
                },
                .char, .any, .any_except_newline, .class, .match => {},
            }
            for (targets) |maybe_target| {
                const target = maybe_target orelse continue;
                if (set.contains(target)) continue;
                set.insert(target);
                stack[top] = target;
                top += 1;
            }
        }
    }

    fn classContains(self: Pattern, class: Class, codepoint: u21) bool {
        for (self.ranges[class.start..][0..class.len]) |entry| {
            if (codepoint >= entry.first and codepoint <= entry.last) return !class.negated;
        }
        return class.negated;
    }
};

const ThreadSet = struct {
    sparse: []u32,
    dense: []u32,
    len: u32 = 0,

    fn contains(self: *const ThreadSet, pc: u32) bool {
        const slot = self.sparse[pc];
        return slot < self.len and self.dense[slot] == pc;
    }

    fn insert(self: *ThreadSet, pc: u32) void {
        self.sparse[pc] = self.len;
        self.dense[self.len] = pc;
        self.len += 1;
    }
};

const Decoded = struct { codepoint: u21, len: usize };

// Invalid UTF-8 advances by one byte and matches as that byte's value.
fn decode(bytes: []const u8, index: usize) Decoded {
    const first = bytes[index];
    const len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .codepoint = first, .len = 1 };
    if (len > bytes.len - index) return .{ .codepoint = first, .len = 1 };
    const codepoint = std.unicode.utf8Decode(bytes[index..][0..len]) catch return .{ .codepoint = first, .len = 1 };
    return .{ .codepoint = codepoint, .len = len };
}

const Parser = struct {
    allocator: Allocator,
    source: []const u8,
    index: usize = 0,
    depth: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    children: std.ArrayList(u32) = .empty,
    ranges: std.ArrayList(Range) = .empty,

    fn deinit(self: *Parser) void {
        self.nodes.deinit(self.allocator);
        self.children.deinit(self.allocator);
        self.ranges.deinit(self.allocator);
    }

    fn peekByte(self: *const Parser) ?u8 {
        return self.peekByteAt(0);
    }

    fn peekByteAt(self: *const Parser, offset: usize) ?u8 {
        const position = self.index + offset;
        return if (position < self.source.len) self.source[position] else null;
    }

    fn nextCodepoint(self: *Parser) ?u21 {
        if (self.index >= self.source.len) return null;
        const decoded = decode(self.source, self.index);
        self.index += decoded.len;
        return decoded.codepoint;
    }

    fn addNode(self: *Parser, node: Node) Error!u32 {
        if (self.nodes.items.len >= max_program_length) return error.PatternTooLarge;
        try self.nodes.append(self.allocator, node);
        return @intCast(self.nodes.items.len - 1);
    }

    fn addSequence(self: *Parser, items: []const u32) Error!u32 {
        return switch (items.len) {
            0 => self.addNode(.empty),
            1 => items[0],
            else => self.addNode(.{ .concat = try self.addChildren(items) }),
        };
    }

    fn addChildren(self: *Parser, items: []const u32) Error!Children {
        const start: u32 = @intCast(self.children.items.len);
        try self.children.appendSlice(self.allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    fn addRepeat(self: *Parser, child: u32, bounds: Bounds) Error!u32 {
        return self.addNode(.{ .repeat = .{ .child = child, .min = bounds.min, .max = bounds.max } });
    }

    fn addClass(self: *Parser, start: usize, negated: bool) Error!u32 {
        return self.addNode(.{ .class = .{
            .start = @intCast(start),
            .len = @intCast(self.ranges.items.len - start),
            .negated = negated,
        } });
    }

    fn appendRange(self: *Parser, first: u21, last: u21) Error!void {
        try self.ranges.append(self.allocator, range(first, last));
    }

    // Appends sorted, disjoint ranges or their complement over all scalar values.
    fn appendRanges(self: *Parser, ranges: []const Range, complement: bool) Error!void {
        if (!complement) return self.ranges.appendSlice(self.allocator, ranges);
        var next: u32 = 0;
        for (ranges) |entry| {
            if (entry.first > next) try self.appendRange(@intCast(next), entry.first - 1);
            next = @as(u32, entry.last) + 1;
        }
        if (next <= max_codepoint) try self.appendRange(@intCast(next), max_codepoint);
    }

    // Regular expressions.

    fn parseRegex(self: *Parser) Error!u32 {
        const root = try self.parseAlternation();
        if (self.index != self.source.len) return error.InvalidPattern;
        return root;
    }

    fn parseAlternation(self: *Parser) Error!u32 {
        var branches = std.ArrayList(u32).empty;
        defer branches.deinit(self.allocator);
        try branches.append(self.allocator, try self.parseConcatenation());
        while (self.peekByte() == '|') {
            self.index += 1;
            try branches.append(self.allocator, try self.parseConcatenation());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.addNode(.{ .alternate = try self.addChildren(branches.items) });
    }

    fn parseConcatenation(self: *Parser) Error!u32 {
        var items = std.ArrayList(u32).empty;
        defer items.deinit(self.allocator);
        while (self.peekByte()) |byte| {
            if (byte == '|' or byte == ')') break;
            const atom = try self.parseRegexAtom();
            try items.append(self.allocator, try self.parseRegexQuantifier(atom));
        }
        return self.addSequence(items.items);
    }

    fn parseRegexAtom(self: *Parser) Error!u32 {
        switch (self.peekByte().?) {
            '(' => {
                self.index += 1;
                if (self.peekByte() == '?') {
                    if (self.peekByteAt(1) != ':') return error.UnsupportedPattern;
                    self.index += 2;
                }
                if (self.depth >= max_group_depth) return error.PatternTooLarge;
                self.depth += 1;
                const inner = try self.parseAlternation();
                self.depth -= 1;
                if (self.peekByte() != ')') return error.InvalidPattern;
                self.index += 1;
                return inner;
            },
            '[' => {
                self.index += 1;
                return self.parseRegexClass();
            },
            '.' => {
                self.index += 1;
                return self.addNode(.any_except_newline);
            },
            '^' => {
                self.index += 1;
                return self.addNode(.text_start);
            },
            '$' => {
                self.index += 1;
                return self.addNode(.text_end);
            },
            '\\' => {
                self.index += 1;
                const escaped = self.nextCodepoint() orelse return error.InvalidPattern;
                if (shorthandRanges(escaped)) |shorthand| {
                    const start = self.ranges.items.len;
                    try self.appendRanges(shorthand.ranges, false);
                    return self.addClass(start, shorthand.negated);
                }
                return self.addNode(.{ .char = try escapedLiteral(escaped) });
            },
            '*', '+', '?' => return error.InvalidPattern,
            else => return self.addNode(.{ .char = self.nextCodepoint().? }),
        }
    }

    fn parseRegexQuantifier(self: *Parser, atom: u32) Error!u32 {
        const bounds: Bounds = switch (self.peekByte() orelse return atom) {
            '*', '+', '?' => |byte| blk: {
                self.index += 1;
                break :blk switch (byte) {
                    '*' => .{ .min = 0, .max = null },
                    '+' => .{ .min = 1, .max = null },
                    else => .{ .min = 0, .max = 1 },
                };
            },
            '{' => (try self.parseCountedRepeat()) orelse return atom,
            else => return atom,
        };
        // Laziness does not change whether a match exists.
        if (self.peekByte() == '?') self.index += 1;
        if (self.peekByte()) |next| {
            if (next == '*' or next == '+' or next == '?') return error.InvalidPattern;
        }
        return self.addRepeat(atom, bounds);
    }

    // Parses `{n}`, `{n,}`, or `{n,m}`. Other braces remain literal text.
    fn parseCountedRepeat(self: *Parser) Error!?Bounds {
        var position = self.index + 1;
        const min = parseCount(self.source, &position) orelse return null;
        var max: ?u32 = min;
        if (position < self.source.len and self.source[position] == ',') {
            position += 1;
            max = parseCount(self.source, &position);
        }
        if (position >= self.source.len or self.source[position] != '}') return null;
        if (min > max_repeat_count or (max orelse 0) > max_repeat_count) return error.PatternTooLarge;
        if (max) |value| if (value < min) return error.InvalidPattern;
        self.index = position + 1;
        return .{ .min = min, .max = max };
    }

    fn parseRegexClass(self: *Parser) Error!u32 {
        var negated = false;
        if (self.peekByte() == '^') {
            negated = true;
            self.index += 1;
        }
        const start = self.ranges.items.len;
        var first = true;
        while (true) {
            const byte = self.peekByte() orelse return error.InvalidPattern;
            if (byte == ']' and !first) {
                self.index += 1;
                break;
            }
            first = false;
            if (byte == '[' and self.peekByteAt(1) == ':') return error.UnsupportedPattern;
            const low = (try self.parseRegexClassMember()) orelse continue;
            if (self.peekByte() == '-' and self.peekByteAt(1) != null and self.peekByteAt(1) != ']') {
                self.index += 1;
                const high = (try self.parseRegexClassMember()) orelse return error.InvalidPattern;
                if (high < low) return error.InvalidPattern;
                try self.appendRange(low, high);
            } else {
                try self.appendRange(low, low);
            }
        }
        return self.addClass(start, negated);
    }

    // Returns a literal member, or null after appending a shorthand class.
    fn parseRegexClassMember(self: *Parser) Error!?u21 {
        const codepoint = self.nextCodepoint() orelse return error.InvalidPattern;
        if (codepoint != '\\') return codepoint;
        const escaped = self.nextCodepoint() orelse return error.InvalidPattern;
        if (shorthandRanges(escaped)) |shorthand| {
            try self.appendRanges(shorthand.ranges, shorthand.negated);
            return null;
        }
        return try escapedLiteral(escaped);
    }

    // Lua patterns.

    fn parseLua(self: *Parser) Error!u32 {
        var items = std.ArrayList(u32).empty;
        defer items.deinit(self.allocator);
        if (self.peekByte() == '^') {
            self.index += 1;
            try items.append(self.allocator, try self.addNode(.text_start));
        }
        while (self.peekByte()) |byte| {
            if (byte == '$' and self.index + 1 == self.source.len) {
                self.index += 1;
                try items.append(self.allocator, try self.addNode(.text_end));
                break;
            }
            const single = try self.parseLuaSingle();
            const bounds: ?Bounds = switch (self.peekByte() orelse 0) {
                '*', '-' => .{ .min = 0, .max = null },
                '+' => .{ .min = 1, .max = null },
                '?' => .{ .min = 0, .max = 1 },
                else => null,
            };
            if (bounds) |value| {
                self.index += 1;
                try items.append(self.allocator, try self.addRepeat(single, value));
            } else {
                try items.append(self.allocator, single);
            }
        }
        return self.addSequence(items.items);
    }

    fn parseLuaSingle(self: *Parser) Error!u32 {
        switch (self.peekByte().?) {
            '.' => {
                self.index += 1;
                return self.addNode(.any);
            },
            '%' => {
                self.index += 1;
                const escaped = self.nextCodepoint() orelse return error.InvalidPattern;
                const start = self.ranges.items.len;
                if (try self.appendLuaClass(escaped)) return self.addClass(start, false);
                return self.addNode(.{ .char = escaped });
            },
            '[' => {
                self.index += 1;
                return self.parseLuaSet();
            },
            '(', ')' => return error.UnsupportedPattern,
            else => return self.addNode(.{ .char = self.nextCodepoint().? }),
        }
    }

    fn parseLuaSet(self: *Parser) Error!u32 {
        var negated = false;
        if (self.peekByte() == '^') {
            negated = true;
            self.index += 1;
        }
        const start = self.ranges.items.len;
        var first = true;
        while (true) {
            const byte = self.peekByte() orelse return error.InvalidPattern;
            if (byte == ']' and !first) {
                self.index += 1;
                break;
            }
            first = false;
            if (byte == '%') {
                self.index += 1;
                const escaped = self.nextCodepoint() orelse return error.InvalidPattern;
                if (!try self.appendLuaClass(escaped)) try self.appendRange(escaped, escaped);
                continue;
            }
            const low = self.nextCodepoint().?;
            if (self.peekByte() == '-' and self.peekByteAt(1) != null and self.peekByteAt(1) != ']') {
                self.index += 1;
                const high = self.nextCodepoint().?;
                // Lua accepts a reversed range as an empty one.
                if (low <= high) try self.appendRange(low, high);
            } else {
                try self.appendRange(low, low);
            }
        }
        return self.addClass(start, negated);
    }

    // Appends the class a `%` escape names. An uppercase letter selects the
    // complement. Returns false when the escape denotes a literal character.
    fn appendLuaClass(self: *Parser, letter: u21) Error!bool {
        const lower: u21 = if (letter >= 'A' and letter <= 'Z') letter + ('a' - 'A') else letter;
        const ranges: []const Range = switch (lower) {
            'a' => &lua_alpha_ranges,
            'c' => &lua_control_ranges,
            'd' => &digit_ranges,
            'g' => &lua_graph_ranges,
            'l' => &lua_lower_ranges,
            'p' => &lua_punct_ranges,
            's' => &space_ranges,
            'u' => &lua_upper_ranges,
            'w' => &lua_alnum_ranges,
            'x' => &lua_hex_ranges,
            // Balanced matches, frontiers, and back-references need captures.
            'b', 'f', '0'...'9' => return error.UnsupportedPattern,
            else => return false,
        };
        try self.appendRanges(ranges, letter != lower);
        return true;
    }
};

const Shorthand = struct { ranges: []const Range, negated: bool };

fn shorthandRanges(letter: u21) ?Shorthand {
    return switch (letter) {
        'd' => .{ .ranges = &digit_ranges, .negated = false },
        'D' => .{ .ranges = &digit_ranges, .negated = true },
        'w' => .{ .ranges = &word_ranges, .negated = false },
        'W' => .{ .ranges = &word_ranges, .negated = true },
        's' => .{ .ranges = &space_ranges, .negated = false },
        'S' => .{ .ranges = &space_ranges, .negated = true },
        else => null,
    };
}

// Escaped punctuation is literal. Other escaped letters and digits name
// features outside the supported subset, such as `\b` or back-references.
fn escapedLiteral(letter: u21) Error!u21 {
    return switch (letter) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'f' => 0x0C,
        'v' => 0x0B,
        else => if (letter < 0x80 and std.ascii.isAlphanumeric(@intCast(letter))) error.UnsupportedPattern else letter,
    };
}

fn parseCount(source: []const u8, position: *usize) ?u32 {
    const start = position.*;
    var value: u32 = 0;
    while (position.* < source.len and std.ascii.isDigit(source[position.*])) : (position.* += 1) {
        value = std.math.mul(u32, value, 10) catch return null;
        value = std.math.add(u32, value, source[position.*] - '0') catch return null;
    }
    return if (position.* == start) null else value;
}

const Compiler = struct {
    allocator: Allocator,
    nodes: []const Node,
    children: []const u32,
    program: std.ArrayList(Inst) = .empty,

    fn here(self: *const Compiler) u32 {
        return @intCast(self.program.items.len);
    }

    fn push(self: *Compiler, inst: Inst) Error!u32 {
        if (self.program.items.len >= max_program_length) return error.PatternTooLarge;
        try self.program.append(self.allocator, inst);
        return @intCast(self.program.items.len - 1);
    }

    fn childSlice(self: *const Compiler, children: Children) []const u32 {
        return self.children[children.start..][0..children.len];
    }

    fn emit(self: *Compiler, index: u32) Error!void {
        switch (self.nodes[index]) {
            .empty => {},
            .char => |codepoint| _ = try self.push(.{ .char = codepoint }),
            .any => _ = try self.push(.any),
            .any_except_newline => _ = try self.push(.any_except_newline),
            .class => |class| _ = try self.push(.{ .class = class }),
            .text_start => _ = try self.push(.text_start),
            .text_end => _ = try self.push(.text_end),
            .concat => |children| for (self.childSlice(children)) |child| try self.emit(child),
            .alternate => |children| try self.emitAlternation(self.childSlice(children)),
            .repeat => |repeat| try self.emitRepeat(repeat),
        }
    }

    fn emitAlternation(self: *Compiler, branches: []const u32) Error!void {
        var exits = std.ArrayList(u32).empty;
        defer exits.deinit(self.allocator);
        for (branches[0 .. branches.len - 1]) |branch| {
            const split = try self.push(.{ .split = .{ 0, 0 } });
            try self.emit(branch);
            try exits.append(self.allocator, try self.push(.{ .jump = 0 }));
            self.program.items[split] = .{ .split = .{ split + 1, self.here() } };
        }
        try self.emit(branches[branches.len - 1]);
        const end = self.here();
        for (exits.items) |exit| self.program.items[exit] = .{ .jump = end };
    }

    fn emitRepeat(self: *Compiler, repeat: Repeat) Error!void {
        for (0..repeat.min) |_| try self.emit(repeat.child);
        if (repeat.max) |max| {
            var optional = std.ArrayList(u32).empty;
            defer optional.deinit(self.allocator);
            for (repeat.min..max) |_| {
                try optional.append(self.allocator, try self.push(.{ .split = .{ 0, 0 } }));
                try self.emit(repeat.child);
            }
            const end = self.here();
            for (optional.items) |split| self.program.items[split] = .{ .split = .{ split + 1, end } };
        } else {
            const loop = try self.push(.{ .split = .{ 0, 0 } });
            try self.emit(repeat.child);
            _ = try self.push(.{ .jump = loop });
            self.program.items[loop] = .{ .split = .{ loop + 1, self.here() } };
        }
    }
};
