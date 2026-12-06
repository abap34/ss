const std = @import("std");
const ast = @import("ast");
const core = @import("core");

pub fn runtimeKind(value: core.Value) core.ValueTag {
    return std.meta.activeTag(value);
}

/// Whether a runtime value has the representation of a static type. The
/// evaluator uses this only to verify checked invariants in safe builds.
pub fn valueConformsToType(state: anytype, value: core.Value, expected: ast.Type) bool {
    if (expected.kind == .hole or expected.containsUnresolvedName()) return false;
    if (expected.kind == .any) return true;
    if (expected.kind == .optional) {
        if (runtimeKind(value) == .none) return true;
        const child = expected.optional_child orelse return false;
        return valueConformsToType(state, value, child.*);
    }
    if (expected.kind == .enum_type) {
        const expected_name = expected.enum_name orelse return false;
        return switch (value) {
            .enum_case => |case| case.module_id == expected.nominal_module_id and std.mem.eql(u8, case.enum_name, expected_name),
            else => false,
        };
    }
    if (expected.kind == .group) {
        if (value != .group or !ast.Type.accepts(expected, value.group.ty)) return false;
        if (expected.arguments.len == 0) return true;
        if (value.group.children.items.len != expected.arguments.len) return false;
        for (value.group.children.items, expected.arguments) |child, ty| {
            if (!valueConformsToType(state, child, ty)) return false;
        }
        return true;
    }
    if (expected.kind == .scope) return value == .page or value == .document;
    // A Patch<T> value is a whole T or a patch of T.
    if (expected.kind == .patch) {
        const target = expected.patchTarget() orelse return false;
        return switch (value) {
            .patch => |patch| ast.Type.eql(patch.ty, target),
            else => valueConformsToType(state, value, target),
        };
    }
    if (expected.kind == .record) {
        return switch (value) {
            .record => |record| ast.Type.eql(record.ty, expected),
            else => false,
        };
    }
    if (expected.kind == .reference) {
        if (value != .binding_ref or value.binding_ref >= state.scheduled_bindings.items.len or expected.arguments.len != 1) return false;
        return ast.Type.eql(expected.arguments[0], state.scheduled_bindings.items[value.binding_ref].ty orelse return false);
    }
    if (expected.kind == .placed) {
        if (value != .object) return false;
        const node = state.getNode(value.object) orelse return false;
        const placement = node.placement orelse return false;
        return valueConformsToType(state, placement.value, expected.placedInput() orelse return false);
    }
    if (expected.kind == .selection) {
        if (value != .selection) return false;
        const item = expected.selectionItem();
        if (item.kind == .placed) {
            if (value.selection.item_tag != .object) return false;
            for (value.selection.ids.items) |id| {
                if (!valueConformsToType(state, .{ .object = id }, item)) return false;
            }
            return true;
        }
        if (item.arguments.len != 0) return false;
        switch (item.kind) {
            .any => return true,
            .page => if (value.selection.item_tag != .page) return false,
            else => return false,
        }
        return true;
    }
    const expected_kind = expectedRuntimeKind(expected) orelse return false;
    return runtimeKind(value) == expected_kind;
}

fn expectedRuntimeKind(expected: ast.Type) ?core.ValueTag {
    return switch (expected.kind) {
        .none => .none,
        .document => .document,
        .page => .page,
        .placed => .object,
        .reference => .binding_ref,
        .selection => .selection,
        .anchor => .anchor,
        .dimension => .dimension,
        .function => .function,
        .string, .color => .string,
        .enum_type => .enum_case,
        .record => .record,
        .group => .group,
        .path => .path,
        .number => .number,
        .boolean => .boolean,
        .constraints => .constraints,
        .void => .void,
        .optional, .any, .hole, .parameter, .unresolved, .scope, .patch => null,
    };
}
