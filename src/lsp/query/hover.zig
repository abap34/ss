const std = @import("std");
const core = @import("core");
const ast = @import("ast");

const context_query = @import("context.zig");
const import_query = @import("imports.zig");
const resolve_query = @import("resolve.zig");
const types = @import("types.zig");
const fallback = @import("fallback.zig");

pub fn at(
    allocator: std.mem.Allocator,
    snapshot: anytype,
    req: types.SourceRequest,
    opts: types.QueryOptions,
) !?types.HoverInfo {
    const budget = types.QueryBudget.start(opts);
    if (budget.expired()) return fallback.hover(allocator, snapshot, req, opts);
    var context = context_query.Context.initFromSnapshot(allocator, snapshot, req, budget) catch |err| switch (err) {
        error.NoQueryTarget => return if (budget.expired()) fallback.hover(allocator, snapshot, req, opts) else null,
        else => return err,
    };
    defer context.deinit(allocator);
    if (context.expired()) return fallback.hover(allocator, snapshot, req, opts);
    var result = try resolveHover(allocator, snapshot, req, &context, budget);
    if (budget.canceled()) {
        if (result) |*item| item.deinit(allocator);
        return null;
    }
    if (budget.expired()) {
        if (result) |*item| item.deinit(allocator);
        return fallback.hover(allocator, snapshot, req, opts);
    }
    return result;
}

fn resolveHover(allocator: std.mem.Allocator, snapshot: anytype, req: types.SourceRequest, context: *const context_query.Context, budget: types.QueryBudget) !?types.HoverInfo {
    if (try importHoverMarkdown(allocator, snapshot, context, req.path)) |markdown| {
        return .{ .markdown = markdown };
    }

    if (import_query.selectedBindingAt(snapshot, context, req.path)) |selected| {
        inline for (.{ core.DefinitionKind.constant, core.DefinitionKind.function }) |kind| {
            if (resolve_query.exportedValueBinding(budget, snapshot, selected.module_id, selected.name, kind)) |binding| return try bindingHover(allocator, binding, budget);
        }
        if (resolve_query.exportedTypeDefinition(budget, snapshot, selected.module_id, selected.name)) |definition|
            return try typeHover(allocator, definition, selected.name);
        return null;
    }

    if (context.expired()) return null;
    const module = snapshot.moduleForPath(req.path) orelse return null;
    if (context.reference_offset) |offset| {
        const binding = snapshot.placementReferenceAt(module.id, module.offset(offset)) orelse return null;
        if (context.targetKindIs(.placement_page)) return .{ .markdown = try std.fmt.allocPrint(allocator, "```ss\npage {s}\n```", .{context.target}) };
        const ty = binding.ty orelse return null;
        const label = try ty.formatAlloc(allocator);
        defer allocator.free(label);
        return .{ .markdown = try std.fmt.allocPrint(allocator, "```ss\n&{s}: Ref<{s}>\n```", .{ context.target, label }) };
    }
    if (context.typeParameter()) |parameter| return .{
        .markdown = try std.fmt.allocPrint(allocator, "Type parameter `{s}`", .{parameter.name}),
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    if (context.targetKindIs(.patch_keyword)) return patchHover(allocator, scratch.allocator(), budget, snapshot, module.id, context);
    if (try resolve_query.structuredField(scratch.allocator(), budget, snapshot, module.id, context)) |field| return .{
        .markdown = try std.fmt.allocPrint(allocator, "```ss\n({s}: {s})\n```", .{ field.name, field.type_label }),
    };
    const qualifier = context.qualifiedCallableAlias();
    if (context.isValueName()) {
        var callee = ast.CallableName.bare(context.target);
        callee.qualifier = qualifier;
        switch (try resolve_query.selectedValue(budget, snapshot, module.id, module.offset(req.offset), callee)) {
            .local => |variable| return .{ .markdown = try std.fmt.allocPrint(allocator, "```ss\n({s}: {s})\n```", .{ variable.name, variable.type_label }) },
            .constant, .function => |binding| return try bindingHover(allocator, binding, budget),
            .primitive => {
                if (resolve_query.valueBinding(budget, snapshot, module.id, context.target, qualifier, .function)) |binding| return try bindingHover(allocator, binding, budget);
            },
            .operator, .unknown => {},
        }
    } else if (!context.targetKindIs(.enum_name) and !context.targetKindIs(.type_name)) return null;
    if (resolve_query.typeDefinition(budget, snapshot, module.id, context.target, context.qualifiedCallableAlias())) |type_definition| {
        return try typeHover(allocator, type_definition, context.target);
    }
    return null;
}

/// A base-less `with { … }` shows the type it patches and its entries.
fn patchHover(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    budget: types.QueryBudget,
    snapshot: anytype,
    module_id: core.SourceModuleId,
    context: *const context_query.Context,
) !?types.HoverInfo {
    const literal = context.patch orelse return null;
    const ty = (try resolve_query.typeForExpr(scratch, budget, snapshot, module_id, context.semantic_offset, .{ .patch = literal })) orelse return null;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "```ss\n");
    try ty.formatInto(allocator, &out);
    try out.appendSlice(allocator, "\n```");
    for (literal.fields.items) |field| {
        if (budget.expired()) return null;
        const path = try ast.formatRecordPath(scratch, field.path.items);
        try out.print(allocator, "\n- `{s} {s} …`", .{ path, if (field.op == .set) "=" else "with" });
    }
    return .{ .markdown = try out.toOwnedSlice(allocator) };
}

fn typeHover(allocator: std.mem.Allocator, definition: resolve_query.TypeDefinition, name: []const u8) !types.HoverInfo {
    const keyword: []const u8 = if (definition.kind == .enum_type) "enum" else "type";
    return .{ .markdown = try std.fmt.allocPrint(allocator, "```ss\n{s} {s}\n```", .{ keyword, name }) };
}

fn bindingHover(allocator: std.mem.Allocator, binding: resolve_query.ValueBinding, budget: types.QueryBudget) !types.HoverInfo {
    const signature = try std.fmt.allocPrint(allocator, "```ss\n{s}\n```", .{binding.signature});
    errdefer allocator.free(signature);
    if (binding.documentation.len == 0 or budget.expired()) return .{ .markdown = signature };

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, signature);
    try out.append(allocator, '\n');
    // Keep a complete signature while copying potentially large documentation.
    const chunk_bytes = 1024;
    var offset: usize = 0;
    while (offset < binding.documentation.len) {
        if (budget.expired()) return .{ .markdown = signature };
        const end = @min(offset + chunk_bytes, binding.documentation.len);
        try out.appendSlice(allocator, binding.documentation[offset..end]);
        offset = end;
    }
    if (budget.expired()) return .{ .markdown = signature };
    const markdown = try out.toOwnedSlice(allocator);
    allocator.free(signature);
    return .{ .markdown = markdown };
}

fn importHoverMarkdown(
    allocator: std.mem.Allocator,
    snapshot: anytype,
    context: *const context_query.Context,
    request_path: []const u8,
) !?[]u8 {
    const module_id = import_query.moduleIdForContext(snapshot, context, request_path) orelse return null;
    const module = snapshot.moduleById(module_id) orelse return null;
    return try std.fmt.allocPrint(allocator, "```ss\nimport {s}\n```", .{module.spec});
}
