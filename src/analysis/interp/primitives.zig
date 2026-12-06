//! Transfer functions of kernel primitives and operators. Effects declared
//! in the primitive registry are interpreted here, once, for every check.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const registry = @import("../../language/registry.zig");
const limits = @import("../../language/limits.zig");
const control = @import("../flow.zig");
const domain = @import("domain.zig");
const access_api = @import("access.zig");
const interpreter = @import("interpreter.zig");
const transfer = @import("transfer.zig");

const Interpreter = interpreter.Interpreter;
const Fact = interpreter.Fact;
const Env = interpreter.Env;
const Value = domain.Value;
const Resource = access_api.Resource;
const AccessSummary = access_api.AccessSummary;
const PlacementScope = domain.PlacementScope;

pub fn call(self: *Interpreter, expr: ast.CallExpr, descriptor: registry.PrimitiveDescriptor, env: *const Env) anyerror!Fact {
    const effects = descriptor.effects;
    if (self.checking_display and !effects.usableInDisplay()) return self.rejectDisplayWrite();
    if (effects.placement == .defer_drawing) return drawing(self, expr, env);
    if (descriptor.callback != null) return callback(self, expr, descriptor, env);
    const adoption = effects.placement == .adopt or (descriptor.op == .group and isAdoption(self, expr));
    // These effects, and the members of a group value, depend on the facts
    // of particular arguments, which the evaluator computes in order.
    const ordered = adoption or descriptor.op == .group or effects.placement == .register or effects.reads_placements;
    const args = try transfer.arguments(self, expr.args.items, env, if (ordered) .sequential else .unordered);
    var fact = Fact{ .value = undefined, .access = args.access };
    if (effects.requires_current_page) {
        const span = expr.callee.span orelse expr.callee.name_span;
        // The contextual `page` reads the current page under its own name.
        const contextual = expr.callee.resolution == .intrinsic and std.mem.eql(u8, expr.callee.name, registry.contextual_page_name);
        try self.requirePage(self.sourceOrigin(span), if (contextual) registry.contextual_page_name else descriptor.name);
    }
    if (effects.placesObjects() or adoption) try self.recordPlacement();
    fact.value = try value(self, expr, descriptor, args.values);
    if (effects.placement == .register) if (expr.callee.call_id) |id| if (self.state.displays.call_targets.get(id)) |plan| {
        try displayPlacement(self, &fact, id, self.state.displays.plans.items[plan], args.values);
        return fact;
    };
    try applyEffects(self, &fact, effects);
    if (adoption and isAdoption(self, expr)) {
        const ty = self.state.displays.adoptions.get(expr.callee.call_id.?).?;
        try self.addWrite(&fact.access, .{ .objects = .{ .input_type = ty, .placement = .exact(expr.callee.call_id.?, &.{}), .page_scope = self.variable_scope } });
        fact.access.places_objects = true;
        fact.access.writes_layout_input = true;
    }
    if (effects.placement == .register and args.values.len > 1) {
        // A placement without a display plan registers its whole value.
        try self.addWrite(&fact.access, .{ .objects = .{ .page_scope = args.values[0].page_scope orelse .any } });
        fact.access.writes_layout_input = true;
    }
    if (effects.reads_placements) {
        // A selection carries the collections it was read from.
        var reads = std.ArrayList(Resource).empty;
        if (expr.type_args.items.len == 1) {
            try scopedPlacementReads(self, &reads, args.values[0], expr.type_args.items[0], false);
        } else try reads.append(self.allocator, Resource.makeObjects());
        for (reads.items) |read| {
            try self.addSelectionRead(&fact.access, read);
            _ = try fact.value.addSelectionRead(read);
        }
    }
    return fact;
}

/// The resources and flags of a primitive's declared effects that do not
/// depend on argument facts.
fn applyEffects(self: *Interpreter, fact: *Fact, effects: registry.Effects) !void {
    const access = &fact.access;
    if (effects.reads_caller_scope) access.depends_on_caller_scope = true;
    switch (effects.reads_pages) {
        .none => {},
        .order => try self.addRead(access, Resource.makePages(null)),
        .members => {
            // A page selection carries the collection it was read from.
            try self.addSelectionRead(access, Resource.makePages(null));
            _ = try fact.value.addSelectionRead(Resource.makePages(null));
        },
    }
    if (effects.creates_page) try self.addWrite(access, Resource.makePages(null));
    if (effects.defines_scope_setting) |field| {
        const owner: domain.Owner = switch (self.variable_scope) {
            .document => .document,
            .page => |page| .{ .page = page },
            .any => .any,
        };
        try self.addWrite(access, Resource.makeProperty(owner, field));
        if (self.tracksAccess()) try access.defined_settings.define(self.allocator, owner, field, true);
    }
    if (effects.placesObjects()) access.places_objects = true;
    if (effects.writesLayoutInput()) access.writes_layout_input = true;
}

pub fn isAdoption(self: *const Interpreter, expr: ast.CallExpr) bool {
    const id = expr.callee.call_id orelse return false;
    return self.state.displays.adoptions.contains(id);
}

fn documentValue(self: *Interpreter) Value {
    return Value.ownerValue(self.allocator, .document);
}

/// The result of a primitive.
fn value(self: *Interpreter, expr: ast.CallExpr, descriptor: registry.PrimitiveDescriptor, argument_values: []const Value) !Value {
    const allocator = self.allocator;
    const args = argument_values[0 .. argument_values.len - @intFromBool(expr.callee.composition != null)];
    if (descriptor.op == .group_placed or (descriptor.op == .group and isAdoption(self, expr))) return adoptedGroup(self, expr, args);
    switch (descriptor.op) {
        .group => {
            var group = Value.presentValue(allocator);
            group.children = try allocator.dupe(Value, args);
            return group;
        },
        .selection_empty => {
            if (self.discovering() and args[0].path.items == .bottom) return Value.init(allocator);
            return Value.boolean(allocator, args[0].path.membership().negate());
        },
        .docctx => return documentValue(self),
        .pagectx => return Value.ownerValue(allocator, .{ .page = self.current_page }),
        .new_page, .pages, .previous_page => {
            // Pages carry no function facts, but their order and members are
            // not known statically.
            var page = Value.unknownValue(allocator);
            page.owner = .{ .page = null };
            if (descriptor.op != .previous_page) page.present = .yes;
            if (descriptor.op != .pages) page.path = .{};
            return page;
        },
        .select => if (expr.type_args.items.len == 1) {
            const input = expr.type_args.items[0];
            var result = try self.selectedInput(input);
            const membership: domain.Alternatives = if (!result.isEmpty()) .either else if (self.inputs_complete or !self.state.displays.canProduce(input)) .no else .bottom;
            result.path = result.path.selection(membership);
            result.present = .yes;
            result.owner = null;
            if (args.len != 0) {
                result.page_scope = args[0].page_scope;
                // Members are descendants of a placement scope. Otherwise
                // they are the registrations the inputs record.
                if (args[0].placement) |scope| if (scope.call != null) {
                    result.placement = scope.descendants();
                };
            }
            return result;
        },
        .selection => if (args.len == 1) {
            var result = args[0];
            result.path = result.path.selection(.yes);
            if (result.owner == null) result.owner = .any;
            return result;
        },
        else => {},
    }
    switch (descriptor.result_policy) {
        .placement => {
            if (expr.callee.call_id) |id| if (self.state.displays.call_targets.contains(id)) return placementReceiver(self, id, args);
            if (args.len > descriptor.result_arg_index) return args[descriptor.result_arg_index];
        },
        .first_selection_item => if (args.len >= 1) {
            if (self.discovering() and args[0].path.items == .bottom) return Value.init(allocator);
            var element = args[0].asElement();
            if (element.owner == null and !element.path.no_value) element.owner = .any;
            return element;
        },
        .first_arg => if (args.len >= 1) return args[0],
        else => {},
    }
    if (descriptor.result_type) |ty| if (descriptor.result_policy == .declared and !control.needsValueFlow(ty) or ty.kind == .boolean) {
        return .{ .allocator = allocator, .present = control.presence(ty), .truth = if (ty.kind == .boolean) .either else .bottom };
    };
    var result = Value.unknownValue(allocator);
    if (descriptor.result_type) |ty| result.owner = interpreter.ownerForType(ty);
    return result;
}

fn placementReceiver(self: *Interpreter, id: u64, args: []const Value) !Value {
    var receiver = Value.presentValue(self.allocator);
    receiver.placement = .exact(id, &.{});
    receiver.page_scope = args[0].page_scope;
    try receiver.putField("value", args[1]);
    try receiver.putField("page", args[0]);
    try receiver.putField("document", documentValue(self));
    return receiver;
}

fn adoptedGroup(self: *Interpreter, expr: ast.CallExpr, args: []const Value) !Value {
    const allocator = self.allocator;
    var receiver = Value.presentValue(allocator);
    if (expr.callee.call_id) |id| receiver.placement = .exact(id, &.{});
    if (args.len != 0) receiver.page_scope = args[0].page_scope;
    var input = Value.init(allocator);
    const group_type = if (expr.callee.call_id) |id| self.state.displays.adoptions.get(id) else null;
    if (group_type != null and group_type.?.arguments.len == 0) {
        // A dynamic selection does not define a child tuple. Expanding its
        // membership here would recursively embed a group's own collection
        // facts before the execution graph can reject it.
        input.unknown = true;
        const children = try allocator.alloc(Value, args.len);
        for (args, children) |arg, *output| {
            // Retain the original registration, without recursively
            // embedding the selected group's own child or input facts.
            output.* = .{ .allocator = allocator, .placement = arg.placement, .page_scope = arg.page_scope, .unknown = arg.unknown };
        }
        receiver.children = children;
    } else {
        receiver.children = try allocator.dupe(Value, args);
        const children = try allocator.alloc(Value, args.len);
        for (args, children) |arg, *child| child.* = arg.getField("value");
        input.children = children;
    }
    try receiver.putField("value", input);
    if (args.len != 0) try receiver.putField("page", args[0].getField("page"));
    try receiver.putField("document", documentValue(self));
    if (group_type) |ty| try self.rememberInput(ty, receiver);
    return receiver;
}

/// The abstract value of an operator use under the overload the checker selected.
pub fn operatorValue(self: *Interpreter, expr: ast.CallExpr, args: []const Value) !Value {
    const allocator = self.allocator;
    const id = expr.callee.call_id orelse return Value.unknownValue(allocator);
    const implementation = self.state.operator_overloads.get(id) orelse return Value.unknownValue(allocator);
    switch (implementation) {
        .boolean_not => return Value.boolean(allocator, args[0].truth.negate()),
        .equal, .not_equal, .color_equal, .color_not_equal, .number_lt, .number_le, .number_gt, .number_ge => return Value.boolean(allocator, .either),
        .selection_union, .selection_intersection, .selection_difference => {
            if (self.discovering() and (args[0].path.items == .bottom or args[1].path.items == .bottom)) return Value.init(allocator);
            var combined = args[0];
            if (implementation != .selection_difference) try combined.unionWith(args[1]);
            combined.path = combined.path.selection(domain.ReadPath.setMembership(switch (implementation) {
                .selection_union => .sum,
                .selection_intersection => .intersection,
                else => .difference,
            }, args[0].path, args[1].path));
            combined.owner = switch (implementation) {
                .selection_union => domain.joinOwners(args[0].owner, args[1].owner),
                .selection_difference => args[0].owner,
                else => if (args[0].owner) |owner| if (!owner.isUnknown()) owner else args[1].owner else args[1].owner,
            };
            return combined;
        },
        else => return Value.presentValue(allocator),
    }
}

/// A deferred drawing evaluates its predicate in an execution unit of its
/// own, after every placement exists.
fn drawing(self: *Interpreter, expr: ast.CallExpr, env: *const Env) !Fact {
    const args = try transfer.arguments(self, expr.args.items, env, .unordered);
    var fact = Fact{ .value = args.values[0], .access = args.access };
    try self.recordPlacement();
    const condition = try self.invokeValue(args.values[1], &.{});
    fact.access.places_objects = true;
    const origin: core.SourceOrigin = self.state.sourceOrigin(self.sema.module_id, expr.callee.span orelse .{ .start = 0, .end = 0 });
    const access = condition.access;
    if (access.places_objects or access.writes_layout_input or access.writes.items.len != 0 or access.drawings.items.len != 0) {
        fact.access.invalid_drawing_condition = origin;
    }
    if (self.tracksAccess()) if (expr.callee.call_id) |id| try fact.access.addDrawing(id, origin, access);
    return fact;
}

/// Primitives that apply a callback to the members of a selection.
fn callback(self: *Interpreter, expr: ast.CallExpr, descriptor: registry.PrimitiveDescriptor, env: *const Env) !Fact {
    const spec = descriptor.callback.?;
    const args = try transfer.arguments(self, expr.args.items, env, .sequential);
    var fact = Fact{ .value = undefined, .access = args.access };
    if (args.values.len <= spec.function_arg_index) {
        fact.value = Value.unknownValue(self.allocator);
        return fact;
    }
    const items = args.values[0];
    if (self.discovering() and (items.present == .bottom or items.path.items == .bottom)) {
        fact.value = Value.init(self.allocator);
        return fact;
    }
    const is_fold = descriptor.op == .fold;
    var invoked = AccessSummary.init(self.allocator);
    if (items.path.items == .no) {
        fact.value = if (is_fold) args.values[1] else try value(self, expr, descriptor, args.values);
    } else {
        const function = args.values[spec.function_arg_index];
        var element = items.asElement();
        // A member may be any owner of settings unless its collection says.
        if (!is_fold and element.owner == null) element.owner = .any;
        var accumulator = if (is_fold) args.values[1] else Value.init(self.allocator);
        for (0..limits.max_fixpoint_rounds) |_| {
            const callback_args = try self.allocator.alloc(Value, spec.supplied_arg_count + args.values.len - spec.function_arg_index - 1);
            for (callback_args[0..spec.supplied_arg_count], 0..) |*arg, index| {
                arg.* = if (is_fold and index == 0)
                    accumulator
                else if ((is_fold and index == 1) or index == 0)
                    element
                else
                    Value.init(self.allocator);
            }
            @memcpy(callback_args[spec.supplied_arg_count..], args.values[spec.function_arg_index + 1 ..]);
            const returned = try self.invokeValue(function, callback_args);
            try invoked.mergeEffects(returned.access);
            if (descriptor.op == .selection_filter) {
                if (self.discovering() and returned.value.truth == .bottom) {
                    fact.value = Value.init(self.allocator);
                    return fact;
                }
                fact.value = items;
                fact.value.path = items.path.filtered(returned.value.truth);
                break;
            }
            if (!is_fold) {
                fact.value = try value(self, expr, descriptor, args.values);
                break;
            }
            // A callback can capture its parameter facts. Keep that snapshot
            // immutable while growing the next one.
            var next = accumulator;
            if (!try next.join(returned.value)) {
                fact.value = next;
                break;
            }
            accumulator = next;
        } else return self.analysisLimit(null, "cannot establish a finite set of function candidates in a fold accumulator");
    }
    if (!self.tracksAccess()) return fact;
    for (fact.access.selection_reads.items) |selection| {
        for (invoked.writes.items) |write| if (selection.intersects(write)) {
            fact.access.invalid_selection_mutation = true;
            break;
        };
        if (fact.access.invalid_selection_mutation) break;
    }
    // A selection may be empty, or it may invoke the callback repeatedly.
    // Reads in one invocation can precede writes in a later invocation.
    for (invoked.writes.items) |write| try invoked.checkLaterWrite(write, invoked.reads.items);
    invoked.defined_settings.clear();
    try fact.access.appendSequential(invoked);
    return fact;
}

/// Placing a value with a display plan registers its root, then expands
/// each display step in an execution unit of its own. Displays run on the
/// placement's page and must not change anything.
fn displayPlacement(self: *Interpreter, fact: *Fact, call_id: u64, plan: core.native_display.Plan, args: []const Value) !void {
    const allocator = self.allocator;
    const page_scope = args[0].page_scope orelse .any;
    try self.addWrite(&fact.access, .{ .objects = .{ .input_type = plan.steps.items[0].input, .page_scope = page_scope, .placement = .exact(call_id, &.{}) } });
    fact.access.places_objects = true;
    fact.access.writes_layout_input = true;
    const receivers = try allocator.alloc(Value, plan.steps.items.len);
    const steps = try allocator.alloc(AccessSummary, plan.steps.items.len);
    receivers[0] = fact.value;

    const previous_display = self.checking_display;
    const previous_scope = self.scope;
    const previous_frames = self.scope_frames;
    const previous_page = self.current_page;
    const previous_variables = self.variable_scope;
    defer {
        self.checking_display = previous_display;
        self.scope = previous_scope;
        self.scope_frames = previous_frames;
        self.current_page = previous_page;
        self.variable_scope = previous_variables;
    }
    self.checking_display = true;
    self.scope = .page;
    // Display requirements belong to the display, not to the placing caller.
    self.scope_frames = self.effect_frames.items.len;
    self.current_page = if (page_scope == .page) page_scope.page else null;
    self.variable_scope = page_scope;

    for (plan.steps.items, 0..) |step, index| {
        steps[index] = AccessSummary.init(allocator);
        try self.rememberInput(step.input, receivers[index]);
        switch (step.target) {
            .group => {
                const input = receivers[index].getField("value");
                for (step.children.items, 0..) |child_index, position| {
                    const member = if (position < input.children.len) input.children[position] else if (input.unknown) Value.unknownValue(allocator) else Value.init(allocator);
                    receivers[child_index] = try childReceiver(self, receivers[index], member, call_id, plan.steps.items[child_index].path, page_scope);
                }
            },
            .native, .function => {
                const key = if (step.target == .function) step.target.function else step.target.native.resolve orelse continue;
                const function = self.state.functions.get(key).?;
                const output = try self.invokeNamed(.{ .function = key }, key.module_id, function, &.{receivers[index]});
                steps[index] = output.access;
                if (step.target == .native) continue;
                std.debug.assert(step.children.items.len == 1);
                const child_index = step.children.items[0];
                receivers[child_index] = try childReceiver(self, receivers[index], output.value, call_id, plan.steps.items[child_index].path, page_scope);
            },
        }
    }
    if (!self.tracksAccess()) return;
    var definition = AccessSummary.PlacementDefinition{ .call_id = call_id, .steps = .empty, .page_scope = page_scope };
    try definition.steps.appendSlice(allocator, steps);
    try fact.access.addPlacement(definition);
}

fn childReceiver(self: *Interpreter, parent: Value, input: Value, call_id: u64, path: []const usize, page_scope: domain.PageScope) !Value {
    var receiver = Value.presentValue(self.allocator);
    receiver.placement = .exact(call_id, path);
    receiver.page_scope = page_scope;
    try receiver.putField("value", input);
    try receiver.putField("page", parent.getField("page"));
    try receiver.putField("document", parent.getField("document"));
    return receiver;
}

/// The placements a typed selection within `scope` reads. A group adopted
/// from existing placements reads their original registrations.
fn scopedPlacementReads(self: *Interpreter, reads: *std.ArrayList(Resource), scope: Value, input: ?ast.Type, inclusive: bool) !void {
    var visiting = std.AutoHashMap(u64, void).init(self.allocator);
    try scopedPlacementReadsFrom(self, reads, scope, input, inclusive, &visiting);
}

fn scopedPlacementReadsFrom(self: *Interpreter, reads: *std.ArrayList(Resource), scope: Value, input: ?ast.Type, inclusive: bool, visiting: *std.AutoHashMap(u64, void)) anyerror!void {
    if (scope.children.len != 0) {
        for (scope.children) |child| try scopedPlacementReadsFrom(self, reads, child, input, true, visiting);
        return;
    }
    var region = PlacementScope{};
    if (scope.placement) |placement| if (placement.call != null) {
        region = placement;
    };
    if (region.call) |id| if (self.state.displays.adoptions.contains(id)) {
        // Selected groups retain registration references, not recursively
        // embedded trees. Follow those references with a cycle guard.
        if (!visiting.contains(id)) {
            try visiting.put(id, {});
            defer _ = visiting.remove(id);
            for (self.typed_inputs.items) |entry| {
                const registration = entry.receiver.placement orelse continue;
                if (registration.call != id or entry.receiver.children.len == 0) continue;
                try scopedPlacementReadsFrom(self, reads, entry.receiver, input, inclusive, visiting);
                return;
            }
        }
        // Unknown or cyclic origins must conservatively include possible
        // original producers rather than a nonexistent new display tree.
        region = .{};
    };
    if (inclusive) region.depth.max = null else if (region.call != null) region = region.descendants();
    const read = Resource{ .objects = .{ .input_type = input, .page_scope = scope.page_scope orelse .any, .placement = region } };
    for (reads.items) |existing| if (existing.eql(read)) return;
    try reads.append(self.allocator, read);
}
