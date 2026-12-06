//! Patches: partial updates of record values, the values of `Patch<T>`.
//!
//! A patch of the record type T is a trie over T's fields, ordered by their
//! declaration. An entry either sets its field to a value or applies a nested
//! patch to the field's current value. A whole value of T is also a patch of
//! T, the one that replaces every field, so a `Patch<T>` value is a record or
//! a trie. `base with p` applies p to base, and `compose(p, q)` is the patch
//! that applies p and then q:
//!
//!   r with set(v) at f      = r[f := v]
//!   r with nested(n) at f   = r[f := r.f with n]
//!   r with R                = R
//!   (e with p) with q       = e with compose(p, q)
//!
//! The algebra is generic over a value domain, so the evaluator and the
//! abstract interpreter share this one implementation. An abstract entry may
//! both set and nest, meaning the field takes either alternative; a concrete
//! entry does exactly one.
const std = @import("std");
const language_type = @import("language_type");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;
const Type = language_type.Type;

/// How a `with` entry changes its path: `path = value` or `path with value`.
pub const Op = enum { set, apply };

/// One field on the path of an entry.
pub const Step = struct {
    /// The field name, borrowed from the record declaration.
    field: []const u8,
    /// The field's position in the declaration of its record type.
    index: u32,
};

/// What checking records for a patch body: the patched record type and the
/// path of each entry, in source order.
pub const Layout = struct {
    ty: Type,
    paths: []const []const Step,
};

pub fn Trie(comptime V: type) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            /// The field name, borrowed from the record declaration.
            field: []const u8,
            /// The field's position in the declaration of the patched record.
            index: u32,
            /// Replaces the field with this value.
            set: ?V = null,
            /// Applies this patch to the field's current value.
            nested: ?Self = null,
        };

        /// Ordered by `index`; no two entries share a field.
        entries: []const Entry = &.{},
    };
}

/// The parts of a `Patch<T>` value: the record that replaces the whole value
/// and the trie that updates its fields. A concrete value has exactly one.
pub fn View(comptime V: type) type {
    return struct {
        whole: ?V = null,
        trie: ?Trie(V) = null,
    };
}

/// The patch algebra over a value domain D, which declares:
///
///   Value                          the values
///   owned: bool                    results own storage that drop releases
///   allocator(d) Allocator
///   view(d, value) View(Value)     the parts of a patch value
///   copy(d, value) !Value
///   drop(d, *Value) void
///   field(d, record, entry) Value  the field's current value, borrowed
///   putField(d, *record, entry, value) !void      takes value
///   wrap(d, like, trie) !Value     a patch of like's type; takes trie
///   join(d, a, b) !Value           either value; takes both
///
/// Values passed in are borrowed unless noted; results are new.
pub fn Algebra(comptime D: type) type {
    return struct {
        pub const V = D.Value;
        pub const T = Trie(V);
        pub const Entry = T.Entry;

        /// `base with patch`.
        pub fn apply(d: D, base: V, patch: V) anyerror!V {
            const view = d.view(patch);
            var whole: ?V = if (view.whole) |value| try d.copy(value) else null;
            errdefer if (whole) |*value| d.drop(value);
            const trie = view.trie orelse return whole orelse try d.copy(base);
            const applied = try applyTrie(d, base, trie);
            const first = whole orelse return applied;
            whole = null;
            return d.join(first, applied);
        }

        /// Applies a trie to a record, or composes it after a patch.
        pub fn applyTrie(d: D, base: V, trie: T) anyerror!V {
            const view = d.view(base);
            var applied: ?V = if (view.whole) |record| try applyEntries(d, record, trie) else null;
            errdefer if (applied) |*value| d.drop(value);
            const prior = view.trie orelse return applied orelse try d.copy(base);
            const composed = try d.wrap(base, try composeTries(d, prior, trie));
            const first = applied orelse return composed;
            applied = null;
            return d.join(first, composed);
        }

        /// `compose(p, q)`: the patch that applies p and then q.
        pub fn compose(d: D, p: V, q: V) anyerror!V {
            return @This().apply(d, p, q);
        }

        fn applyEntries(d: D, record: V, trie: T) anyerror!V {
            var result = try d.copy(record);
            errdefer d.drop(&result);
            for (trie.entries) |entry| {
                const value = try entryValue(d, d.field(result, entry), entry);
                try d.putField(&result, entry, value);
            }
            return result;
        }

        /// The value a field takes when the entry applies to its current value.
        fn entryValue(d: D, current: V, entry: Entry) anyerror!V {
            var set: ?V = if (entry.set) |value| try d.copy(value) else null;
            errdefer if (set) |*value| d.drop(value);
            const nested = entry.nested orelse return set orelse try d.copy(current);
            const applied = try applyTrie(d, current, nested);
            const first = set orelse return applied;
            set = null;
            return d.join(first, applied);
        }

        /// The trie that applies p and then q.
        pub fn composeTries(d: D, p: T, q: T) anyerror!T {
            var entries: std.ArrayList(Entry) = .empty;
            errdefer dropEntries(d, &entries);
            try entries.ensureTotalCapacity(d.allocator(), p.entries.len + q.entries.len);
            var i: usize = 0;
            var j: usize = 0;
            while (i < p.entries.len or j < q.entries.len) {
                if (j == q.entries.len or (i < p.entries.len and p.entries[i].index < q.entries[j].index)) {
                    entries.appendAssumeCapacity(try copyEntry(d, p.entries[i]));
                    i += 1;
                } else if (i == p.entries.len or q.entries[j].index < p.entries[i].index) {
                    entries.appendAssumeCapacity(try copyEntry(d, q.entries[j]));
                    j += 1;
                } else {
                    if (try composeEntry(d, p.entries[i], q.entries[j])) |entry| entries.appendAssumeCapacity(entry);
                    i += 1;
                    j += 1;
                }
            }
            return finish(d, &entries);
        }

        fn composeEntry(d: D, p: Entry, q: Entry) anyerror!?Entry {
            var result = Entry{ .field = q.field, .index = q.index };
            errdefer dropEntry(d, &result);
            if (q.set) |value| result.set = try d.copy(value);
            if (q.nested) |n| {
                if (p.set) |value| {
                    const applied = try applyTrie(d, value, n);
                    if (result.set) |first| {
                        result.set = null;
                        result.set = try d.join(first, applied);
                    } else result.set = applied;
                }
                if (p.nested) |m| result.nested = try composeTries(d, m, n);
            }
            return normalized(d, result);
        }

        /// Either trie, for the abstract domain. A field one side leaves
        /// unchanged keeps that alternative as an empty nested patch.
        pub fn joinTries(d: D, a: T, b: T) anyerror!T {
            var entries: std.ArrayList(Entry) = .empty;
            errdefer dropEntries(d, &entries);
            try entries.ensureTotalCapacity(d.allocator(), a.entries.len + b.entries.len);
            var i: usize = 0;
            var j: usize = 0;
            while (i < a.entries.len or j < b.entries.len) {
                if (j == b.entries.len or (i < a.entries.len and a.entries[i].index < b.entries[j].index)) {
                    entries.appendAssumeCapacity(try withUnchanged(d, a.entries[i]));
                    i += 1;
                } else if (i == a.entries.len or b.entries[j].index < a.entries[i].index) {
                    entries.appendAssumeCapacity(try withUnchanged(d, b.entries[j]));
                    j += 1;
                } else {
                    const left = a.entries[i];
                    const right = b.entries[j];
                    var entry = Entry{ .field = left.field, .index = left.index };
                    errdefer dropEntry(d, &entry);
                    if (left.set) |value| entry.set = try d.copy(value);
                    if (right.set) |value| {
                        const copied = try d.copy(value);
                        if (entry.set) |first| {
                            entry.set = null;
                            entry.set = try d.join(first, copied);
                        } else entry.set = copied;
                    }
                    if (left.nested) |n| {
                        entry.nested = if (right.nested) |m| try joinTries(d, n, m) else try copyTrie(d, n);
                    } else if (right.nested) |m| entry.nested = try copyTrie(d, m);
                    entries.appendAssumeCapacity(entry);
                    i += 1;
                    j += 1;
                }
            }
            return finish(d, &entries);
        }

        fn withUnchanged(d: D, entry: Entry) anyerror!Entry {
            var result = Entry{ .field = entry.field, .index = entry.index };
            errdefer dropEntry(d, &result);
            if (entry.set) |value| result.set = try d.copy(value);
            result.nested = try joinTries(d, entry.nested orelse .{}, .{});
            return result;
        }

        /// The trie of a `with` body. Paths, operations and values are in
        /// source order; values are borrowed.
        pub fn literal(d: D, paths: []const []const Step, ops: []const Op, values: []const V) anyerror!T {
            std.debug.assert(paths.len == ops.len and paths.len == values.len);
            var result = T{};
            errdefer dropTrie(d, result);
            for (paths, ops, values) |path, op, value| {
                const one = try singlePath(d, path, op, value);
                defer dropTrie(d, one);
                const next = try composeTries(d, result, one);
                dropTrie(d, result);
                result = next;
            }
            return result;
        }

        fn singlePath(d: D, path: []const Step, op: Op, value: V) anyerror!T {
            if (path.len == 0) return error.InvalidPatch;
            const last = path[path.len - 1];
            var entry = Entry{ .field = last.field, .index = last.index };
            switch (op) {
                .set => entry.set = try d.copy(value),
                .apply => {
                    errdefer dropEntry(d, &entry);
                    const view = d.view(value);
                    if (view.whole) |whole| entry.set = try d.copy(whole);
                    if (view.trie) |trie| entry.nested = try copyTrie(d, trie);
                    if (entry.set == null and entry.nested == null) entry.nested = .{};
                },
            }
            var trie = try single(d, entry);
            var index = path.len - 1;
            while (index > 0) {
                index -= 1;
                trie = try single(d, .{ .field = path[index].field, .index = path[index].index, .nested = trie });
            }
            return trie;
        }

        /// A trie of one entry; takes the entry.
        fn single(d: D, entry: Entry) !T {
            var owned = entry;
            errdefer dropEntry(d, &owned);
            const entries = try d.allocator().alloc(Entry, 1);
            entries[0] = owned;
            return .{ .entries = entries };
        }

        /// Drops an entry that neither sets nor changes its field.
        fn normalized(d: D, entry: Entry) ?Entry {
            if (entry.set != null) return entry;
            if (entry.nested) |nested| if (nested.entries.len != 0) return entry;
            var dropped = entry;
            dropEntry(d, &dropped);
            return null;
        }

        fn finish(d: D, entries: *std.ArrayList(Entry)) !T {
            if (entries.items.len == 0) {
                entries.deinit(d.allocator());
                return .{};
            }
            return .{ .entries = try entries.toOwnedSlice(d.allocator()) };
        }

        pub fn copyTrie(d: D, trie: T) anyerror!T {
            if (!D.owned) return trie;
            var entries: std.ArrayList(Entry) = .empty;
            errdefer dropEntries(d, &entries);
            try entries.ensureTotalCapacity(d.allocator(), trie.entries.len);
            for (trie.entries) |entry| entries.appendAssumeCapacity(try copyEntry(d, entry));
            return finish(d, &entries);
        }

        fn copyEntry(d: D, entry: Entry) anyerror!Entry {
            var result = Entry{ .field = entry.field, .index = entry.index };
            errdefer dropEntry(d, &result);
            if (entry.set) |value| result.set = try d.copy(value);
            if (entry.nested) |nested| result.nested = try copyTrie(d, nested);
            return result;
        }

        pub fn dropTrie(d: D, trie: T) void {
            if (!D.owned) return;
            for (trie.entries) |entry| {
                var owned = entry;
                dropEntry(d, &owned);
            }
            if (trie.entries.len != 0) d.allocator().free(trie.entries);
        }

        fn dropEntry(d: D, entry: *Entry) void {
            if (!D.owned) return;
            if (entry.set) |*value| d.drop(value);
            if (entry.nested) |nested| dropTrie(d, nested);
            entry.set = null;
            entry.nested = null;
        }

        fn dropEntries(d: D, entries: *std.ArrayList(Entry)) void {
            for (entries.items) |*entry| dropEntry(d, entry);
            entries.deinit(d.allocator());
        }
    };
}

// Concrete values ------------------------------------------------------------

/// A patch that is not a whole value. Owns its type and trie.
pub const PatchValue = struct {
    /// The patched record type T.
    ty: Type,
    trie: Ops.T = .{},

    pub fn deinit(self: *PatchValue, allocator: Allocator) void {
        self.ty.deinit(allocator);
        Ops.dropTrie(.{ .gpa = allocator }, self.trie);
        self.trie = .{};
    }

    pub fn clone(self: PatchValue, allocator: Allocator) anyerror!PatchValue {
        var ty = try self.ty.clone(allocator);
        errdefer ty.deinit(allocator);
        return .{ .ty = ty, .trie = try Ops.copyTrie(.{ .gpa = allocator }, self.trie) };
    }
};

/// The runtime values of the evaluator.
pub const Concrete = struct {
    pub const Value = model.Value;
    pub const owned = true;

    gpa: Allocator,

    pub fn allocator(self: Concrete) Allocator {
        return self.gpa;
    }

    pub fn view(_: Concrete, value: Value) View(Value) {
        return switch (value) {
            .patch => |patch| .{ .trie = patch.trie },
            else => .{ .whole = value },
        };
    }

    pub fn copy(self: Concrete, value: Value) !Value {
        return value.clone(self.gpa);
    }

    pub fn drop(self: Concrete, value: *Value) void {
        value.deinit(self.gpa);
    }

    pub fn field(_: Concrete, record: Value, entry: Ops.Entry) Value {
        return switch (record) {
            .record => |value| value.field(entry.field) orelse .{ .none = {} },
            // A path through a Group field ends at its gap.
            .group => |group| .{ .number = group.gap },
            else => .{ .none = {} },
        };
    }

    pub fn putField(self: Concrete, record: *Value, entry: Ops.Entry, value: Value) !void {
        var owned_value = value;
        errdefer owned_value.deinit(self.gpa);
        if (record.* == .group) {
            if (!std.mem.eql(u8, entry.field, "gap") or owned_value != .number) return error.InvalidPatch;
            record.group.gap = owned_value.number;
            return;
        }
        if (record.* != .record) return error.InvalidPatch;
        for (record.record.fields.items) |*item| {
            if (!std.mem.eql(u8, item.name, entry.field)) continue;
            item.value.deinit(self.gpa);
            item.value = owned_value;
            // A nested patch keeps whether the field itself was written.
            if (entry.set != null) item.explicit = true;
            return;
        }
        try record.record.fields.append(self.gpa, .{ .name = entry.field, .value = owned_value });
    }

    pub fn wrap(self: Concrete, like: Value, trie: Ops.T) !Value {
        errdefer Ops.dropTrie(self, trie);
        const ty = switch (like) {
            .patch => |patch| patch.ty,
            .record => |record| record.ty,
            else => return error.InvalidPatch,
        };
        return .{ .patch = .{ .ty = try ty.clone(self.gpa), .trie = trie } };
    }

    /// Concrete entries never hold alternatives.
    pub fn join(self: Concrete, a: Value, b: Value) !Value {
        var left = a;
        var right = b;
        left.deinit(self.gpa);
        right.deinit(self.gpa);
        return error.InvalidPatch;
    }
};

pub const Ops = Algebra(Concrete);

/// `base with patch` over runtime values.
pub fn apply(allocator: Allocator, base: model.Value, patch: model.Value) !model.Value {
    return Ops.apply(.{ .gpa = allocator }, base, patch);
}

/// The trie of a checked `with` body over runtime values, which are borrowed.
pub fn literal(allocator: Allocator, layout: Layout, ops: []const Op, values: []const model.Value) !Ops.T {
    return Ops.literal(.{ .gpa = allocator }, layout.paths, ops, values);
}

/// `with { entries }` as a runtime value of `Patch<layout.ty>`.
pub fn literalValue(allocator: Allocator, layout: Layout, ops: []const Op, values: []const model.Value) !model.Value {
    var ty = try layout.ty.clone(allocator);
    errdefer ty.deinit(allocator);
    return .{ .patch = .{ .ty = ty, .trie = try literal(allocator, layout, ops, values) } };
}

/// Applies a checked `with` body to a record or patch value.
pub fn applyLiteral(allocator: Allocator, base: model.Value, layout: Layout, ops: []const Op, values: []const model.Value) !model.Value {
    const d = Concrete{ .gpa = allocator };
    const trie = try literal(allocator, layout, ops, values);
    defer Ops.dropTrie(d, trie);
    return Ops.applyTrie(d, base, trie);
}

/// Whether a runtime value of `Patch<T>` is a whole value of T.
pub fn isWhole(value: model.Value) bool {
    return value != .patch;
}

// Hashing ----------------------------------------------------------------------

/// Hashes a runtime value in its normal form: patch entries in declaration
/// order and record fields by name, so equal values hash equally whatever
/// order their fields were written in.
pub fn hash(hasher: anytype, value: model.Value) void {
    hasher.update(&.{@intFromEnum(std.meta.activeTag(value))});
    switch (value) {
        .none, .void => {},
        .document, .page, .object => |id| hashInt(hasher, id),
        .binding_ref => |id| hashInt(hasher, id),
        .selection => |selection| {
            hasher.update(&.{@intFromEnum(selection.item_tag)});
            hashInt(hasher, selection.ids.items.len);
            for (selection.ids.items) |id| hashInt(hasher, id);
        },
        .anchor => |anchor| switch (anchor) {
            .page => |page| {
                hasher.update(&.{ 0, @intFromEnum(page.anchor) });
                hashInt(hasher, page.page_id);
                hashFloat(hasher, page.offset);
            },
            .node => |node| {
                hasher.update(&.{ 1, @intFromEnum(node.anchor) });
                hashInt(hasher, node.node_id);
                hashFloat(hasher, node.offset);
            },
        },
        .dimension => |dimension| {
            hasher.update(&.{ @intFromBool(dimension.page), @intFromEnum(dimension.axis) });
            hashInt(hasher, dimension.node_id);
            hashFloat(hasher, dimension.scale);
            hashFloat(hasher, dimension.offset);
        },
        .function => |function| {
            hashBytes(hasher, function.name);
            hashInt(hasher, function.module_id);
            hashInt(hasher, function.closure_id orelse std.math.maxInt(usize));
        },
        .string => |text| hashBytes(hasher, text),
        .enum_case => |case| {
            hashBytes(hasher, case.enum_name);
            hashBytes(hasher, case.case_name);
        },
        .record => |record| {
            hashType(hasher, record.ty);
            hashInt(hasher, record.fields.items.len);
            var previous: ?[]const u8 = null;
            // Visit fields by name without allocating: repeatedly take the
            // least name greater than the previous one.
            for (record.fields.items) |_| {
                var next: ?*const model.RecordFieldValue = null;
                for (record.fields.items) |*item| {
                    if (previous) |name| if (!std.mem.lessThan(u8, name, item.name)) continue;
                    if (next == null or std.mem.lessThan(u8, item.name, next.?.name)) next = item;
                }
                const item = next orelse break;
                hashBytes(hasher, item.name);
                hash(hasher, item.value);
                previous = item.name;
            }
        },
        .patch => |patch| {
            hashType(hasher, patch.ty);
            hashTrie(hasher, patch.trie);
        },
        .group => |group| {
            hasher.update(&.{@intFromEnum(group.composition)});
            hashFloat(hasher, group.gap);
            hashInt(hasher, group.children.items.len);
            for (group.children.items) |child| hash(hasher, child);
        },
        .path => |path| {
            hashInt(hasher, path.commands.len);
            for (path.commands) |command| {
                hasher.update(&.{@intFromEnum(std.meta.activeTag(command))});
                switch (command) {
                    .move_to, .line_to => |point| hashPoint(hasher, point),
                    .cubic_to => |cubic| {
                        hashPoint(hasher, cubic.control1);
                        hashPoint(hasher, cubic.control2);
                        hashPoint(hasher, cubic.end);
                    },
                    .close => {},
                }
            }
        },
        .number => |number| hashFloat(hasher, number),
        .boolean => |flag| hasher.update(&.{@intFromBool(flag)}),
        .constraints => |constraints| hashInt(hasher, constraints.items.items.len),
    }
}

fn hashTrie(hasher: anytype, trie: Ops.T) void {
    hashInt(hasher, trie.entries.len);
    for (trie.entries) |entry| {
        hashInt(hasher, entry.index);
        hasher.update(&.{ @intFromBool(entry.set != null), @intFromBool(entry.nested != null) });
        if (entry.set) |value| hash(hasher, value);
        if (entry.nested) |nested| hashTrie(hasher, nested);
    }
}

fn hashType(hasher: anytype, ty: Type) void {
    var inner = std.hash.Wyhash.init(0);
    ty.hashInto(&inner);
    hashInt(hasher, inner.final());
}

fn hashInt(hasher: anytype, value: anytype) void {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, @intCast(value)));
    hasher.update(&bytes);
}

fn hashFloat(hasher: anytype, value: f32) void {
    // Equal numbers hash equally: -0 is 0.
    const normalized: f32 = if (value == 0) 0 else value;
    hashInt(hasher, @as(u32, @bitCast(normalized)));
}

fn hashPoint(hasher: anytype, point: @import("path.zig").Point) void {
    hashFloat(hasher, point.x);
    hashFloat(hasher, point.y);
}

fn hashBytes(hasher: anytype, bytes: []const u8) void {
    hashInt(hasher, bytes.len);
    hasher.update(bytes);
}

// Flattening -------------------------------------------------------------------

/// A set entry of a patch, with its dotted path from the patched record.
pub const Flat = struct {
    path: []const u8,
    value: *const model.Value,
};

/// The set entries of a trie in declaration order, each with its dotted
/// path. Callers free every path and the slice.
pub fn flatten(allocator: Allocator, trie: Ops.T) ![]Flat {
    var out: std.ArrayList(Flat) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item.path);
        out.deinit(allocator);
    }
    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(allocator);
    try flattenInto(allocator, trie, &prefix, &out);
    return out.toOwnedSlice(allocator);
}

pub fn freeFlat(allocator: Allocator, items: []Flat) void {
    for (items) |item| allocator.free(item.path);
    allocator.free(items);
}

fn flattenInto(allocator: Allocator, trie: Ops.T, prefix: *std.ArrayList(u8), out: *std.ArrayList(Flat)) !void {
    for (trie.entries) |*entry| {
        const mark = prefix.items.len;
        defer prefix.shrinkRetainingCapacity(mark);
        if (mark != 0) try prefix.append(allocator, '.');
        try prefix.appendSlice(allocator, entry.field);
        if (entry.set) |*value| {
            const path = try allocator.dupe(u8, prefix.items);
            errdefer allocator.free(path);
            try out.append(allocator, .{ .path = path, .value = value });
        }
        if (entry.nested) |nested| try flattenInto(allocator, nested, prefix, out);
    }
}
