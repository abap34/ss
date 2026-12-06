const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const name_resolution = @import("name_resolution.zig");

pub const TypeName = struct {
    qualifier: ?[]const u8 = null,
    name: []const u8,
};

pub const BindingKind = enum {
    builtin,
    record,
    enum_type,
};

const builtin_types = @import("builtin_types.zig");
pub const BuiltinType = builtin_types.BuiltinType;

pub fn Binding(comptime Target: type) type {
    return struct {
        kind: BindingKind,
        ty: ast.Type,
        target: ?Target,
    };
}

pub fn Resolution(comptime Target: type) type {
    return union(enum) {
        found: Binding(Target),
        unknown,
        unknown_alias: []const u8,
        ambiguous,
    };
}

pub fn resolveText(
    comptime Target: type,
    resolver: anytype,
    current_module_id: core.SourceModuleId,
    text: []const u8,
) Resolution(Target) {
    return resolve(Target, resolver, current_module_id, parse(text));
}

pub fn resolve(
    comptime Target: type,
    resolver: anytype,
    current_module_id: core.SourceModuleId,
    name: TypeName,
) Resolution(Target) {
    if (name.qualifier == null) {
        if (builtinType(name.name)) |ty| return .{ .found = .{ .kind = .builtin, .ty = ty, .target = null } };
    }
    return switch (name_resolution.resolve(Binding(Target), resolver, current_module_id, .{
        .qualifier = name.qualifier,
        .name = name.name,
    })) {
        .found => |binding| .{ .found = binding },
        .unknown => .unknown,
        .unknown_alias => |alias| .{ .unknown_alias = alias },
        .ambiguous => .ambiguous,
    };
}

pub fn parse(text: []const u8) TypeName {
    const delimiter = std.mem.indexOf(u8, text, "::") orelse return .{ .name = text };
    return .{
        .qualifier = text[0..delimiter],
        .name = text[delimiter + 2 ..],
    };
}

pub fn isBuiltinTypeName(name: []const u8) bool {
    return builtin_types.isReservedName(name);
}

/// Built-in types offered wherever a type annotation is expected.
pub fn builtinTypes() []const BuiltinType {
    return &builtin_types.annotations;
}

fn builtinType(name: []const u8) ?ast.Type {
    return builtin_types.annotation(name);
}
