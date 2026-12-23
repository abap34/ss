const std = @import("std");
const Type = @import("language_type").Type;
const json = @import("utils").json;

/// Serializes semantic type structure, excluding source locations and ownership.
pub fn append(allocator: std.mem.Allocator, out: *std.ArrayList(u8), ty: Type) anyerror!void {
    var object = try json.Object.beginBuffer(allocator, out);
    try write(&object, ty);
    try object.end();
}

/// Writes into an existing JSON object so diagnostics can reuse the type format.
pub fn write(object: *json.Object, ty: Type) anyerror!void {
    if (ty.kind == .parameter or ty.kind == .hole or ty.kind == .unresolved) return error.InvalidValueTag;
    try object.enumTagField("kind", ty.kind);
    if (ty.type_name orelse ty.enum_name) |name| try object.stringField("name", name);
    if (ty.nominal_module_id) |id| try object.intField("module", id);
    if (ty.arguments.len != 0) try writeTypes(object, "arguments", ty.arguments);
    if (ty.optional_child) |child| try writeField(object, "child", child.*);
    if (ty.kind == .function) {
        try writeTypes(object, "parameters", ty.fn_params);
        try writeField(object, "result", (ty.fn_result orelse return error.InvalidValueTag).*);
    }
}

pub fn writeField(object: *json.Object, key: []const u8, ty: Type) !void {
    var field = try object.objectField(key);
    try write(&field, ty);
    try field.end();
}

fn writeTypes(object: *json.Object, key: []const u8, types: []const Type) !void {
    var array = try object.arrayField(key);
    for (types) |ty| {
        var item = try array.objectItem();
        try write(&item, ty);
        try item.end();
    }
    try array.end();
}
