const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const query_signature = @import("../language/signature.zig");
const registry = @import("../language/registry.zig");
const json = @import("utils").json;

pub fn writeFunctionsField(allocator: std.mem.Allocator, root: *json.Object, state: *core.DocumentState) !void {
    var functions = try root.arrayField("functions");
    for (registry.primitiveDescriptors()) |descriptor| {
        if (userValueNameExists(state, descriptor.name)) continue;
        try writePrimitiveFunction(allocator, &functions, descriptor);
    }
    const function_keys = try sortedKeys(allocator, &state.functions);
    defer allocator.free(function_keys);
    for (function_keys) |key| {
        const function = state.functions.get(key).?;
        try writeUserFunction(allocator, &functions, state, function.name, function, key.module_id);
    }
    try functions.end();

    var constants = try root.arrayField("constants");
    const constant_keys = try sortedKeys(allocator, &state.constants.declarations);
    defer allocator.free(constant_keys);
    for (constant_keys) |key| {
        const constant = state.constants.declarations.get(key).?;
        try writeUserConst(allocator, &constants, state, constant.name, constant, key.module_id);
    }
    try constants.end();
}

/// The keys of a declaration map ordered by module, name, instance and
/// declaration position, so the output does not depend on the hash map's
/// iteration order.
fn sortedKeys(allocator: std.mem.Allocator, map: anytype) ![]core.FunctionKey {
    const keys = try allocator.alloc(core.FunctionKey, map.count());
    var iterator = map.keyIterator();
    var index: usize = 0;
    while (iterator.next()) |key| : (index += 1) keys[index] = key.*;
    std.mem.sort(core.FunctionKey, keys, {}, functionKeyLessThan);
    return keys;
}

fn functionKeyLessThan(_: void, left: core.FunctionKey, right: core.FunctionKey) bool {
    if (left.module_id != right.module_id) return left.module_id < right.module_id;
    switch (std.mem.order(u8, left.name, right.name)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    const left_instance = if (left.instance_id) |id| @as(u64, id) + 1 else 0;
    const right_instance = if (right.instance_id) |id| @as(u64, id) + 1 else 0;
    if (left_instance != right_instance) return left_instance < right_instance;
    const left_start = if (left.declaration_start) |start| @as(u64, start) + 1 else 0;
    const right_start = if (right.declaration_start) |start| @as(u64, start) + 1 else 0;
    return left_start < right_start;
}

fn userValueNameExists(state: *const core.DocumentState, name: []const u8) bool {
    var iterator = state.functions.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.value_ptr.name, name)) return true;
    }
    var const_iterator = state.constants.declarations.iterator();
    while (const_iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.value_ptr.name, name)) return true;
    }
    return false;
}

fn writePrimitiveFunction(allocator: std.mem.Allocator, functions: *json.Array, descriptor: registry.PrimitiveDescriptor) !void {
    const signature = try query_signature.formatPrimitiveSignature(allocator, descriptor);
    defer allocator.free(signature);

    var item = try functions.objectItem();
    try item.stringField("name", descriptor.name);
    try item.stringField("signature", signature);
    if (registry.primitiveResultType(descriptor)) |result_type| {
        const result_label = try result_type.formatAlloc(allocator);
        defer allocator.free(result_label);
        try item.stringField("result_type", result_label);
    } else {
        try item.stringField("result_type", "dependent");
    }
    try item.stringField("source", "primitive");
    try item.stringField("summary", descriptor.summary);
    var params = try item.arrayField("params");
    for (descriptor.arg_names, 0..) |_, index| {
        const label = try query_signature.formatPrimitiveParam(allocator, descriptor, index);
        defer allocator.free(label);
        try params.stringItem(label);
    }
    try params.end();
    try item.end();
}

fn writeUserFunction(
    allocator: std.mem.Allocator,
    functions: *json.Array,
    state: *core.DocumentState,
    name: []const u8,
    func: ast.FunctionDecl,
    module_id: core.SourceModuleId,
) !void {
    const signature = try query_signature.formatUserSignature(allocator, name, func);
    defer allocator.free(signature);

    var item = try functions.objectItem();
    try item.stringField("name", name);
    try item.stringField("kind", "function");
    try item.stringField("signature", signature);
    const result_label = try func.result_type.formatAlloc(allocator);
    defer allocator.free(result_label);
    try item.stringField("result_type", result_label);
    if (state.moduleById(module_id)) |module| {
        try item.enumTagField("source", module.kind);
        try item.intField("module_id", module.id);
        try item.stringField("module_spec", module.spec);
        try item.optionalStringField("file", module.path);
    } else {
        try item.stringField("source", "unknown");
        try item.intField("module_id", module_id);
        try item.nullField("file");
    }
    try item.stringField("summary", "");
    var params = try item.arrayField("params");
    for (func.params.items) |param| {
        const label = try query_signature.formatUserParam(allocator, param);
        defer allocator.free(label);
        try params.stringItem(label);
    }
    try params.end();
    try item.end();
}

fn writeUserConst(
    allocator: std.mem.Allocator,
    constants: *json.Array,
    state: *core.DocumentState,
    name: []const u8,
    constant_decl: ast.ConstDecl,
    module_id: core.SourceModuleId,
) !void {
    const signature = try query_signature.formatConstSignature(allocator, name, constant_decl);
    defer allocator.free(signature);

    var item = try constants.objectItem();
    try item.stringField("name", name);
    try item.stringField("kind", "constant");
    try item.stringField("signature", signature);
    const result_label = try constant_decl.value_type.formatAlloc(allocator);
    defer allocator.free(result_label);
    try item.stringField("result_type", result_label);
    if (state.moduleById(module_id)) |module| {
        try item.enumTagField("source", module.kind);
        try item.intField("module_id", module.id);
        try item.stringField("module_spec", module.spec);
        try item.optionalStringField("file", module.path);
    } else {
        try item.stringField("source", "unknown");
        try item.intField("module_id", module_id);
        try item.nullField("file");
    }
    try item.stringField("summary", "");
    try item.end();
}
