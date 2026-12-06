const std = @import("std");
const core = @import("core");
const ast = @import("ast");
const registry = @import("../language/registry.zig");
const eval_value = @import("value.zig");
const path_eval = @import("path.zig");
const utils_color = @import("utils").color;

pub fn evalCall(ctx: anytype, call: ast.CallExpr, descriptor: registry.PrimitiveDescriptor) anyerror!core.Value {
    return switch (descriptor.op) {
        .define_theme => ctx.defineScopeSetting(call, descriptor.effects.defines_scope_setting.?),
        .pagectx => ctx.currentPageValue(),
        .docctx => ctx.currentDocumentValue(),
        .select => try ctx.runSelectCall(call),
        .selection => blk: {
            var placement = try ctx.evalExprValue(call.args.items[0]);
            defer placement.deinit(ctx.state.allocator);
            break :blk try ctx.state.select(ctx.state.allocator, placement, core.Query.selfPlacement());
        },
        .previous_page => blk: {
            var page = try ctx.evalExprValue(call.args.items[0]);
            defer page.deinit(ctx.state.allocator);
            break :blk try ctx.state.select(ctx.state.allocator, page, core.Query.previousPage());
        },
        .pages => try ctx.state.select(ctx.state.allocator, ctx.currentDocumentValue(), core.Query.documentPages()),
        .draw_when => try ctx.runDrawingCall(call),
        .anchor => blk: {
            const node_id = try ctx.evalObjectArg(call, 0);
            const anchor_name = try ctx.evalStringArg(call, 1);
            break :blk try ctx.anchorValueForObject(node_id, anchor_name);
        },
        .page_anchor => blk: {
            var page_value = try ctx.evalExprValue(call.args.items[0]);
            defer page_value.deinit(ctx.state.allocator);
            const page_id = switch (page_value) {
                .page => |id| id,
                else => return error.ExpectedPage,
            };
            const anchor_name = try ctx.evalStringArg(call, 1);
            break :blk try ctx.pageAnchorValue(page_id, anchor_name);
        },
        .min => blk: {
            const left = try ctx.evalNumberArg(call, 0);
            const right = try ctx.evalNumberArg(call, 1);
            break :blk .{ .number = if (left < right) left else right };
        },
        .max => blk: {
            const left = try ctx.evalNumberArg(call, 0);
            const right = try ctx.evalNumberArg(call, 1);
            break :blk .{ .number = if (left > right) left else right };
        },
        .str => blk: {
            const value = try ctx.evalNumberArg(call, 0);
            break :blk .{ .string = try ctx.ownString(try std.fmt.allocPrint(ctx.state.allocator, "{d}", .{value})) };
        },
        .replace => blk: {
            const text = try ctx.evalStringArg(call, 0);
            const old = try ctx.evalStringArg(call, 1);
            const new = try ctx.evalStringArg(call, 2);
            break :blk .{ .string = try ctx.ownString(try replaceAll(ctx.state.allocator, text, old, new)) };
        },
        .str_contains => blk: {
            const text = try ctx.evalStringArg(call, 0);
            const needle = try ctx.evalStringArg(call, 1);
            break :blk .{ .boolean = std.mem.indexOf(u8, text, needle) != null };
        },
        .str_before => blk: {
            const text = try ctx.evalStringArg(call, 0);
            const needle = try ctx.evalStringArg(call, 1);
            const match_start = std.mem.indexOf(u8, text, needle) orelse text.len;
            break :blk .{ .string = try ctx.ownString(try ctx.state.allocator.dupe(u8, text[0..match_start])) };
        },
        .str_after => blk: {
            const text = try ctx.evalStringArg(call, 0);
            const needle = try ctx.evalStringArg(call, 1);
            const match_start = std.mem.indexOf(u8, text, needle) orelse text.len;
            const after_start = if (match_start < text.len) match_start + needle.len else text.len;
            break :blk .{ .string = try ctx.ownString(try ctx.state.allocator.dupe(u8, text[after_start..])) };
        },
        .readlines => blk: {
            const path = try ctx.evalStringArg(call, 0);
            break :blk .{ .string = try ctx.readlines(path) };
        },
        .asset_path => blk: {
            const path = try ctx.evalStringArg(call, 0);
            break :blk .{ .string = try ctx.assetPath(path) };
        },
        .foreach => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            errdefer target.deinit(ctx.state.allocator);
            const callback = try evalFunctionArg(ctx, call, 1);
            var extras = try evalExtraArgs(ctx, call, 2);
            defer extras.deinit(ctx.state.allocator);
            defer deinitValues(ctx.state.allocator, extras.items);
            const selection = switch (target) {
                .selection => |sel| sel,
                else => return error.ExpectedSelection,
            };
            var snapshot = try selection.clone(ctx.state.allocator);
            defer snapshot.deinit(ctx.state.allocator);
            for (snapshot.ids.items) |id| {
                var args = std.ArrayList(core.Value).empty;
                defer args.deinit(ctx.state.allocator);
                try args.append(ctx.state.allocator, itemValue(snapshot.item_tag, id));
                try args.appendSlice(ctx.state.allocator, extras.items);
                var result = try ctx.invokeCallback(callback, args.items);
                defer result.deinit(ctx.state.allocator);
            }
            break :blk target;
        },
        .selection_filter => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            errdefer target.deinit(ctx.state.allocator);
            const predicate = try evalFunctionArg(ctx, call, 1);
            if (target != .selection) return error.ExpectedSelection;
            // Expression evaluation owns this snapshot; compacting it cannot
            // change the caller's selection or the callback's captured values.
            var kept: usize = 0;
            for (target.selection.ids.items) |id| {
                var keep = try ctx.invokeCallback(predicate, &.{itemValue(target.selection.item_tag, id)});
                defer keep.deinit(ctx.state.allocator);
                if (try eval_value.boolean(keep)) {
                    target.selection.ids.items[kept] = id;
                    kept += 1;
                }
            }
            target.selection.ids.items.len = kept;
            break :blk target;
        },
        .foreach_enumerate => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            errdefer target.deinit(ctx.state.allocator);
            const callback = try evalFunctionArg(ctx, call, 1);
            var extras = try evalExtraArgs(ctx, call, 2);
            defer extras.deinit(ctx.state.allocator);
            defer deinitValues(ctx.state.allocator, extras.items);
            const selection = switch (target) {
                .selection => |sel| sel,
                else => return error.ExpectedSelection,
            };
            var snapshot = try selection.clone(ctx.state.allocator);
            defer snapshot.deinit(ctx.state.allocator);
            for (snapshot.ids.items, 0..) |id, index| {
                var args = std.ArrayList(core.Value).empty;
                defer args.deinit(ctx.state.allocator);
                try args.append(ctx.state.allocator, itemValue(snapshot.item_tag, id));
                try args.append(ctx.state.allocator, .{ .number = @floatFromInt(index + 1) });
                try args.appendSlice(ctx.state.allocator, extras.items);
                var result = try ctx.invokeCallback(callback, args.items);
                defer result.deinit(ctx.state.allocator);
            }
            break :blk target;
        },
        .fold => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            defer target.deinit(ctx.state.allocator);
            var accumulator = try ctx.evalExprValue(call.args.items[1]);
            errdefer accumulator.deinit(ctx.state.allocator);
            const callback = try evalFunctionArg(ctx, call, 2);
            var extras = try evalExtraArgs(ctx, call, 3);
            defer extras.deinit(ctx.state.allocator);
            defer deinitValues(ctx.state.allocator, extras.items);
            const selection = switch (target) {
                .selection => |sel| sel,
                else => return error.ExpectedSelection,
            };
            var snapshot = try selection.clone(ctx.state.allocator);
            defer snapshot.deinit(ctx.state.allocator);
            for (snapshot.ids.items) |id| {
                var args = std.ArrayList(core.Value).empty;
                defer args.deinit(ctx.state.allocator);
                try args.append(ctx.state.allocator, accumulator);
                try args.append(ctx.state.allocator, itemValue(snapshot.item_tag, id));
                try args.appendSlice(ctx.state.allocator, extras.items);
                const result = try ctx.invokeCallback(callback, args.items);
                accumulator.deinit(ctx.state.allocator);
                accumulator = result;
            }
            break :blk accumulator;
        },
        .join => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            defer target.deinit(ctx.state.allocator);
            const separator = try ctx.evalStringArg(call, 1);
            const callback = try evalFunctionArg(ctx, call, 2);
            var extras = try evalExtraArgs(ctx, call, 3);
            defer extras.deinit(ctx.state.allocator);
            defer deinitValues(ctx.state.allocator, extras.items);
            const selection = switch (target) {
                .selection => |sel| sel,
                else => return error.ExpectedSelection,
            };
            var snapshot = try selection.clone(ctx.state.allocator);
            defer snapshot.deinit(ctx.state.allocator);
            var out = std.ArrayList(u8).empty;
            defer out.deinit(ctx.state.allocator);
            var provenance = std.ArrayList(core.ContentProvenance).empty;
            defer deinitContentProvenance(ctx.state.allocator, &provenance);
            for (snapshot.ids.items, 0..) |id, index| {
                var args = std.ArrayList(core.Value).empty;
                defer args.deinit(ctx.state.allocator);
                try args.append(ctx.state.allocator, itemValue(snapshot.item_tag, id));
                try args.appendSlice(ctx.state.allocator, extras.items);
                var result = try ctx.invokeCallback(callback, args.items);
                defer result.deinit(ctx.state.allocator);
                const text = switch (result) {
                    .string => |value| value,
                    else => return error.ExpectedStringArgument,
                };
                if (index > 0) {
                    try appendContentProvenance(ctx.state.allocator, &provenance, ctx.state.stringProvenance(separator), out.items.len);
                    try out.appendSlice(ctx.state.allocator, separator);
                }
                try appendContentProvenance(ctx.state.allocator, &provenance, ctx.state.stringProvenance(text), out.items.len);
                try out.appendSlice(ctx.state.allocator, text);
            }
            break :blk .{ .string = try ctx.ownStringWithProvenance(try out.toOwnedSlice(ctx.state.allocator), provenance.items) };
        },
        .first => blk: {
            var selection = try ctx.evalExprValue(call.args.items[0]);
            defer selection.deinit(ctx.state.allocator);
            break :blk switch (selection) {
                .selection => |sel| switch (sel.item_tag) {
                    .object => .{ .object = sel.first() orelse return error.EmptySelection },
                    .page => .{ .page = sel.first() orelse return error.EmptySelection },
                },
                else => return error.ExpectedSelection,
            };
        },
        .page_index => blk: {
            const page_id = try evalPageArg(ctx, call, 0);
            break :blk .{ .number = @floatFromInt(ctx.pageIndex(page_id)) };
        },
        .page_count => blk: {
            _ = try evalDocumentArg(ctx, call, 0);
            break :blk .{ .number = @floatFromInt(ctx.pageCount()) };
        },
        .selection_empty, .selection_count => blk: {
            var target = try ctx.evalExprValue(call.args.items[0]);
            defer target.deinit(ctx.state.allocator);
            const selection = switch (target) {
                .selection => |sel| sel,
                else => return error.ExpectedSelection,
            };
            break :blk switch (descriptor.op) {
                .selection_empty => .{ .boolean = selection.ids.items.len == 0 },
                .selection_count => .{ .number = @floatFromInt(selection.ids.items.len) },
                else => unreachable,
            };
        },
        .group, .group_placed => blk: {
            var values = std.ArrayList(core.Value).empty;
            defer {
                for (values.items) |*value| value.deinit(ctx.state.allocator);
                values.deinit(ctx.state.allocator);
            }
            try values.ensureTotalCapacity(ctx.state.allocator, call.args.items.len);
            for (call.args.items) |arg| values.appendAssumeCapacity(try ctx.evalExprValue(arg));
            const child_count = values.items.len - @intFromBool(call.callee.composition != null);
            const children = values.items[0..child_count];
            const gap = if (call.callee.composition != null) try eval_value.number(values.items[child_count]) else 32;
            if (!std.math.isFinite(gap) or gap < 0) return error.InvalidGroupSplit;
            const placed = descriptor.op == .group_placed or (call.callee.composition != null and children.len > 0 and children[0] == .object);
            if (placed) {
                var ids = std.ArrayList(core.NodeId).empty;
                defer ids.deinit(ctx.state.allocator);
                for (children) |value| switch (value) {
                    .object => |id| try ids.append(ctx.state.allocator, id),
                    .selection => |selection| {
                        if (children.len != 1 or selection.item_tag != .object) return error.InvalidGroupInput;
                        try ids.appendSlice(ctx.state.allocator, selection.ids.items);
                    },
                    else => return error.InvalidGroupInput,
                };
                break :blk .{ .object = try ctx.adoptGroup(ids.items, call.callee.composition orelse .overlay, gap) };
            }
            var result = core.GroupValue{ .ty = .{ .kind = .group }, .composition = call.callee.composition orelse .overlay, .gap = gap };
            errdefer result.deinit(ctx.state.allocator);
            try result.children.ensureTotalCapacity(ctx.state.allocator, children.len);
            const types = try ctx.state.allocator.alloc(ast.Type, children.len);
            defer ctx.state.allocator.free(types);
            for (children, types) |child, *ty| {
                result.children.appendAssumeCapacity(try child.clone(ctx.state.allocator));
                ty.* = child.presentationType() orelse return error.InvalidType;
            }
            result.ty = try result.ty.withArguments(ctx.state.allocator, types);
            break :blk .{ .group = result };
        },
        .new_page => blk: {
            _ = try evalDocumentArg(ctx, call, 0);
            const title = try ctx.evalStringArg(call, 1);
            break :blk .{ .page = try ctx.makePage(title) };
        },
        .place_on => blk: {
            const page_id = try evalPageArg(ctx, call, 0);
            var value = try ctx.evalExprValue(call.args.items[1]);
            defer value.deinit(ctx.state.allocator);
            if (value != .record and value != .group) return error.InvalidType;
            break :blk .{ .object = try ctx.registerPlacement(page_id, value, call.callee.call_id) };
        },
        .constraints => blk: {
            var bundle = core.ConstraintSet.init();
            errdefer bundle.deinit(ctx.state.allocator);
            for (call.args.items) |arg_expr| {
                var value = try ctx.evalExprValue(arg_expr);
                defer value.deinit(ctx.state.allocator);
                switch (value) {
                    .constraints => |constraints| {
                        for (constraints.items.items) |constraint| {
                            try bundle.items.append(ctx.state.allocator, constraint);
                        }
                    },
                    else => return error.ExpectedConstraintSet,
                }
            }
            break :blk .{ .constraints = bundle };
        },
        .report_error => blk: {
            const message = try ctx.evalStringArg(call, 0);
            try ctx.emitDiagnosticReport(.@"error", message);
            break :blk .{ .string = message };
        },
        .report_warning => blk: {
            const message = try ctx.evalStringArg(call, 0);
            try ctx.emitDiagnosticReport(.warning, message);
            break :blk .{ .string = message };
        },
        .path => blk: {
            var values = std.ArrayList(core.Value).empty;
            defer values.deinit(ctx.state.allocator);
            defer deinitValues(ctx.state.allocator, values.items);
            for (call.args.items) |arg| try values.append(ctx.state.allocator, try ctx.evalExprValue(arg));
            for (values.items, 0..) |value, index| try ctx.assertArgumentConforms(descriptor, index, value);
            break :blk .{ .path = try path_eval.build(ctx.state.allocator, values.items) };
        },
    };
}

const operators = ast.types.operators;

/// Evaluates an operator call with the overload the checker selected. The
/// operand representations follow from that overload.
pub fn evalOperator(ctx: anytype, call: ast.CallExpr, implementation: operators.Implementation) anyerror!core.Value {
    const allocator = ctx.state.allocator;
    switch (implementation) {
        .number_neg => return .{ .number = -(try ctx.evalNumberArg(call, 0)) },
        .boolean_not => {
            var operand = try ctx.evalExprValue(call.args.items[0]);
            defer operand.deinit(allocator);
            return .{ .boolean = !operand.boolean };
        },
        // The right operand runs only when the left one does not decide.
        .boolean_and, .boolean_or => {
            var left = try ctx.evalExprValue(call.args.items[0]);
            defer left.deinit(allocator);
            if (left.boolean == (implementation == .boolean_or)) return .{ .boolean = left.boolean };
            var right = try ctx.evalExprValue(call.args.items[1]);
            defer right.deinit(allocator);
            return .{ .boolean = right.boolean };
        },
        else => {},
    }
    var left = try ctx.evalExprValue(call.args.items[0]);
    defer left.deinit(allocator);
    var right = try ctx.evalExprValue(call.args.items[1]);
    defer right.deinit(allocator);
    return switch (implementation) {
        .number_neg, .boolean_not, .boolean_and, .boolean_or => unreachable,
        .number_add => .{ .number = try ctx.finite(call, left.number + right.number) },
        .number_sub => .{ .number = try ctx.finite(call, left.number - right.number) },
        .number_mul => .{ .number = try ctx.finite(call, left.number * right.number) },
        .number_div => .{ .number = try ctx.finite(call, left.number / try nonzeroDivisor(ctx, call, right.number)) },
        .equal => .{ .boolean = sameValue(left, right) },
        .not_equal => .{ .boolean = !sameValue(left, right) },
        .color_equal => .{ .boolean = sameColor(left, right) },
        .color_not_equal => .{ .boolean = !sameColor(left, right) },
        .number_lt => .{ .boolean = left.number < right.number },
        .number_le => .{ .boolean = left.number <= right.number },
        .number_gt => .{ .boolean = left.number > right.number },
        .number_ge => .{ .boolean = left.number >= right.number },
        .string_concat => blk: {
            var provenance = std.ArrayList(core.ContentProvenance).empty;
            defer deinitContentProvenance(allocator, &provenance);
            try appendContentProvenance(allocator, &provenance, ctx.state.stringProvenance(left.string), 0);
            try appendContentProvenance(allocator, &provenance, ctx.state.stringProvenance(right.string), left.string.len);
            break :blk .{ .string = try ctx.ownStringWithProvenance(
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ left.string, right.string }),
                provenance.items,
            ) };
        },
        .anchor_add_number => .{ .anchor = try finiteAnchor(ctx, call, left.anchor.shifted(right.number)) },
        .number_add_anchor => .{ .anchor = try finiteAnchor(ctx, call, right.anchor.shifted(left.number)) },
        .anchor_sub_number => .{ .anchor = try finiteAnchor(ctx, call, left.anchor.shifted(-right.number)) },
        .dimension_add_number => .{ .dimension = try finiteDimension(ctx, call, left.dimension.shifted(right.number)) },
        .number_add_dimension => .{ .dimension = try finiteDimension(ctx, call, right.dimension.shifted(left.number)) },
        .dimension_sub_number => .{ .dimension = try finiteDimension(ctx, call, left.dimension.shifted(-right.number)) },
        .dimension_mul_number => .{ .dimension = try finiteDimension(ctx, call, left.dimension.scaled(right.number)) },
        .number_mul_dimension => .{ .dimension = try finiteDimension(ctx, call, right.dimension.scaled(left.number)) },
        .dimension_div_number => .{ .dimension = try finiteDimension(ctx, call, left.dimension.scaled(1 / try nonzeroDivisor(ctx, call, right.number))) },
        .position_relation, .extent_relation => .{ .constraints = try ctx.relationConstraintSet(left, right) },
        .selection_union, .selection_intersection, .selection_difference => try selectionAlgebra(ctx, implementation, left.selection, right.selection),
    };
}

/// Equality of equatable values. Checking guarantees that both operands
/// are compared at one type, so only the representation is inspected:
/// scalars compare by value, enum cases by name, and pages, documents and
/// placements by identity. `none` equals only `none`.
fn sameValue(left: core.Value, right: core.Value) bool {
    if (left == .none or right == .none) return left == .none and right == .none;
    return switch (left) {
        .number => |value| right == .number and value == right.number,
        .string => |value| right == .string and std.mem.eql(u8, value, right.string),
        .boolean => |value| right == .boolean and value == right.boolean,
        .enum_case => |case| right == .enum_case and std.mem.eql(u8, case.case_name, right.enum_case.case_name),
        .page => |id| right == .page and id == right.page,
        .document => |id| right == .document and id == right.document,
        .object => |id| right == .object and id == right.object,
        else => false,
    };
}

/// Colors are strings of their source spelling; equal colors may be
/// spelled differently, as in `c"#ff0000"` and `c"red"`.
fn sameColor(left: core.Value, right: core.Value) bool {
    if (left == .none or right == .none) return left == .none and right == .none;
    if (left != .string or right != .string) return false;
    const a = utils_color.parse(left.string) orelse return std.mem.eql(u8, left.string, right.string);
    const b = utils_color.parse(right.string) orelse return false;
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

fn nonzeroDivisor(ctx: anytype, call: ast.CallExpr, divisor: f32) !f32 {
    if (divisor != 0) return divisor;
    try ctx.reportAtOperator(call, "DivisionByZero", "division by zero");
    return error.DiagnosticsFailed;
}

fn appendContentProvenance(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(core.ContentProvenance),
    entries: []const core.ContentProvenance,
    offset: usize,
) !void {
    for (entries) |entry| {
        try out.append(allocator, try entry.cloneWithOffset(allocator, offset));
    }
}

fn deinitContentProvenance(allocator: std.mem.Allocator, entries: *std.ArrayList(core.ContentProvenance)) void {
    for (entries.items) |*entry| entry.deinit(allocator);
    entries.deinit(allocator);
}

fn replaceAll(allocator: std.mem.Allocator, text: []const u8, old: []const u8, new: []const u8) ![]u8 {
    if (old.len == 0) return allocator.dupe(u8, text);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (std.mem.indexOf(u8, text[index..], old)) |relative_match| {
        const match_start = index + relative_match;
        try out.appendSlice(allocator, text[index..match_start]);
        try out.appendSlice(allocator, new);
        index = match_start + old.len;
    }
    try out.appendSlice(allocator, text[index..]);
    return try out.toOwnedSlice(allocator);
}

fn itemValue(tag: core.SelectionItemTag, id: core.NodeId) core.Value {
    return switch (tag) {
        .page => .{ .page = id },
        .object => .{ .object = id },
    };
}

fn finiteAnchor(ctx: anytype, call: ast.CallExpr, value: core.AnchorValue) !core.AnchorValue {
    _ = try ctx.finite(call, value.offset());
    return value;
}

fn finiteDimension(ctx: anytype, call: ast.CallExpr, value: core.DimensionValue) !core.DimensionValue {
    _ = try ctx.finite(call, value.scale);
    _ = try ctx.finite(call, value.offset);
    return value;
}

fn evalFunctionArg(ctx: anytype, call: ast.CallExpr, index: usize) !core.FunctionRef {
    var value = try ctx.evalExprValue(call.args.items[index]);
    defer value.deinit(ctx.state.allocator);
    return switch (value) {
        .function => |function| function,
        else => error.InvalidValueTag,
    };
}

fn evalPageArg(ctx: anytype, call: ast.CallExpr, index: usize) !core.NodeId {
    var value = try ctx.evalExprValue(call.args.items[index]);
    defer value.deinit(ctx.state.allocator);
    return switch (value) {
        .page => |id| id,
        else => error.InvalidValueTag,
    };
}

fn evalDocumentArg(ctx: anytype, call: ast.CallExpr, index: usize) !core.NodeId {
    var value = try ctx.evalExprValue(call.args.items[index]);
    defer value.deinit(ctx.state.allocator);
    return switch (value) {
        .document => |id| id,
        else => error.InvalidValueTag,
    };
}

fn selectionAlgebra(ctx: anytype, implementation: operators.Implementation, left: core.Selection, right: core.Selection) !core.Value {
    std.debug.assert(left.item_tag == right.item_tag);
    var result = core.Selection.init(left.item_tag, @tagName(implementation));
    errdefer result.deinit(ctx.state.allocator);
    switch (implementation) {
        .selection_union => {
            for (left.ids.items) |id| try result.appendUnique(ctx.state.allocator, id);
            for (right.ids.items) |id| try result.appendUnique(ctx.state.allocator, id);
        },
        .selection_intersection, .selection_difference => {
            for (left.ids.items) |id| {
                if (right.contains(id) == (implementation == .selection_intersection)) try result.appendUnique(ctx.state.allocator, id);
            }
        },
        else => unreachable,
    }
    try ctx.state.orderSelection(ctx.state.allocator, &result);
    return .{ .selection = result };
}

fn evalExtraArgs(ctx: anytype, call: ast.CallExpr, start_index: usize) !std.ArrayList(core.Value) {
    var values = std.ArrayList(core.Value).empty;
    errdefer {
        deinitValues(ctx.state.allocator, values.items);
        values.deinit(ctx.state.allocator);
    }
    var index = start_index;
    while (index < call.args.items.len) : (index += 1) {
        try values.append(ctx.state.allocator, try ctx.evalExprValue(call.args.items[index]));
    }
    return values;
}

fn deinitValues(allocator: std.mem.Allocator, values: []core.Value) void {
    for (values) |value| {
        var owned = value;
        owned.deinit(allocator);
    }
}
