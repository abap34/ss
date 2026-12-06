const std = @import("std");
const ast = @import("ast");

const registry = @import("registry.zig");

pub fn formatPrimitiveSignature(
    allocator: std.mem.Allocator,
    descriptor: registry.PrimitiveDescriptor,
) ![]const u8 {
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    for (descriptor.arg_names, 0..) |_, index| {
        if (index != 0) try params.appendSlice(allocator, ", ");
        const label = try formatPrimitiveParam(allocator, descriptor, index);
        defer allocator.free(label);
        try params.appendSlice(allocator, label);
    }
    if (genericSignature(descriptor.op)) |generic| {
        return std.fmt.allocPrint(allocator, "{s}{s}({s}) -> {s}", .{ descriptor.name, generic.type_parameters, params.items, generic.result });
    }
    const result_label = if (registry.primitiveResultType(descriptor)) |result_type|
        try result_type.formatAlloc(allocator)
    else
        try allocator.dupe(u8, "dependent");
    defer allocator.free(result_label);
    return std.fmt.allocPrint(allocator, "{s}({s}) -> {s}", .{ descriptor.name, params.items, result_label });
}

/// The contract of a primitive whose argument or result types depend on
/// its arguments, in the notation of user function signatures. The
/// registry types such parameters only by their kind.
const GenericSignature = struct {
    type_parameters: []const u8 = "",
    parameters: []const []const u8,
    result: []const u8,
};

fn genericSignature(op: registry.PrimitiveCall) ?GenericSignature {
    return switch (op) {
        .select => .{ .type_parameters = "<T>", .parameters = &.{"scope: Scope | Placed<Any>"}, .result = "Selection<Placed<T>>" },
        .selection => .{ .type_parameters = "<T>", .parameters = &.{"placement: Placed<T>"}, .result = "Selection<Placed<T>>" },
        .foreach => .{ .type_parameters = "<T, U>", .parameters = &.{ "items: Selection<T>", "action: T -> U" }, .result = "Selection<T>" },
        .filter => .{ .type_parameters = "<T>", .parameters = &.{ "items: Selection<T>", "predicate: T -> Bool" }, .result = "Selection<T>" },
        .foreach_indexed => .{ .type_parameters = "<T, U>", .parameters = &.{ "items: Selection<T>", "action: (T, Number) -> U" }, .result = "Selection<T>" },
        .fold => .{ .type_parameters = "<T, A>", .parameters = &.{ "items: Selection<T>", "initial: A", "step: (A, T) -> A" }, .result = "A" },
        .join => .{ .type_parameters = "<T>", .parameters = &.{ "items: Selection<T>", "separator: String", "format: T -> String" }, .result = "String" },
        .first => .{ .type_parameters = "<T>", .parameters = &.{"items: Selection<T>"}, .result = "T" },
        .is_empty => .{ .type_parameters = "<T>", .parameters = &.{"items: Selection<T>"}, .result = "Bool" },
        .count => .{ .type_parameters = "<T>", .parameters = &.{"items: Selection<T>"}, .result = "Number" },
        .group => .{ .parameters = &.{"children..."}, .result = "Group<T1, ...>" },
        .enclose => .{ .parameters = &.{"placements..."}, .result = "Placed<Group<T1, ...>>" },
        .place_on => .{ .type_parameters = "<T>", .parameters = &.{ "page: Page", "value: T" }, .result = "Placed<T>" },
        .constraints => .{ .parameters = &.{"rules: Constraints..."}, .result = "Constraints" },
        .path => .{ .parameters = &.{"commands: PathCommand..."}, .result = "Path" },
        else => null,
    };
}

pub fn formatPrimitiveParam(
    allocator: std.mem.Allocator,
    descriptor: registry.PrimitiveDescriptor,
    index: usize,
) ![]const u8 {
    const name = descriptor.arg_names[index];
    if (genericSignature(descriptor.op)) |generic| return allocator.dupe(u8, generic.parameters[index]);
    if (registry.primitiveArgType(descriptor, index)) |ty| {
        const label = try ty.formatAlloc(allocator);
        defer allocator.free(label);
        return std.fmt.allocPrint(allocator, "{s}: {s}", .{ name, label });
    }
    return allocator.dupe(u8, name);
}

pub fn formatUserSignature(
    allocator: std.mem.Allocator,
    name: []const u8,
    func: ast.FunctionDecl,
) ![]const u8 {
    const result_label = try func.result_type.formatAlloc(allocator);
    defer allocator.free(result_label);

    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    for (func.params.items, 0..) |param, index| {
        if (index != 0) try params.appendSlice(allocator, ", ");
        const label = try formatUserParam(allocator, param);
        defer allocator.free(label);
        try params.appendSlice(allocator, label);
    }
    var type_params = std.ArrayList(u8).empty;
    defer type_params.deinit(allocator);
    if (func.type_params.items.len != 0) {
        try type_params.append(allocator, '<');
        for (func.type_params.items, 0..) |parameter, index| {
            if (index != 0) try type_params.appendSlice(allocator, ", ");
            try type_params.appendSlice(allocator, parameter.name);
        }
        try type_params.append(allocator, '>');
    }
    return std.fmt.allocPrint(allocator, "{s}{s}({s}) -> {s}", .{ name, type_params.items, params.items, result_label });
}

pub fn formatConstSignature(
    allocator: std.mem.Allocator,
    name: []const u8,
    constant_decl: ast.ConstDecl,
) ![]const u8 {
    const result_label = try constant_decl.value_type.formatAlloc(allocator);
    defer allocator.free(result_label);
    return std.fmt.allocPrint(allocator, "const {s}: {s}", .{ name, result_label });
}

pub fn formatUserParam(allocator: std.mem.Allocator, param: ast.ParamDecl) ![]const u8 {
    const label = try param.ty.formatAlloc(allocator);
    defer allocator.free(label);
    if (param.default_value) |default_value| {
        const text = try formatExpr(allocator, default_value.*);
        defer allocator.free(text);
        return std.fmt.allocPrint(allocator, "{s}: {s} = {s}", .{ param.name, label, text });
    }
    return std.fmt.allocPrint(allocator, "{s}: {s}", .{ param.name, label });
}

fn formatExpr(allocator: std.mem.Allocator, expr: ast.Expr) ![]const u8 {
    return switch (expr) {
        .hole => allocator.dupe(u8, "<hole>"),
        .ident => |ident| allocator.dupe(u8, ident.name),
        .string => |literal| std.fmt.allocPrint(allocator, "\"{s}\"", .{literal.text}),
        .color => |text| std.fmt.allocPrint(allocator, "c\"{s}\"", .{text}),
        .number => |value| std.fmt.allocPrint(allocator, "{d}", .{value}),
        .boolean => |value| allocator.dupe(u8, if (value) "true" else "false"),
        .none => allocator.dupe(u8, "none"),
        .enum_case => |case| std.fmt.allocPrint(allocator, "{s}.{s}", .{ case.enum_name, case.case_name }),
        .record => |record| blk: {
            var fields = std.ArrayList(u8).empty;
            defer fields.deinit(allocator);
            for (record.fields.items, 0..) |field, index| {
                if (index != 0) try fields.appendSlice(allocator, ", ");
                const text = try formatExpr(allocator, field.value);
                defer allocator.free(text);
                try fields.appendSlice(allocator, field.name);
                try fields.appendSlice(allocator, " = ");
                try fields.appendSlice(allocator, text);
            }
            const name = try formatAppliedName(allocator, record.type_name, record.type_args.items);
            defer allocator.free(name);
            break :blk std.fmt.allocPrint(allocator, "{s} {{ {s} }}", .{ name, fields.items });
        },
        .record_update => |update| blk: {
            const target = try formatExpr(allocator, update.target.*);
            defer allocator.free(target);
            if (update.operand) |operand| {
                const text = try formatExpr(allocator, operand.*);
                defer allocator.free(text);
                break :blk std.fmt.allocPrint(allocator, "{s} with {s}", .{ target, text });
            }
            const body = try formatPatchBody(allocator, update.fields.items);
            defer allocator.free(body);
            break :blk std.fmt.allocPrint(allocator, "{s} with {s}", .{ target, body });
        },
        .patch => |literal| blk: {
            const body = try formatPatchBody(allocator, literal.fields.items);
            defer allocator.free(body);
            break :blk std.fmt.allocPrint(allocator, "with {s}", .{body});
        },
        .call => |call| blk: {
            const name = try call.callee.displayAlloc(allocator);
            defer allocator.free(name);
            const callee = try formatAppliedName(allocator, name, call.type_args.items);
            defer allocator.free(callee);
            var args = std.ArrayList(u8).empty;
            defer args.deinit(allocator);
            for (call.args.items, 0..) |arg, index| {
                if (index != 0) try args.appendSlice(allocator, ", ");
                if (call.arg_names.get(index)) |argument_name| {
                    try args.appendSlice(allocator, argument_name.name);
                    try args.appendSlice(allocator, " = ");
                }
                const text = try formatExpr(allocator, arg);
                defer allocator.free(text);
                try args.appendSlice(allocator, text);
            }
            break :blk std.fmt.allocPrint(allocator, "{s}({s})", .{ callee, args.items });
        },
        .apply => |apply| blk: {
            const callee = try formatExpr(allocator, apply.callee.*);
            defer allocator.free(callee);
            var args = std.ArrayList(u8).empty;
            defer args.deinit(allocator);
            for (apply.args.items, 0..) |arg, index| {
                if (index != 0) try args.appendSlice(allocator, ", ");
                const text = try formatExpr(allocator, arg);
                defer allocator.free(text);
                try args.appendSlice(allocator, text);
            }
            break :blk std.fmt.allocPrint(allocator, "{s}({s})", .{ callee, args.items });
        },
        .lambda => allocator.dupe(u8, "<lambda>"),
        .member => |member| blk: {
            const target = try formatExpr(allocator, member.target.*);
            defer allocator.free(target);
            break :blk std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ target, if (member.optional) "?." else ".", member.name });
        },
        .binding_ref => |ref| std.fmt.allocPrint(allocator, "&{s}", .{ref.ident.name}),
        .dereference => |ref| blk: {
            const target = try formatExpr(allocator, ref.target.*);
            defer allocator.free(target);
            break :blk std.fmt.allocPrint(allocator, "*({s})", .{target});
        },
        .optional_check => |check| blk: {
            const target = try formatExpr(allocator, check.target.*);
            defer allocator.free(target);
            break :blk std.fmt.allocPrint(allocator, "{s}?", .{target});
        },
        .coalesce => |coalesce| blk: {
            const target = try formatExpr(allocator, coalesce.target.*);
            defer allocator.free(target);
            const fallback = try formatExpr(allocator, coalesce.fallback.*);
            defer allocator.free(fallback);
            break :blk std.fmt.allocPrint(allocator, "{s} ?? {s}", .{ target, fallback });
        },
    };
}

fn formatPatchBody(allocator: std.mem.Allocator, entries: []const ast.RecordUpdateFieldExpr) anyerror![]u8 {
    var fields = std.ArrayList(u8).empty;
    defer fields.deinit(allocator);
    for (entries, 0..) |field, index| {
        if (index != 0) try fields.appendSlice(allocator, ", ");
        for (field.path.items, 0..) |segment, segment_index| {
            if (segment_index != 0) try fields.append(allocator, '.');
            try fields.appendSlice(allocator, segment.name);
        }
        const text = if (field.op == .apply and field.value == .patch)
            try formatPatchBody(allocator, field.value.patch.fields.items)
        else
            try formatExpr(allocator, field.value);
        defer allocator.free(text);
        try fields.appendSlice(allocator, if (field.op == .apply) " with " else " = ");
        try fields.appendSlice(allocator, text);
    }
    return std.fmt.allocPrint(allocator, "{{ {s} }}", .{fields.items});
}

fn formatAppliedName(allocator: std.mem.Allocator, name: []const u8, arguments: []const ast.Type) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, name);
    if (arguments.len != 0) {
        try out.append(allocator, '<');
        for (arguments, 0..) |argument, index| {
            if (index != 0) try out.appendSlice(allocator, ", ");
            try argument.formatInto(allocator, &out);
        }
        try out.append(allocator, '>');
    }
    return out.toOwnedSlice(allocator);
}
