//! Display preparation: the step after type checking that turns the
//! placement inputs and adoptions checking recorded into the display plans
//! and adoptions of `state.displays`. Inference only records these facts;
//! nothing registers display plans while types are being inferred.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const infer = @import("infer.zig");
const addReport = @import("diagnostics.zig").addReport;
const typeLabelAlloc = @import("types.zig").typeLabelAlloc;
const SemanticEnv = @import("../language/env.zig").SemanticEnv;

/// Each step describes a separate execution unit, not an eager recursive call.
/// Input types predict the collections produced by expansion before evaluation.
pub const Plan = core.native_display.Plan;

/// Prepare the display plan of every placement input checking recorded in
/// `facts`, then publish the adoptions it recorded. Preparing a generic
/// display checks its instance, which can record further inputs; they are
/// prepared in turn.
pub fn preparePlans(state: *core.DocumentState, sema: *const SemanticEnv, facts: *infer.Context) !void {
    var failed = false;
    var index: usize = 0;
    while (index < facts.placement_inputs.items.len) : (index += 1) {
        try state.checkAnalysisCanceled();
        const placement = facts.placement_inputs.items[index];
        const plan_index = state.displays.find(placement.input) orelse create: {
            const module_sema = sema.forModule(placement.module_id);
            const diagnostic_count = state.diagnostics.entries.items.len;
            var plan = prepare(state.allocator, state, &module_sema, placement.input, placement.origin, facts) catch |err| {
                try @import("check.zig").continueAfterDiagnostic(state, diagnostic_count, err);
                failed = true;
                continue;
            };
            errdefer plan.deinit();
            const plan_index = state.displays.plans.items.len;
            try state.displays.plans.append(state.allocator, plan);
            break :create plan_index;
        };
        if (placement.call) |id| try state.displays.call_targets.put(id, plan_index);
    }
    try publishAdoptions(state, facts);
    if (failed) return error.DiagnosticsFailed;
}

/// The first adoption recorded for a call is the one checking used.
fn publishAdoptions(state: *core.DocumentState, facts: *const infer.Context) !void {
    for (facts.adoptions.items) |adoption| {
        if (state.displays.adoptions.contains(adoption.call)) continue;
        var owned = try adoption.group.clone(state.allocator);
        errdefer owned.deinit(state.allocator);
        try state.displays.adoptions.put(adoption.call, owned);
    }
}

/// The target of one display step for a concrete input type: the group
/// expansion, a native leaf (with its optional finalizing display), or the
/// display function that applies to it.
pub fn prepareTarget(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    input: ast.Type,
    origin: core.SourceOrigin,
    facts: *infer.Context,
) anyerror!core.native_display.Target {
    try state.checkAnalysisCanceled();
    if (input.kind == .group) return .group;
    if (core.native_display.kindForType(state, input)) |kind| {
        core.native_display.validateType(state, input, kind) catch |err| {
            const label = try typeLabelAlloc(allocator, input);
            defer allocator.free(label);
            try addReport(state, origin, .InvalidNativeDisplay, "native display type '{s}' does not satisfy its rendering contract", .{label});
            return err;
        };
        const resolve = if (sema.displayForType(input) != null) blk: {
            const function = try infer.displayFunction(allocator, state, sema, input, origin, facts);
            if (!ast.Type.eql(input, function.decl.result_type)) {
                try addReport(state, origin, .InvalidNativeDisplay, "a native display must return its own input type", .{});
                return error.InvalidNativeDisplay;
            }
            break :blk function.key;
        } else null;
        return .{ .native = .{ .kind = kind, .resolve = resolve } };
    }
    return .{ .function = (try infer.displayFunction(allocator, state, sema, input, origin, facts)).key };
}

pub fn prepare(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: *const SemanticEnv,
    input: ast.Type,
    origin: core.SourceOrigin,
    facts: *infer.Context,
) !Plan {
    var plan = Plan{ .allocator = allocator };
    errdefer plan.deinit();
    const Pending = struct { input: ast.Type, origin: core.SourceOrigin, parent: ?usize };
    var pending = std.ArrayList(Pending).empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, .{ .input = input, .origin = origin, .parent = null });
    while (pending.pop()) |entry| {
        try state.checkAnalysisCanceled();
        const current = entry.input;
        const current_origin = entry.origin;
        const parent = entry.parent;
        if (current.nominalId()) |id| {
            // There are finitely many nominal declarations. Repeated visits to
            // each declaration must strictly decrease a natural-number measure.
            // This admits Wrapper<Wrapper<Text>> -> Wrapper<Text> -> Text while
            // rejecting exact cycles and growing generic display instantiations.
            var ancestor = parent;
            while (ancestor) |index| {
                ancestor = plan.steps.items[index].parent;
                const earlier = plan.steps.items[index].input;
                const earlier_id = earlier.nominalId() orelse continue;
                if (!id.eql(earlier_id)) continue;
                if (typeSize(current) >= typeSize(earlier)) {
                    const from = try earlier.formatAlloc(allocator);
                    defer allocator.free(from);
                    const to = try current.formatAlloc(allocator);
                    defer allocator.free(to);
                    try state.addValidationDiagnostic(.@"error", null, null, current_origin, .{
                        .report = .{
                            .code = .NonTerminatingDisplay,
                            .message = try std.fmt.allocPrint(state.allocator, "display expansion revisits '{s}' after '{s}' without decreasing its type structure", .{ to, from }),
                        },
                    });
                    return error.NonTerminatingDisplay;
                }
                break;
            }
        }
        const target = try prepareTarget(allocator, state, sema, current, current_origin, facts);
        const index = try plan.append(current, target, parent);
        switch (target) {
            .native => {},
            .group => {
                var child = current.arguments.len;
                while (child > 0) {
                    child -= 1;
                    try pending.append(allocator, .{ .input = current.arguments[child], .origin = current_origin, .parent = index });
                }
            },
            .function => |key| {
                const declaration = state.functions.get(key).?;
                try pending.append(allocator, .{
                    .input = declaration.result_type,
                    .origin = state.sourceOrigin(key.module_id, declaration.span),
                    .parent = index,
                });
            },
        }
    }
    return plan;
}

fn typeSize(ty: ast.Type) usize {
    var size: usize = 1;
    for (ty.arguments) |argument| size +|= typeSize(argument);
    if (ty.optional_child) |child| size +|= typeSize(child.*);
    for (ty.fn_params) |parameter| size +|= typeSize(parameter);
    if (ty.fn_result) |result| size +|= typeSize(result.*);
    return size;
}
