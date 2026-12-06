const std = @import("std");
const ast = @import("ast");
const model = @import("model");

const Node = model.Node;
const Value = model.Value;

pub const ValueSlot = struct {
    value: Value,
    owned: bool = false,

    pub fn deinit(self: *ValueSlot, allocator: std.mem.Allocator) void {
        if (self.owned) self.value.deinit(allocator);
    }
};

pub const ReadAs = enum {
    text,
    number,
};

pub fn ReadResult(comptime as: ReadAs) type {
    return switch (as) {
        .text => []const u8,
        .number => f32,
    };
}

/// The effective value of a field. A page setting the page does not define
/// is the document's, and one the document does not define either is the
/// declared default.
pub fn get(allocator: std.mem.Allocator, state: anytype, node: *const Node, key: []const u8) !?ValueSlot {
    if (model.nodeField(node, key)) |found| return .{ .value = found };
    if (node.kind == .page) if (documentNode(state)) |document| {
        if (model.nodeField(document, key)) |found| return .{ .value = found };
    };
    return defaultValue(allocator, state, node, key);
}

fn documentNode(state: anytype) ?*const Node {
    const State = @typeInfo(@TypeOf(state)).pointer.child;
    if (!@hasField(State, "graph")) return null;
    const id = state.graph.document_id;
    const nodes = state.graph.nodes.items;
    if (id != 0 and id - 1 < nodes.len and nodes[id - 1].id == id) return &nodes[id - 1];
    for (nodes) |*node| if (node.id == id) return node;
    return null;
}

pub fn read(
    allocator: std.mem.Allocator,
    state: anytype,
    node: *const Node,
    key: []const u8,
    path: []const []const u8,
    comptime as: ReadAs,
) ?ReadResult(as) {
    return readSlotPath(allocator, get(allocator, state, node, key), path, as);
}

pub fn readExplicit(
    node: *const Node,
    key: []const u8,
    path: []const []const u8,
    comptime as: ReadAs,
) ?ReadResult(as) {
    const value = model.nodeField(node, key) orelse return null;
    const field = pathValue(value, path) orelse return null;
    return readValue(field, as);
}

pub fn recordFloatProperty(state: anytype, node: *const Node, record_key: []const u8, field_name: []const u8) ?f32 {
    return recordPathFloatProperty(state, node, record_key, &.{field_name});
}

pub fn positiveRecordFloatProperty(state: anytype, node: *const Node, record_key: []const u8, field_name: []const u8) ?f32 {
    return positivePathFloatProperty(state, node, record_key, &.{field_name});
}

pub fn nonNegativeRecordFloatProperty(state: anytype, node: *const Node, record_key: []const u8, field_name: []const u8) ?f32 {
    return nonNegativePathFloatProperty(state, node, record_key, &.{field_name});
}

/// Settings defaults are evaluated once per document, before execution.
fn defaultValue(allocator: std.mem.Allocator, state: anytype, node: *const Node, key: []const u8) !?ValueSlot {
    _ = allocator;
    if (node.kind != .document and node.kind != .page) return null;
    return .{ .value = state.settingsDefault(key) orelse return null };
}

fn readSlotPath(
    allocator: std.mem.Allocator,
    slot_result: anyerror!?ValueSlot,
    path: []const []const u8,
    comptime as: ReadAs,
) ?ReadResult(as) {
    var slot = (slot_result catch return null) orelse return null;
    defer slot.deinit(allocator);
    const field = pathValue(slot.value, path) orelse return null;
    return readValue(field, as);
}

pub fn pathValue(value_to_read: Value, path: []const []const u8) ?Value {
    var current = value_to_read;
    for (path) |field_name| {
        current = switch (current) {
            .record => |record| record.field(field_name) orelse return null,
            else => return null,
        };
    }
    return current;
}

/// The value a `Patch<T>` value gives the field at `path`: what a whole
/// record has there, or what the patch sets on the path or on a prefix of
/// it. Null when the patch leaves the field as its base has it, so a reader
/// takes the base's value: this reads `base with patch` without applying it.
pub fn patchPathValue(patch_value: Value, path: []const []const u8) ?Value {
    return switch (patch_value) {
        .patch => |patch| triePathValue(patch.trie, path),
        else => pathValue(patch_value, path),
    };
}

fn triePathValue(trie: model.patch.Ops.T, path: []const []const u8) ?Value {
    if (path.len == 0) return null;
    for (trie.entries) |entry| {
        if (!std.mem.eql(u8, entry.field, path[0])) continue;
        if (entry.set) |value| return pathValue(value, path[1..]);
        if (entry.nested) |nested| return triePathValue(nested, path[1..]);
        return null;
    }
    return null;
}

pub fn readValue(value_to_read: Value, comptime as: ReadAs) ?ReadResult(as) {
    return switch (as) {
        .text => valueText(value_to_read),
        .number => valueNumber(value_to_read),
    };
}

fn valueText(value_to_read: Value) ?[]const u8 {
    return switch (value_to_read) {
        .string => |text| text,
        .enum_case => |case| case.case_name,
        else => null,
    };
}

fn valueNumber(value_to_read: Value) ?f32 {
    return switch (value_to_read) {
        .number => |number_value| if (std.math.isFinite(number_value)) number_value else null,
        .string => |text| blk: {
            const parsed = std.fmt.parseFloat(f32, text) catch return null;
            break :blk if (std.math.isFinite(parsed)) parsed else null;
        },
        else => null,
    };
}

pub fn recordPathFloatProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?f32 {
    return read(state.allocator, state, node, record_key, path, .number);
}

pub fn positivePathFloatProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?f32 {
    const value = recordPathFloatProperty(state, node, record_key, path) orelse return null;
    return if (value > 0) value else null;
}

pub fn nonNegativePathFloatProperty(state: anytype, node: *const Node, record_key: []const u8, path: []const []const u8) ?f32 {
    const value = recordPathFloatProperty(state, node, record_key, path) orelse return null;
    return if (value >= 0) value else null;
}
