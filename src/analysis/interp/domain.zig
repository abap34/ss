//! The abstract value domain of the analysis. One value describes every
//! fact a program point needs: the functions it may call, the placement
//! bindings it may name, the selections it may denote, the settings owner
//! it may be, the page and display tree its placements live in and the
//! collections it was selected from.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const resources = @import("../resources.zig");

pub const Resource = resources.Resource;
pub const PageId = resources.PageId;
pub const PageScope = resources.ResourceScope;
pub const Owner = resources.PropertyOwner;
pub const PlacementScope = resources.PlacementScope;

/// A small may-analysis. Bottom means no evidence has arrived; runtime
/// values of unknown truth are both.
pub const Alternatives = enum(u2) {
    bottom = 0,
    no = 1,
    yes = 2,
    either = 3,

    pub fn from(value: bool) Alternatives {
        return if (value) .yes else .no;
    }

    pub fn join(a: Alternatives, b: Alternatives) Alternatives {
        return @fromBackingInt(@intCast(@backingInt(a) | @backingInt(b)));
    }

    pub fn negate(self: Alternatives) Alternatives {
        return switch (self) {
            .no => .yes,
            .yes => .no,
            else => self,
        };
    }

    pub fn orUnknown(self: Alternatives) Alternatives {
        return if (self == .bottom) .either else self;
    }
};

// Facts about normal evaluation, kept separately from a selection's possible
// elements. An empty selection is a value; first(empty) produces no value.
pub const ReadPath = struct {
    items: Alternatives = .bottom,
    no_value: bool = false,
    unknown_target: bool = false,

    pub fn eql(a: ReadPath, b: ReadPath) bool {
        return std.meta.eql(a, b);
    }

    pub fn join(a: ReadPath, b: ReadPath) ReadPath {
        if (a.no_value) return b;
        if (b.no_value) return a;
        return .{ .items = a.items.join(b.items), .unknown_target = a.unknown_target or b.unknown_target };
    }

    pub fn selection(self: ReadPath, items: Alternatives) ReadPath {
        var path = self;
        path.items = items;
        return path;
    }

    pub fn membership(self: ReadPath) Alternatives {
        return if (self.items == .bottom) .either else self.items;
    }

    pub fn element(self: ReadPath) ReadPath {
        return if (self.items == .no) .{ .no_value = true } else self.selection(.bottom);
    }

    // An empty collection contributes its membership, never a candidate
    // element. Non-selection values use the ordinary value join.
    pub fn emptyOperand(left: ReadPath, right: ReadPath) ?enum { left, right } {
        if (left.items == .bottom or right.items == .bottom or left.items == right.items) return null;
        return if (left.items == .no) .left else if (right.items == .no) .right else null;
    }

    pub fn filtered(self: ReadPath, predicate: Alternatives) ReadPath {
        return self.selection(if (self.items == .no or predicate == .no) .no else if (predicate == .yes) self.membership() else .either);
    }

    pub const SetOp = enum { sum, intersection, difference };

    pub fn setMembership(op: SetOp, left: ReadPath, right: ReadPath) Alternatives {
        const a = left.membership();
        const b = right.membership();
        return switch (op) {
            .sum => if (a == .yes or b == .yes) .yes else if (a == .no) b else if (b == .no) a else .either,
            .intersection => if (a == .no or b == .no) .no else .either,
            .difference => if (a == .no) .no else if (b == .no) a else .either,
        };
    }

    /// The placement bindings a dereference reads once discovery has closed.
    pub fn reads(self: ReadPath, targets: BindingTargets) error{UnresolvedPlacementReference}![]const u32 {
        if (self.no_value) return &.{};
        if (self.unknown_target or targets.ids.len == 0) return error.UnresolvedPlacementReference;
        return targets.ids;
    }
};

// Sorted, immutable binding IDs. Copies through records and closures share the
// same set; joining an existing subset allocates nothing.
pub const BindingTargets = struct {
    ids: []const u32 = &.{},

    pub fn eql(a: BindingTargets, b: BindingTargets) bool {
        return std.mem.eql(u32, a.ids, b.ids);
    }

    pub fn one(allocator: std.mem.Allocator, id: u32) !BindingTargets {
        return .{ .ids = try allocator.dupe(u32, &.{id}) };
    }

    pub fn merge(a: BindingTargets, b: BindingTargets, allocator: std.mem.Allocator) !BindingTargets {
        if (a.ids.len == 0) return b;
        if (b.ids.len == 0 or a.ids.ptr == b.ids.ptr and a.ids.len == b.ids.len) return a;
        var i: usize = 0;
        var j: usize = 0;
        var shared: usize = 0;
        while (i < a.ids.len and j < b.ids.len) {
            if (a.ids[i] == b.ids[j]) {
                shared += 1;
                i += 1;
                j += 1;
            } else if (a.ids[i] < b.ids[j]) i += 1 else j += 1;
        }
        if (shared == b.ids.len) return a;
        if (shared == a.ids.len) return b;
        const result = try allocator.alloc(u32, a.ids.len + b.ids.len - shared);
        i = 0;
        j = 0;
        for (result) |*id| {
            if (j == b.ids.len or (i < a.ids.len and a.ids[i] < b.ids[j])) {
                id.* = a.ids[i];
                i += 1;
            } else {
                id.* = b.ids[j];
                j += 1;
                if (i < a.ids.len and a.ids[i] == id.*) i += 1;
            }
        }
        return .{ .ids = result };
    }
};

/// A lambda together with one captured environment.
pub const LambdaKey = struct {
    module_id: core.SourceModuleId,
    span: ast.Span,
    capture_id: usize = 0,
    analysis_id: ?u64 = null,
};

/// The identity of a function value: a declaration or a closure.
pub const Label = union(enum) {
    function: core.FunctionKey,
    lambda: LambdaKey,

    pub fn moduleId(self: Label) core.SourceModuleId {
        return switch (self) {
            .function => |key| key.module_id,
            .lambda => |key| key.module_id,
        };
    }

    pub fn lessThan(_: void, left: Label, right: Label) bool {
        return switch (left) {
            .function => |left_key| switch (right) {
                .function => |right_key| functionKeyLessThan(left_key, right_key),
                .lambda => true,
            },
            .lambda => |left_key| switch (right) {
                .function => false,
                .lambda => |right_key| if (left_key.module_id != right_key.module_id)
                    left_key.module_id < right_key.module_id
                else if (!spanEql(left_key.span, right_key.span))
                    spanLessThan(left_key.span, right_key.span)
                else if (left_key.analysis_id != right_key.analysis_id)
                    optionalIdLessThan(u64, left_key.analysis_id, right_key.analysis_id)
                else
                    left_key.capture_id < right_key.capture_id,
            },
        };
    }
};

pub const LabelContext = struct {
    pub fn hash(_: LabelContext, label: Label) u64 {
        var hasher = std.hash.Wyhash.init(0);
        switch (label) {
            .function => |key| {
                hasher.update(&.{0});
                hasher.update(std.mem.asBytes(&key.module_id));
                hasher.update(key.name);
                std.hash.autoHash(&hasher, key.instance_id);
                std.hash.autoHash(&hasher, key.declaration_start);
            },
            .lambda => |key| {
                hasher.update(&.{1});
                hasher.update(std.mem.asBytes(&key.module_id));
                hasher.update(std.mem.asBytes(&key.span.start));
                hasher.update(std.mem.asBytes(&key.span.end));
                hasher.update(std.mem.asBytes(&key.capture_id));
                std.hash.autoHash(&hasher, key.analysis_id);
            },
        }
        return hasher.final();
    }

    pub fn eql(_: LabelContext, left: Label, right: Label) bool {
        return switch (left) {
            .function => |left_key| switch (right) {
                .function => |right_key| left_key.eql(right_key),
                .lambda => false,
            },
            .lambda => |left_key| switch (right) {
                .function => false,
                .lambda => |right_key| left_key.module_id == right_key.module_id and spanEql(left_key.span, right_key.span) and left_key.capture_id == right_key.capture_id and left_key.analysis_id == right_key.analysis_id,
            },
        };
    }
};

pub const LabelMap = std.HashMap(Label, void, LabelContext, std.hash_map.default_max_load_percentage);

/// Joins owners of settings. Null is the absence of evidence.
pub fn joinOwners(left: ?Owner, right: ?Owner) ?Owner {
    const a = left orelse return right;
    const b = right orelse return left;
    return a.merge(b);
}

fn joinPageScopes(left: ?PageScope, right: ?PageScope) ?PageScope {
    const a = left orelse return right;
    const b = right orelse return left;
    return if (a.eql(b)) a else .any;
}

fn joinPlacements(left: ?PlacementScope, right: ?PlacementScope) ?PlacementScope {
    const a = left orelse return right;
    const b = right orelse return left;
    return a.join(b);
}

fn optionalEql(comptime T: type, left: ?T, right: ?T) bool {
    if (left) |value| return if (right) |other| value.eql(other) else false;
    return right == null;
}

pub fn ownerEql(left: ?Owner, right: ?Owner) bool {
    if (left) |value| return if (right) |other| value.eql(other) else false;
    return right == null;
}

/// The abstract value of an expression.
///
/// Function candidates follow the runtime value shape. Optional values use
/// the same facts as their present value; none contributes no candidates.
/// `unknown` also describes unspecified record fields and group members.
/// Explicit fields refine them, for example after a record update.
///
/// Collection storage is immutable and belongs to one analysis pass arena.
/// Copying a value shares its collections; updates publish new storage for
/// the changed collection and retain unchanged subtrees.
pub const Value = struct {
    pub const Labels = LabelMap.Unmanaged;
    pub const Fields = std.StringHashMapUnmanaged(Value);
    pub const Patch = core.patch.Trie(Value);

    allocator: std.mem.Allocator,
    labels: *const Labels = &.{},
    targets: BindingTargets = .{},
    path: ReadPath = .{},
    truth: Alternatives = .bottom,
    present: Alternatives = .bottom,
    fields: *const Fields = &.{},
    /// The members of a group value, by position.
    children: []const Value = &.{},
    unknown: bool = false,
    // Null is the absence of evidence, which a join refines; the wildcards
    // `.any` and an empty placement scope are the unknown target.
    /// The document or page whose settings a member access reads or writes.
    owner: ?Owner = null,
    /// The page the placements this value denotes live on.
    page_scope: ?PageScope = null,
    /// The display-tree region of the placements this value denotes.
    placement: ?PlacementScope = null,
    /// Placement and page collections this selection was read from.
    selection_reads: []const Resource = &.{},
    /// The entries of a `Patch<T>` value that may be a patch rather than a
    /// whole record. The other facts describe the whole-record alternative.
    patch: ?Patch = null,

    pub fn init(allocator: std.mem.Allocator) Value {
        return .{ .allocator = allocator };
    }

    pub fn presentValue(allocator: std.mem.Allocator) Value {
        return .{ .allocator = allocator, .present = .yes };
    }

    pub fn boolean(allocator: std.mem.Allocator, truth: Alternatives) Value {
        return .{ .allocator = allocator, .present = .yes, .truth = truth };
    }

    pub fn unknownValue(allocator: std.mem.Allocator) Value {
        var value = init(allocator);
        value.truth = .either;
        value.present = .either;
        value.unknown = true;
        value.path = .{ .unknown_target = true, .items = .either };
        return value;
    }

    pub fn ownerValue(allocator: std.mem.Allocator, owner: Owner) Value {
        var value = presentValue(allocator);
        value.owner = owner;
        if (owner == .page) if (owner.page) |page| {
            value.page_scope = .{ .page = page };
        };
        return value;
    }

    pub fn singleton(allocator: std.mem.Allocator, label: Label) !Value {
        var value = presentValue(allocator);
        var labels: Labels = .empty;
        try labels.put(allocator, label, {});
        value.labels = try value.freeze(labels);
        return value;
    }

    pub fn freeze(self: Value, value: anytype) !*const @TypeOf(value) {
        const stored = try self.allocator.create(@TypeOf(value));
        stored.* = value;
        return stored;
    }

    pub fn isEmpty(self: Value) bool {
        return self.path.eql(.{}) and self.truth == .bottom and self.present == .bottom and self.targets.ids.len == 0 and !self.unknown and
            self.labels.count() == 0 and self.fields.count() == 0 and self.children.len == 0 and self.owner == null and
            self.page_scope == null and self.placement == null and self.selection_reads.len == 0 and self.patch == null;
    }

    pub fn sameSnapshot(self: Value, other: Value) bool {
        return self.path.eql(other.path) and self.truth == other.truth and self.present == other.present and self.targets.eql(other.targets) and
            self.labels == other.labels and self.fields == other.fields and
            self.children.ptr == other.children.ptr and self.children.len == other.children.len and
            self.selection_reads.ptr == other.selection_reads.ptr and self.selection_reads.len == other.selection_reads.len and
            self.unknown == other.unknown and ownerEql(self.owner, other.owner) and optionalEql(PageScope, self.page_scope, other.page_scope) and
            optionalEql(PlacementScope, self.placement, other.placement) and samePatch(self.patch, other.patch);
    }

    pub fn unionWith(self: *Value, other: Value) anyerror!void {
        _ = try self.join(other);
    }

    // Join snapshots without modifying facts retained by another environment.
    // Unchanged joins allocate nothing; only changed collections are copied.
    pub fn join(self: *Value, other: Value) anyerror!bool {
        if (other.isEmpty() or self.sameSnapshot(other)) return false;
        if (self.isEmpty() or (self.path.no_value and !other.path.no_value)) {
            self.* = other;
            return true;
        }
        if (other.path.no_value) return false;
        if (ReadPath.emptyOperand(self.path, other.path)) |empty| {
            var next = if (empty == .left) other else self.*;
            const collection = if (empty == .left) self.* else other;
            next.path.items = next.path.items.join(collection.path.items);
            next.present = next.present.join(collection.present);
            for (collection.selection_reads) |read| _ = try next.addSelectionRead(read);
            const changed = !self.sameSnapshot(next);
            self.* = next;
            return changed;
        }
        var next = self.*;
        next.path = self.path.join(other.path);
        next.targets = try self.targets.merge(other.targets, self.allocator);
        next.truth = self.truth.join(other.truth);
        next.present = self.present.join(other.present);
        next.owner = joinOwners(self.owner, other.owner);
        next.page_scope = joinPageScopes(self.page_scope, other.page_scope);
        next.placement = joinPlacements(self.placement, other.placement);
        var changed = !next.path.eql(self.path) or next.truth != self.truth or next.present != self.present or
            next.targets.ids.len != self.targets.ids.len or !ownerEql(next.owner, self.owner) or
            !optionalEql(PageScope, next.page_scope, self.page_scope) or !optionalEql(PlacementScope, next.placement, self.placement);
        for (other.selection_reads) |read| {
            if (try next.addSelectionRead(read)) changed = true;
        }

        var updated_labels: ?Labels = null;
        if (self.labels != other.labels) {
            var labels = other.labels.keyIterator();
            while (labels.next()) |label| {
                if (self.labels.contains(label.*)) continue;
                if (updated_labels == null) updated_labels = try self.labels.clone(self.allocator);
                try updated_labels.?.put(self.allocator, label.*, {});
            }
        }
        if (updated_labels) |labels| {
            next.labels = try self.freeze(labels);
            changed = true;
        }

        var updated_fields: ?Fields = null;
        var fields = self.fields.iterator();
        while (fields.next()) |field| {
            const incoming = other.fields.get(field.key_ptr.*) orelse if (other.unknown) unknownValue(self.allocator) else continue;
            var value = field.value_ptr.*;
            if (!try value.join(incoming)) continue;
            if (updated_fields == null) updated_fields = try self.fields.clone(self.allocator);
            try updated_fields.?.put(self.allocator, field.key_ptr.*, value);
        }
        var other_fields = other.fields.iterator();
        while (other_fields.next()) |field| {
            if (self.fields.contains(field.key_ptr.*)) continue;
            var value = field.value_ptr.*;
            if (self.unknown) try value.unionWith(unknownValue(self.allocator));
            if (updated_fields == null) updated_fields = try self.fields.clone(self.allocator);
            try updated_fields.?.put(self.allocator, field.key_ptr.*, value);
        }
        if (updated_fields) |updated| {
            next.fields = try self.freeze(updated);
            changed = true;
        }

        var updated_children: ?[]Value = null;
        const child_count = @max(self.children.len, other.children.len);
        for (0..child_count) |index| {
            var value = if (index < self.children.len) self.children[index] else other.children[index];
            const grew = if (index >= self.children.len) blk: {
                if (self.unknown) try value.unionWith(unknownValue(self.allocator));
                break :blk true;
            } else if (index < other.children.len)
                try value.join(other.children[index])
            else if (other.unknown)
                try value.join(unknownValue(self.allocator))
            else
                false;
            if (!grew) continue;
            if (updated_children == null) {
                updated_children = try self.allocator.alloc(Value, child_count);
                @memcpy(updated_children.?[0..self.children.len], self.children);
            }
            updated_children.?[index] = value;
        }
        if (updated_children) |children| {
            next.children = children;
            changed = true;
        }
        if (other.patch) |incoming| {
            if (self.patch) |current| {
                const joined = try PatchOps.joinTries(.{ .arena = self.allocator }, current, incoming);
                if (!patchEql(joined, current)) {
                    next.patch = joined;
                    changed = true;
                }
            } else {
                next.patch = incoming;
                changed = true;
            }
        }
        if (other.unknown and !self.unknown) changed = true;
        next.unknown = self.unknown or other.unknown;
        self.* = next;
        return changed;
    }

    /// An element of this selection. Elements keep the owner, page and
    /// region of their collection, not the collection's selection reads.
    pub fn asElement(self: Value) Value {
        var result = self;
        result.selection_reads = &.{};
        result.path = self.path.element();
        if (result.path.no_value) return .{ .allocator = self.allocator, .path = result.path };
        // The collection exists even before discovery has seen any of its
        // elements. Do not join a fictitious placement into later receivers:
        // it would erase the real registration's identity.
        result.present = .bottom;
        if (!result.isEmpty()) result.present = .yes;
        return result;
    }

    pub fn addSelectionRead(self: *Value, read: Resource) !bool {
        for (self.selection_reads) |existing| if (existing.eql(read)) return false;
        const reads = try self.allocator.alloc(Resource, self.selection_reads.len + 1);
        @memcpy(reads[0..self.selection_reads.len], self.selection_reads);
        reads[self.selection_reads.len] = read;
        self.selection_reads = reads;
        return true;
    }

    pub fn collectFunctions(self: *const Value, out: *LabelMap) anyerror!void {
        var labels = self.labels.keyIterator();
        while (labels.next()) |label| try out.put(label.*, {});
        var fields = self.fields.valueIterator();
        while (fields.next()) |field| try field.collectFunctions(out);
        for (self.children) |*child| try child.collectFunctions(out);
        if (self.patch) |patch| try collectPatchFunctions(patch, out);
    }

    pub fn getField(self: Value, name: []const u8) Value {
        return self.fields.get(name) orelse if (self.unknown) unknownValue(self.allocator) else init(self.allocator);
    }

    pub fn putField(self: *Value, name: []const u8, value: Value) !void {
        // Closed scalar fields carry no facts. An explicit empty field must
        // still refine an unknown record.
        const omit = !self.unknown and value.isEmpty();
        if (self.fields.get(name)) |previous| {
            if (!omit and previous.sameSnapshot(value)) return;
        } else if (omit) return;
        var fields = try self.fields.clone(self.allocator);
        if (omit) {
            _ = fields.remove(name);
        } else {
            try fields.put(self.allocator, name, value);
        }
        self.fields = try self.freeze(fields);
    }

    pub fn updatePath(self: *Value, path: []const ast.RecordPathSegment, value: Value) !void {
        std.debug.assert(path.len != 0);
        if (path.len == 1) return self.putField(path[0].name, value);
        var nested = self.getField(path[0].name);
        try nested.updatePath(path[1..], value);
        try self.putField(path[0].name, nested);
    }
};

fn collectPatchFunctions(patch: Value.Patch, out: *LabelMap) anyerror!void {
    for (patch.entries) |entry| {
        if (entry.set) |*value| try value.collectFunctions(out);
        if (entry.nested) |nested| try collectPatchFunctions(nested, out);
    }
}

fn samePatch(left: ?Value.Patch, right: ?Value.Patch) bool {
    const a = left orelse return right == null;
    const b = right orelse return false;
    return a.entries.ptr == b.entries.ptr and a.entries.len == b.entries.len;
}

/// Whether two patches have the same entries, with set values of the same
/// snapshot. Joins compare their result with this to detect a fixpoint.
fn patchEql(a: Value.Patch, b: Value.Patch) bool {
    if (a.entries.ptr == b.entries.ptr and a.entries.len == b.entries.len) return true;
    if (a.entries.len != b.entries.len) return false;
    for (a.entries, b.entries) |left, right| {
        if (left.index != right.index) return false;
        if (left.set) |value| {
            if (right.set == null or !value.sameSnapshot(right.set.?)) return false;
        } else if (right.set != null) return false;
        if (left.nested) |nested| {
            if (right.nested == null or !patchEql(nested, right.nested.?)) return false;
        } else if (right.nested != null) return false;
    }
    return true;
}

/// The patch algebra over abstract values. Values are immutable and live in
/// the analysis arena, so nothing is copied or dropped. Every value is a
/// possible whole record; a value with `patch` may also be that patch.
pub const PatchDomain = struct {
    pub const Value = domain_value;
    pub const owned = false;

    arena: std.mem.Allocator,

    pub fn allocator(self: PatchDomain) std.mem.Allocator {
        return self.arena;
    }

    pub fn view(_: PatchDomain, value: domain_value) core.patch.View(domain_value) {
        var whole = value;
        whole.patch = null;
        return .{ .whole = whole, .trie = value.patch };
    }

    pub fn copy(_: PatchDomain, value: domain_value) !domain_value {
        return value;
    }

    pub fn drop(_: PatchDomain, _: *domain_value) void {}

    pub fn field(_: PatchDomain, record: domain_value, entry: PatchOps.Entry) domain_value {
        return record.getField(entry.field);
    }

    pub fn putField(_: PatchDomain, record: *domain_value, entry: PatchOps.Entry, value: domain_value) !void {
        try record.putField(entry.field, value);
    }

    pub fn wrap(self: PatchDomain, _: domain_value, trie: domain_value.Patch) !domain_value {
        var value = domain_value.presentValue(self.arena);
        value.patch = trie;
        return value;
    }

    pub fn join(_: PatchDomain, a: domain_value, b: domain_value) !domain_value {
        var result = a;
        try result.unionWith(b);
        return result;
    }
};

const domain_value = Value;
pub const PatchOps = core.patch.Algebra(PatchDomain);

fn functionKeyLessThan(left: core.FunctionKey, right: core.FunctionKey) bool {
    if (left.module_id != right.module_id) return left.module_id < right.module_id;
    if (!std.mem.eql(u8, left.name, right.name)) return std.mem.lessThan(u8, left.name, right.name);
    if (left.declaration_start != right.declaration_start) return optionalIdLessThan(usize, left.declaration_start, right.declaration_start);
    return optionalIdLessThan(u32, left.instance_id, right.instance_id);
}

fn optionalIdLessThan(comptime T: type, left: ?T, right: ?T) bool {
    if (left) |value| return if (right) |other| value < other else false;
    return right != null;
}

fn spanEql(left: ast.Span, right: ast.Span) bool {
    return left.start == right.start and left.end == right.end;
}

fn spanLessThan(left: ast.Span, right: ast.Span) bool {
    if (left.start != right.start) return left.start < right.start;
    return left.end < right.end;
}
