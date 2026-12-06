// The single table of built-in type names. The parser turns annotations that
// name these types into kernel types; name resolution reserves the names and
// completion offers them. Editor grammars are checked against this table by
// tests/editor/tree-sitter/keywords/spec.mjs.
const std = @import("std");
const ast = @import("ast");

pub const BuiltinType = struct {
    name: []const u8,
    ty: ast.Type,
};

/// Built-in types that an annotation may name. Written type arguments replace
/// the default arguments, as in `Selection<Page>`.
pub const annotations = [_]BuiltinType{
    .{ .name = "Document", .ty = ast.Type.document },
    .{ .name = "Page", .ty = ast.Type.page },
    .{ .name = "Scope", .ty = ast.Type.scope },
    .{ .name = "Group", .ty = .{ .kind = .group } },
    .{ .name = "Ref", .ty = .{ .kind = .reference } },
    .{ .name = "Placed", .ty = .{ .kind = .placed } },
    .{ .name = "Anchor", .ty = ast.Type.anchor },
    .{ .name = "Dimension", .ty = ast.Type.dimension },
    .{ .name = "String", .ty = ast.Type.string },
    .{ .name = "Color", .ty = ast.Type.color },
    .{ .name = "Number", .ty = ast.Type.number },
    .{ .name = "Bool", .ty = ast.Type.boolean },
    .{ .name = "Constraints", .ty = ast.Type.constraints },
    .{ .name = "Path", .ty = ast.Type.path },
    .{ .name = "Void", .ty = .{ .kind = .void } },
    .{ .name = "None", .ty = ast.Type.none },
    .{ .name = "Selection", .ty = ast.Type.selection(.any) },
    .{ .name = "Patch", .ty = .{ .kind = .patch } },
};

/// Built-in names that are reserved but cannot be written as an annotation.
/// `Function` labels a function value whose signature is unknown; an
/// annotation spells the parameter and result types instead.
pub const unannotatable = [_][]const u8{"Function"};

pub fn annotation(name: []const u8) ?ast.Type {
    for (annotations) |builtin| if (std.mem.eql(u8, name, builtin.name)) return builtin.ty;
    return null;
}

/// Whether user declarations and type parameters must not use `name`.
pub fn isReservedName(name: []const u8) bool {
    if (annotation(name) != null) return true;
    for (unannotatable) |reserved| if (std.mem.eql(u8, name, reserved)) return true;
    return false;
}
