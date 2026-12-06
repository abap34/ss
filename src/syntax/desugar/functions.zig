const std = @import("std");
const ast = @import("ast");
const build = @import("build.zig");

/// The trailing parameter of the placing function of a `fn/!` pair.
pub const target_parameter = "target";

pub fn placement(allocator: std.mem.Allocator, func: ast.FunctionDecl) !ast.FunctionDecl {
    const placed_name = try std.fmt.allocPrint(allocator, "{s}!", .{func.name});
    defer allocator.free(placed_name);
    var placed = try func.cloneSignature(allocator, placed_name, func.span);
    errdefer placed.deinit(allocator);
    const reference = try ast.Type.placedOf(allocator, placed.result_type);
    placed.result_type.deinit(allocator);
    placed.result_type = reference;

    var input = ast.CallExpr{ .callee = .{ .name = try allocator.dupe(u8, func.name), .resolution = .function }, .args = .empty };
    errdefer input.deinit(allocator);
    try input.args.ensureTotalCapacity(allocator, func.params.items.len);
    for (func.params.items) |param| input.args.appendAssumeCapacity(.{ .ident = .{ .name = try allocator.dupe(u8, param.name) } });
    try input.type_args.ensureTotalCapacity(allocator, func.type_params.items.len);
    for (func.type_params.items) |parameter| input.type_args.appendAssumeCapacity(ast.Type.unresolvedNameAt(parameter.name, parameter.span));

    // `f!(x̄, target: Page = current page)` places `f(x̄)` on `target`.
    {
        const default_page = try allocator.create(ast.Expr);
        errdefer allocator.destroy(default_page);
        default_page.* = try build.call(allocator, "current_page", &.{}, func.span);
        errdefer default_page.deinit(allocator);
        const target_name = try allocator.dupe(u8, target_parameter);
        errdefer allocator.free(target_name);
        try placed.params.append(allocator, .{ .name = target_name, .ty = ast.Type.page, .default_value = default_page });
    }

    var page: ast.Expr = .{ .ident = .{ .name = try allocator.dupe(u8, target_parameter) } };
    defer page.deinit(allocator);
    var result = try build.call(allocator, "place_on!", &.{ page, .{ .call = input } }, func.span);
    page = .none;
    input = .{ .callee = .{ .name = &.{} }, .args = .empty };
    errdefer result.deinit(allocator);
    try placed.statements.append(allocator, .{ .span = func.span, .kind = .{ .return_expr = result } });
    return placed;
}
