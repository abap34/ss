//! The values a std:graphics shape takes for what its source leaves out,
//! read from the standard library's declarations rather than restated
//! here: the declared defaults of a function's parameters, and the shape
//! style of the default theme, `Theme {}`, which a shape's style patch
//! applies to.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");

/// The declared default of a parameter of the function `key` names.
pub fn parameterDefault(state: *const core.DocumentState, key: core.FunctionKey, parameter: usize) ?*const ast.Expr {
    const declaration = state.functions.getPtr(key) orelse return null;
    if (parameter >= declaration.params.items.len) return null;
    return declaration.params.items[parameter].default_value;
}

/// The module that declares `Theme` and the paint types.
const style_module = "std:internal/style";

/// Record literals nest at most this deep in the theme's field defaults.
const max_default_depth = 16;

/// The expression `Theme {}` gives a field path, such as
/// `shape.stroke.color`: the field a record literal sets, or else the
/// default its type declares, through nested records.
pub fn themeField(state: *const core.DocumentState, path: []const []const u8) ?*const ast.Expr {
    const module = state.moduleByPathOrSpec(style_module) orelse return null;
    return fieldDefault(state, module, "Theme", path, 0);
}

/// The paint of a theme field when it is a color literal.
pub fn themeColor(state: *const core.DocumentState, path: []const []const u8) ?[]const u8 {
    const expr = themeField(state, path) orelse return null;
    return switch (expr.*) {
        .color => |text| text,
        else => null,
    };
}

pub fn themeNumber(state: *const core.DocumentState, path: []const []const u8) ?f64 {
    const expr = themeField(state, path) orelse return null;
    return switch (expr.*) {
        .number => |value| if (std.math.isFinite(value)) value else null,
        else => null,
    };
}

/// The case of an enum-valued theme field, such as `none` for
/// `FillKind.none`.
pub fn themeCase(state: *const core.DocumentState, path: []const []const u8) ?[]const u8 {
    const expr = themeField(state, path) orelse return null;
    return switch (expr.*) {
        .enum_case => |value| value.case_name,
        .member => |value| value.name,
        else => null,
    };
}

fn fieldDefault(
    state: *const core.DocumentState,
    module: *const core.SourceModule,
    type_name: []const u8,
    path: []const []const u8,
    depth: usize,
) ?*const ast.Expr {
    if (path.len == 0 or depth > max_default_depth) return null;
    const declaration = for (module.syntax.types.items) |*item| {
        if (std.mem.eql(u8, item.name, type_name)) break item;
    } else return null;
    const field = for (declaration.fields.items) |*item| {
        if (std.mem.eql(u8, item.name, path[0])) break item;
    } else return null;
    const value = field.default_value orelse return null;
    return exprAt(state, module, value, path[1..], depth + 1);
}

fn exprAt(
    state: *const core.DocumentState,
    module: *const core.SourceModule,
    expr: *const ast.Expr,
    path: []const []const u8,
    depth: usize,
) ?*const ast.Expr {
    if (path.len == 0) return expr;
    const record = switch (expr.*) {
        .record => |*value| value,
        else => return null,
    };
    for (record.fields.items) |*field| {
        if (std.mem.eql(u8, field.name, path[0])) return exprAt(state, module, &field.value, path[1..], depth + 1);
    }
    const type_module = if (record.module_id) |id| state.moduleById(id) orelse return null else module;
    return fieldDefault(state, type_module, record.type_name, path, depth + 1);
}
