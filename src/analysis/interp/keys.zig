//! Exact identities of activations: a function value applied in an abstract
//! environment and a dynamic context. Equal keys have equal summaries.
const std = @import("std");
const ast = @import("ast");
const profile = @import("utils").profile;
const domain = @import("domain.zig");
const scheduled_bindings = @import("../scheduled_bindings.zig");
const env_api = @import("../env.zig");

const Value = domain.Value;
const Label = domain.Label;
const Resource = domain.Resource;

pub const Env = env_api.ValueEnv(Value);

/// The dynamic context an activation summary depends on.
pub const Context = struct {
    current_page: ?domain.PageId,
    scope: u8,
    variable_scope: domain.PageScope,
    display: bool,
};

// Sorting storage belongs to one key construction. Nested records retain
// their binding range while children may grow the same buffer.
const Scratch = struct {
    const Binding = struct {
        name: []const u8,
        value: *const Value,

        fn lessThan(_: void, left: Binding, right: Binding) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    };

    bindings: std.ArrayList(Binding) = .empty,
    labels: std.ArrayList(Label) = .empty,
    integers: std.ArrayList(usize) = .empty,

    fn deinit(self: *Scratch, allocator: std.mem.Allocator) void {
        self.bindings.deinit(allocator);
        self.labels.deinit(allocator);
        self.integers.deinit(allocator);
    }
};

// Types and immutable field tables are interned for the analysis pass. Encoded
// lookup keys and sorting buffers use the caller's allocator and are temporary.
pub const Keys = struct {
    allocator: std.mem.Allocator,
    key_allocator: std.mem.Allocator,
    type_keys: std.ArrayList(ast.Type) = .empty,
    field_ids: std.AutoHashMapUnmanaged(*const Value.Fields, usize) = .empty,
    field_encodings: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn free(self: *Keys, key: []const u8) void {
        self.key_allocator.free(key);
    }

    pub fn encode(self: *Keys, label: Label, env: *const Env, context: ?Context) ![]const u8 {
        const measure_start = profile.start();
        defer profile.recordAnalysis(.semantics_call_keys, measure_start);
        var scratch = Scratch{};
        defer scratch.deinit(self.key_allocator);
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.key_allocator);
        try out.append(self.key_allocator, @intFromBool(context != null));
        if (context) |value| {
            try self.appendPage(&out, value.current_page);
            try out.appendSlice(self.key_allocator, &.{ value.scope, @intFromBool(value.display) });
            try self.appendScope(&out, value.variable_scope);
        }
        try self.appendLabel(&out, label);
        try self.appendBindings(&out, &scratch, &env.values.unmanaged);
        try self.appendScheduledBindings(&out, env.scheduled);
        return try out.toOwnedSlice(self.key_allocator);
    }

    fn appendScheduledBindings(self: *Keys, out: *std.ArrayList(u8), scope: ?*const scheduled_bindings.Scope) !void {
        try self.appendInteger(out, if (scope) |bindings| bindings.count() else 0);
        const bindings = scope orelse return;
        const Entry = struct {
            name: []const u8,
            id: u32,

            fn lessThan(_: void, left: @This(), right: @This()) bool {
                return std.mem.lessThan(u8, left.name, right.name);
            }
        };
        const entries = try self.key_allocator.alloc(Entry, bindings.count());
        defer self.key_allocator.free(entries);
        var iterator = bindings.iterator();
        var index: usize = 0;
        while (iterator.next()) |binding| : (index += 1) entries[index] = .{ .name = binding.key_ptr.*, .id = binding.value_ptr.* };
        std.mem.sort(Entry, entries, {}, Entry.lessThan);
        for (entries) |binding| {
            try self.appendBytes(out, binding.name);
            try self.appendInteger(out, binding.id);
        }
    }

    fn appendPage(self: *Keys, out: *std.ArrayList(u8), page: ?domain.PageId) !void {
        try out.append(self.key_allocator, @intFromBool(page != null));
        if (page) |id| try self.appendInteger(out, id);
    }

    fn appendScope(self: *Keys, out: *std.ArrayList(u8), scope: domain.PageScope) !void {
        switch (scope) {
            .any => try out.append(self.key_allocator, 0),
            .document => |id| {
                try out.append(self.key_allocator, 1);
                try self.appendInteger(out, id);
            },
            .page => |id| {
                try out.append(self.key_allocator, 2);
                try self.appendInteger(out, id);
            },
        }
    }

    fn appendBindings(self: *Keys, out: *std.ArrayList(u8), scratch: *Scratch, bindings: *const Value.Fields) anyerror!void {
        const start = scratch.bindings.items.len;
        defer scratch.bindings.shrinkRetainingCapacity(start);
        const count = bindings.count();
        try scratch.bindings.ensureUnusedCapacity(self.key_allocator, count);
        var iterator = bindings.iterator();
        while (iterator.next()) |binding| scratch.bindings.appendAssumeCapacity(.{
            .name = binding.key_ptr.*,
            .value = binding.value_ptr,
        });
        if (count > 1) std.mem.sortUnstable(Scratch.Binding, scratch.bindings.items[start..], {}, Scratch.Binding.lessThan);
        try self.appendInteger(out, count);
        for (0..count) |index| {
            // Recursive calls may reallocate scratch.bindings. Copy this entry
            // and access the next one by index after the call returns.
            const binding = scratch.bindings.items[start + index];
            try self.appendBytes(out, binding.name);
            try self.appendValue(out, scratch, binding.value);
        }
    }

    fn appendFields(self: *Keys, out: *std.ArrayList(u8), scratch: *Scratch, fields: *const Value.Fields) anyerror!void {
        if (fields.count() == 0) return self.appendInteger(out, 0);
        if (self.field_ids.get(fields)) |id| return self.appendInteger(out, id);

        var encoding = std.ArrayList(u8).empty;
        defer encoding.deinit(self.key_allocator);
        try self.appendBindings(&encoding, scratch, fields);
        const id = self.field_encodings.get(encoding.items) orelse blk: {
            const id = self.field_encodings.count() + 1;
            const owned = try self.allocator.dupe(u8, encoding.items);
            try self.field_encodings.put(self.allocator, owned, id);
            break :blk id;
        };
        // Published value fields are immutable. Mutable lexical environments
        // still use appendBindings and are never cached by their address.
        try self.field_ids.put(self.allocator, fields, id);
        try self.appendInteger(out, id);
    }

    // Keys are exact, length-delimited binary encodings, local to this analysis.
    fn appendInteger(self: *Keys, out: *std.ArrayList(u8), value: usize) !void {
        try out.appendSlice(self.key_allocator, std.mem.asBytes(&value));
    }

    fn appendBytes(self: *Keys, out: *std.ArrayList(u8), value: []const u8) !void {
        try self.appendInteger(out, value.len);
        try out.appendSlice(self.key_allocator, value);
    }

    fn typeKey(self: *Keys, ty: ast.Type) !usize {
        // Intern exact types, including defining modules and type arguments.
        for (self.type_keys.items, 0..) |existing, index| {
            if (ast.Type.eql(ty, existing)) return index;
        }
        try self.type_keys.append(self.allocator, ty);
        return self.type_keys.items.len - 1;
    }

    fn appendPlacement(self: *Keys, out: *std.ArrayList(u8), placement: domain.PlacementScope) !void {
        try out.append(self.key_allocator, @intFromBool(placement.call != null));
        if (placement.call) |call| try self.appendInteger(out, @intCast(call));
        try self.appendInteger(out, placement.path.len);
        for (placement.path) |position| try self.appendInteger(out, position);
        try self.appendInteger(out, placement.depth.min);
        try out.append(self.key_allocator, @intFromBool(placement.depth.max != null));
        if (placement.depth.max) |limit| try self.appendInteger(out, limit);
    }

    fn appendOwner(self: *Keys, out: *std.ArrayList(u8), owner: ?domain.Owner) !void {
        const value = owner orelse return out.append(self.key_allocator, 0);
        switch (value) {
            .any => try out.append(self.key_allocator, 1),
            .document => try out.append(self.key_allocator, 2),
            .page => |page| {
                try out.append(self.key_allocator, 3);
                try self.appendPage(out, page);
            },
        }
    }

    fn appendResource(self: *Keys, out: *std.ArrayList(u8), resource: Resource) !void {
        try out.append(self.key_allocator, @backingInt(std.meta.activeTag(resource)));
        switch (resource) {
            .placement_binding => |binding| try self.appendInteger(out, binding.id),
            .variable => |variable| {
                try self.appendScope(out, variable.scope);
                try self.appendBytes(out, variable.name);
            },
            .pages => |scope| try self.appendScope(out, scope),
            .objects => |members| {
                try out.append(self.key_allocator, @intFromBool(members.input_type != null));
                if (members.input_type) |ty| try self.appendInteger(out, try self.typeKey(ty));
                try self.appendPlacement(out, members.placement);
                try self.appendScope(out, members.page_scope);
            },
            .property => |property| {
                try self.appendOwner(out, property.owner);
                try self.appendBytes(out, property.key.displayName() orelse "");
                try self.appendPage(out, property.unless_defined_on);
            },
        }
    }

    fn appendValue(self: *Keys, out: *std.ArrayList(u8), scratch: *Scratch, value: *const Value) anyerror!void {
        const allocator = self.key_allocator;
        try out.appendSlice(self.key_allocator, &.{
            @intFromBool(value.unknown),       @backingInt(value.path.items),
            @intFromBool(value.path.no_value), @intFromBool(value.path.unknown_target),
            @backingInt(value.truth),          @backingInt(value.present),
        });
        try self.appendInteger(out, value.targets.ids.len);
        for (value.targets.ids) |id| try self.appendInteger(out, id);
        try self.appendOwner(out, value.owner);
        try out.append(self.key_allocator, @intFromBool(value.page_scope != null));
        if (value.page_scope) |scope| try self.appendScope(out, scope);
        try out.append(self.key_allocator, @intFromBool(value.placement != null));
        if (value.placement) |placement| try self.appendPlacement(out, placement);
        try self.appendInteger(out, value.selection_reads.len);
        for (value.selection_reads) |read| try self.appendResource(out, read);
        // Sort label sets so insertion order does not change closure identity.
        scratch.labels.clearRetainingCapacity();
        var iterator = value.labels.keyIterator();
        while (iterator.next()) |label| try scratch.labels.append(allocator, label.*);
        if (scratch.labels.items.len > 1) std.mem.sortUnstable(Label, scratch.labels.items, {}, Label.lessThan);
        try self.appendInteger(out, scratch.labels.items.len);
        for (scratch.labels.items) |label| try self.appendLabel(out, label);
        try self.appendFields(out, scratch, value.fields);
        try self.appendInteger(out, value.children.len);
        for (value.children) |*child| try self.appendValue(out, scratch, child);
        try out.append(self.key_allocator, @intFromBool(value.patch != null));
        if (value.patch) |patch| try self.appendPatch(out, scratch, patch);
    }

    // Entries are ordered by declaration, so equal patches encode equally.
    fn appendPatch(self: *Keys, out: *std.ArrayList(u8), scratch: *Scratch, patch: Value.Patch) anyerror!void {
        try self.appendInteger(out, patch.entries.len);
        for (patch.entries) |entry| {
            try self.appendInteger(out, entry.index);
            try out.appendSlice(self.key_allocator, &.{ @intFromBool(entry.set != null), @intFromBool(entry.nested != null) });
            if (entry.set) |*value| try self.appendValue(out, scratch, value);
            if (entry.nested) |nested| try self.appendPatch(out, scratch, nested);
        }
    }

    pub fn appendLabel(self: *Keys, out: *std.ArrayList(u8), label: Label) !void {
        try out.append(self.key_allocator, @backingInt(label));
        switch (label) {
            .function => |key| {
                try self.appendInteger(out, key.module_id);
                try self.appendBytes(out, key.name);
                try out.append(self.key_allocator, @intFromBool(key.declaration_start != null));
                if (key.declaration_start) |start| try self.appendInteger(out, start);
                try out.append(self.key_allocator, @intFromBool(key.instance_id != null));
                if (key.instance_id) |id| try self.appendInteger(out, @intCast(id));
            },
            .lambda => |key| {
                try self.appendInteger(out, key.module_id);
                try self.appendInteger(out, key.span.start);
                try self.appendInteger(out, key.span.end);
                try self.appendInteger(out, key.capture_id);
                try out.append(self.key_allocator, @intFromBool(key.analysis_id != null));
                if (key.analysis_id) |id| try self.appendInteger(out, @intCast(id));
            },
        }
    }
};
