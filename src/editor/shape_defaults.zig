//! The parameters of the std:graphics functions the editor reads and
//! writes, looked up by name in the standard library's declarations rather
//! than restated here: their positions, which calls bind arguments to, and
//! the declared defaults a call takes for what its source leaves out.
const ast = @import("ast");
const core = @import("core");
const std = @import("std");

/// The position of the parameter `name` of the function `key` names.
pub fn parameterIndex(state: *const core.DocumentState, key: core.FunctionKey, name: []const u8) ?usize {
    const declaration = state.functions.getPtr(key) orelse return null;
    for (declaration.params.items, 0..) |parameter, index| {
        if (std.mem.eql(u8, parameter.name, name)) return index;
    }
    return null;
}

/// The declared default of a parameter of the function `key` names.
pub fn parameterDefault(state: *const core.DocumentState, key: core.FunctionKey, parameter: usize) ?*const ast.Expr {
    const declaration = state.functions.getPtr(key) orelse return null;
    if (parameter >= declaration.params.items.len) return null;
    return declaration.params.items[parameter].default_value;
}
