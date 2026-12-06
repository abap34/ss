const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const ast = @import("ast");
const names = @import("../language/names.zig");
const declarations = @import("core").declarations;
const execution = @import("../analysis/execution.zig");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const CaptureIndex = @import("../analysis/captures.zig").Index;

const Statement = ast.Statement;

const eval_expressions = @import("expressions.zig");
const eval_primitive_calls = @import("primitive_calls.zig");
const eval_constraints = @import("constraints.zig");
const eval_properties = @import("properties.zig");
const eval_invocation = @import("invocation.zig");
const evalExpr = eval_expressions.evalExpr;
const validateAssetPath = eval_primitive_calls.validateAssetPath;
const resolveValueBoolean = eval_primitive_calls.resolveValueBoolean;
const registerConstraints = eval_constraints.registerConstraints;
const updateConstraint = eval_constraints.updateConstraint;
const writePropertyPath = eval_properties.writePropertyPath;
const addValueObjectSources = eval_properties.addValueObjectSources;
const invokeFunctionRef = eval_invocation.invokeFunctionRef;
const invokeUserFunctionValues = eval_invocation.invokeUserFunctionValues;

const ExecFlow = union(enum) {
    none,
    returned: core.Value,
};

pub const EvalScope = enum {
    document,
    page,
};

const Closure = struct {
    lambda: ast.LambdaExpr,
    env: Environment,

    fn deinit(self: *Closure) void {
        self.env.deinit();
    }
};

const ClosureStore = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Closure),

    fn init(allocator: std.mem.Allocator) ClosureStore {
        return .{ .allocator = allocator, .items = .empty };
    }

    fn deinit(self: *ClosureStore) void {
        for (self.items.items) |*closure| closure.deinit();
        self.items.deinit(self.allocator);
    }

    pub fn add(self: *ClosureStore, lambda: ast.LambdaExpr, env: *const Environment, names_to_capture: []const []const u8) !usize {
        var captured = try Environment.capture(self.allocator, env, names_to_capture);
        errdefer captured.deinit();
        const id = self.items.items.len;
        try self.items.append(self.allocator, .{ .lambda = lambda, .env = captured });
        return id;
    }

    pub fn get(self: *ClosureStore, id: usize) ?Closure {
        if (id >= self.items.items.len) return null;
        return self.items.items[id];
    }
};

const call_frames = @import("frames.zig");

const PendingDrawing = struct {
    producer: usize,
    key: u64,
    module_id: core.SourceModuleId,
    page_id: core.NodeId,
    scope: EvalScope,
    predicate: core.FunctionRef,
    origin: core.SourceOrigin,
    parent: ?usize,
    nodes: std.ArrayList(core.NodeId) = .empty,
    result: ?bool = null,
};

pub const EvalContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    state: *core.DocumentState,
    functions: *const core.FunctionMap,
    closures: ClosureStore,
    placements_by_binding: []?core.NodeId = &.{},
    module_id: core.SourceModuleId = 0,
    execution_unit: ?usize = null,
    pending_drawings: std.ArrayList(PendingDrawing) = .empty,
    active_drawing: ?usize = null,
    display_inputs: std.ArrayList(std.ArrayList(core.NodeId)) = .empty,
    display_entries: std.AutoHashMap(struct { producer: usize, call_id: u64 }, usize),
    frames: call_frames.Stack,
    declarations: *const declarations.DeclarationIndex,
    captures: *const CaptureIndex,
    graph: *const execution.ExecutionGraph,
    cancellation: ?utils.Cancellation,

    pub fn init(allocator: std.mem.Allocator, state: *core.DocumentState, graph: *const execution.ExecutionGraph, options: ExecuteOptions) !EvalContext {
        var result = EvalContext{
            .allocator = allocator,
            .io = options.io,
            .state = state,
            .functions = &state.functions,
            .closures = ClosureStore.init(allocator),
            .display_entries = .init(allocator),
            .frames = call_frames.Stack.init(allocator, options.max_call_frames),
            .declarations = graph.declarations,
            .captures = &graph.captures,
            .graph = graph,
            .cancellation = options.cancellation,
        };
        errdefer result.deinit();
        result.placements_by_binding = try allocator.alloc(?core.NodeId, state.scheduled_bindings.items.len);
        @memset(result.placements_by_binding, null);
        try checkCancellation(&result);
        try result.display_inputs.resize(allocator, graph.units.items.len);
        @memset(result.display_inputs.items, .empty);
        for (graph.units.items, 0..) |unit, index| {
            if (unit.kind != .display or unit.kind.display.step != 0) continue;
            const display = unit.kind.display;
            try result.display_entries.put(.{ .producer = display.producer, .call_id = display.call_id }, index);
        }
        return result;
    }

    pub fn deinit(self: *EvalContext) void {
        for (self.pending_drawings.items) |*drawing| {
            drawing.nodes.deinit(self.allocator);
        }
        self.pending_drawings.deinit(self.allocator);
        for (self.display_inputs.items) |*inputs| inputs.deinit(self.allocator);
        self.display_inputs.deinit(self.allocator);
        self.allocator.free(self.placements_by_binding);
        self.display_entries.deinit();
        self.frames.deinit();
        self.closures.deinit();
    }

    /// The checked target is selected during analysis. Returned closures remain
    /// valid for this evaluation context, just like ordinary function results.
    pub fn displayValue(self: *EvalContext, id: core.NodeId, target: core.FunctionKey) !core.Value {
        try checkCancellation(self);
        const node = self.state.getNode(id) orelse return error.UnknownNode;
        const placement = node.placement orelse return error.InvalidValueTag;
        const function = self.functions.get(target) orelse return error.UnknownFunction;
        if (!function.isDisplay() or (function.type_params.items.len != 0 and function.instance_id == null)) return error.UnpreparedDisplay;
        const page_id = placement.page_id;
        const origin = node.origin orelse self.state.sourceOrigin(target.module_id, function.span);
        return invokeUserFunctionValues(self, page_id, .page, target.module_id, function, origin, &.{.{ .object = id }}, null);
    }

    /// Executes one prepared display unit. The returned child is registered but
    /// not expanded here: its own reads and producers determine when it can run.
    pub fn expandDisplay(self: *EvalContext, id: core.NodeId, target: core.FunctionKey) !core.NodeId {
        try checkCancellation(self);
        const node = self.state.getNode(id) orelse return error.UnknownNode;
        const placement = if (node.placement) |*value| value else return error.InvalidValueTag;
        switch (placement.display) {
            .pending => {},
            .running => return error.DisplayExpansionCycle,
            .native, .group => return error.DisplayTargetMismatch,
            .expanded => |result| {
                if (!result.target.eql(target)) return error.DisplayTargetMismatch;
                return result.child;
            },
        }
        const origin = node.origin;
        placement.display = .running;
        // Evaluation and child registration can grow the node store. Never
        // retain a node pointer across either operation.
        errdefer self.state.getNode(id).?.placement.?.display = .pending;
        var output = try self.displayValue(id, target);
        defer output.deinit(self.state.allocator);
        try checkCancellation(self);
        const child = try self.state.registerPlacement(id, output, origin);
        const parent = self.state.getNode(id).?;
        parent.placement.?.display = .{ .expanded = .{ .target = target, .child = child } };
        return child;
    }

    pub fn expandDisplayTarget(self: *EvalContext, id: core.NodeId, target: core.native_display.Target) ![]const core.NodeId {
        switch (target) {
            .group => {
                try checkCancellation(self);
                const node = self.state.getNode(id) orelse return error.UnknownNode;
                const placement = node.placement orelse return error.InvalidValueTag;
                if (placement.value != .group) return error.InvalidValueTag;
                switch (placement.display) {
                    .pending => {},
                    .group => return self.state.childrenOf(id) orelse &.{},
                    else => return error.DisplayTargetMismatch,
                }
                const children = try self.state.registerPlacementChildren(id, placement.value.group.children.items, node.origin);
                const parent = self.state.getNode(id).?;
                parent.placement.?.display = .group;
                return children;
            },
            .function => |function| {
                _ = try self.expandDisplay(id, function);
                return self.state.childrenOf(id) orelse return error.InvalidDisplayPlan;
            },
            .native => |native| {
                try checkCancellation(self);
                const kind = native.kind;
                const initial_node = self.state.getNode(id) orelse return error.UnknownNode;
                const initial = initial_node.placement orelse return error.InvalidValueTag;
                if (initial.value != .record or core.native_display.kindForType(self.state, initial.value.record.ty) != kind) return error.InvalidNativeDisplay;
                switch (initial.display) {
                    .pending => {},
                    .native => |existing| {
                        if (existing != kind) return error.DisplayTargetMismatch;
                        return &.{};
                    },
                    .running => return error.DisplayExpansionCycle,
                    .expanded, .group => return error.DisplayTargetMismatch,
                }
                var resolved: ?core.Value = if (native.resolve) |key| try self.displayValue(id, key) else null;
                errdefer if (resolved) |*value| value.deinit(self.allocator);
                const node = self.state.getNode(id).?;
                const placement = &node.placement.?;
                const output = resolved orelse placement.value;
                core.native_display.validateValue(self.state, output, kind) catch |err| switch (err) {
                    error.InvalidFontAwesomeIcon => {
                        const source = output.record.field("source").?.record.field("source").?.string;
                        const origin = core.ContentProvenance.originForSpan(self.state.stringProvenance(source), 0, source.len) orelse node.origin;
                        try self.state.addValidationDiagnostic(.@"error", placement.page_id, id, origin, .{
                            .report = .{
                                .code = .InvalidFontAwesomeIcon,
                                .message = try std.fmt.allocPrint(self.state.allocator, "unknown Font Awesome icon '{s}'; use a bundled icon name such as 'fa-solid:star'", .{source}),
                            },
                        });
                        return err;
                    },
                    else => return err,
                };
                const input = if (kind == .image) output.record.field("source").?.record else null;
                const image_kind = if (input) |source| std.meta.stringToEnum(core.ImageSourceKind, source.field("kind").?.enum_case.case_name) orelse return error.InvalidNativeDisplay else null;
                if (image_kind == .file or image_kind == .pdf) {
                    const path = input.?.field("source").?.string;
                    const origin = core.ContentProvenance.originForSpan(self.state.stringProvenance(path), 0, path.len) orelse node.origin;
                    try validateAssetPath(self.state, placement.page_id, id, path, origin);
                }
                if (image_kind == .pdf) {
                    const page = input.?.field("pdf_page").?.number;
                    if (core.render_policy.pdfPageNumber(page) == null) {
                        try self.state.addValidationDiagnostic(.@"error", placement.page_id, id, node.origin, .{
                            .asset_invalid = .{ .reason = try self.state.allocator.dupe(u8, "PDF page number must be a positive integer within the supported range") },
                        });
                    }
                }
                placement.native_output = resolved;
                placement.display = .{ .native = kind };
                return &.{};
            },
        }
    }
};

pub const ExecuteOptions = struct {
    io: std.Io,
    max_call_frames: u32 = call_frames.default_max_frames,
    cancellation: ?utils.Cancellation = null,
};

pub fn checkCancellation(evaluation: *EvalContext) !void {
    if (evaluation.cancellation) |cancellation| try cancellation.check();
}

const LowerDiagnostic = struct {
    err: anyerror,
    origin: ?core.SourceOrigin,
    data: Data,

    const Data = union(enum) {
        unknown_name: struct {
            kind: []const u8,
            name: []const u8,
        },
        generic: void,
    };
};

fn reportNamedResolutionError(state: *core.DocumentState, err: anyerror, kind: []const u8, name: []const u8, origin: core.SourceOrigin) !void {
    try reportLowerDiagnostic(state, .{
        .err = err,
        .origin = origin,
        .data = .{ .unknown_name = .{ .kind = kind, .name = name } },
    });
}

fn reportLowerError(state: *core.DocumentState, err: anyerror, origin: ?core.SourceOrigin) !void {
    try reportLowerDiagnostic(state, .{
        .err = err,
        .origin = origin,
        .data = .generic,
    });
}

pub fn reportDuplicatePropertyDefinition(state: *core.DocumentState, origin: core.SourceOrigin, node_id: core.NodeId, key: []const u8) !void {
    const message = if (state.conflictingPropertyDefinition(node_id, key)) |previous| blk: {
        if (previous.origin) |previous_origin| {
            if (previous_origin.span) |span| {
                break :blk try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target; overlaps '{s}' at {s}:bytes:{d}-{d}", .{ key, previous.path, previous_origin.path orelse "<unknown>", span.start, span.end });
            }
        }
        break :blk try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target; overlaps '{s}'", .{ key, previous.path });
    } else try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target", .{key});
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .report = .{
            .code = .DuplicatePropertyDefinition,
            .message = message,
        },
    });
}

fn reportLowerDiagnostic(state: *core.DocumentState, diagnostic: LowerDiagnostic) !void {
    var message_buf: [256]u8 = undefined;
    const message = formatLowerDiagnostic(&message_buf, diagnostic);
    try state.addValidationDiagnostic(.@"error", null, null, diagnostic.origin, .{
        .report = .{ .code = lowerDiagnosticCode(diagnostic), .message = try state.allocator.dupe(u8, message) },
    });
}

fn formatLowerDiagnostic(buf: []u8, diagnostic: LowerDiagnostic) []const u8 {
    return switch (diagnostic.data) {
        .unknown_name => |data| std.fmt.bufPrint(buf, "unknown {s}: {s}", .{ data.kind, data.name }) catch "unknown name",
        .generic => if (core.catalog.evaluationError(diagnostic.err)) |failure| failure.message else blk: {
            var reason_buf: [256]u8 = undefined;
            break :blk std.fmt.bufPrint(
                buf,
                comptime core.catalog.entry(.EvaluationFailed).template.?,
                .{utils.err.formatErrorReason(&reason_buf, diagnostic.err)},
            ) catch "the document could not be evaluated";
        },
    };
}

fn lowerDiagnosticCode(diagnostic: LowerDiagnostic) core.catalog.Code {
    return switch (diagnostic.data) {
        .unknown_name => |data| unknownNameCode(data.kind),
        .generic => if (core.catalog.evaluationError(diagnostic.err)) |failure| failure.code else .EvaluationFailed,
    };
}

fn unknownNameCode(kind: []const u8) core.catalog.Code {
    if (std.mem.eql(u8, kind, "function")) return .UnknownFunction;
    if (std.mem.eql(u8, kind, "import alias")) return .UnknownModuleAlias;
    if (std.mem.eql(u8, kind, "identifier")) return .UnknownIdentifier;
    if (std.mem.eql(u8, kind, "type")) return .UnknownType;
    if (std.mem.eql(u8, kind, "anchor")) return .UnknownAnchor;
    return .UnknownName;
}

pub fn executeGraph(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    graph: *const execution.ExecutionGraph,
    options: ExecuteOptions,
) !void {
    var evaluation_context = try EvalContext.init(allocator, state, graph, options);
    defer evaluation_context.deinit();
    const evaluation = &evaluation_context;
    var document_states = std.AutoHashMap(core.SourceModuleId, TopLevelState).init(allocator);
    defer {
        var iter = document_states.valueIterator();
        while (iter.next()) |execution_state| execution_state.deinit();
        document_states.deinit();
    }
    var page_states = std.AutoHashMap(core.NodeId, TopLevelState).init(allocator);
    defer {
        var iter = page_states.valueIterator();
        while (iter.next()) |execution_state| execution_state.deinit();
        page_states.deinit();
    }
    try evaluateSettingsDefaults(evaluation);
    {
        const measure_start = utils.profile.start();
        defer utils.profile.recordWysiwyg(.execute_units, measure_start);
        for (graph.order) |unit_index| {
            evaluation.execution_unit = unit_index;
            try executeUnit(evaluation, &document_states, &page_states, graph.units.items[unit_index]);
        }
        evaluation.execution_unit = null;
        for (evaluation.pending_drawings.items, 0..) |drawing, index| {
            try checkCancellation(evaluation);
            var visible = drawing.result orelse return error.UnevaluatedDrawingCondition;
            var parent = drawing.parent;
            var remaining = index;
            while (parent) |parent_index| {
                if (parent_index >= remaining) return error.InvalidDrawingScope;
                remaining = parent_index;
                const outer = evaluation.pending_drawings.items[parent_index];
                visible = visible and (outer.result orelse return error.UnevaluatedDrawingCondition);
                parent = outer.parent;
            }
            for (drawing.nodes.items) |id| evaluation.state.getNode(id).?.draw_enabled = visible;
        }
    }
}

/// Settings defaults are ordinary expressions of the settings record. They
/// are evaluated once, in document scope, before any execution unit reads a
/// setting; static analysis has rejected defaults that need a page or place.
pub fn evaluateSettingsDefaults(evaluation: *EvalContext) !void {
    const state = evaluation.state;
    const id = state.declaration_index.settingsId() orelse return;
    const record = state.declaration_index.record(id) orelse return;
    try core.settings.validate(state.declaration_index);
    const previous = evaluation.module_id;
    evaluation.module_id = id.module_id;
    defer evaluation.module_id = previous;
    for (record.decl.fields.items) |field| {
        const default = field.default_value orelse continue;
        var env = Environment.init(state.allocator);
        defer env.deinit();
        const origin = state.sourceOrigin(id.module_id, field.span);
        var value = try evalExpr(evaluation, state.graph.document_id, .document, &env, origin, default.*);
        errdefer value.deinit(state.allocator);
        try state.putSettingsDefault(field.name, value);
    }
}

/// The variables of one module's document statements or of one page.
const TopLevelState = struct {
    env: Environment,

    fn init(allocator: std.mem.Allocator) TopLevelState {
        return .{ .env = Environment.init(allocator) };
    }

    fn deinit(self: *TopLevelState) void {
        self.env.deinit();
    }
};

fn executeUnit(
    evaluation: *EvalContext,
    document_states: *std.AutoHashMap(core.SourceModuleId, TopLevelState),
    page_states: *std.AutoHashMap(core.NodeId, TopLevelState),
    unit: execution.ExecutionUnit,
) !void {
    const state = evaluation.state;
    const before = state.diagnostics.entries.items.len;
    executeUnitInner(evaluation, document_states, page_states, unit) catch |err| {
        if (unit.stage_label) |label| try state.labelDiagnostics(before, label);
        return err;
    };
}

fn executeUnitInner(
    evaluation: *EvalContext,
    document_states: *std.AutoHashMap(core.SourceModuleId, TopLevelState),
    page_states: *std.AutoHashMap(core.NodeId, TopLevelState),
    unit: execution.ExecutionUnit,
) !void {
    const state = evaluation.state;
    try checkCancellation(evaluation);
    const previous_cursor = state.graph.composition_cursor;
    state.graph.composition_cursor = .{ .source_order = unit.source_order };
    defer state.graph.composition_cursor = previous_cursor;
    const previous_module_id = evaluation.module_id;
    std.debug.assert(evaluation.frames.depth == 0);
    evaluation.module_id = unit.module_id;
    defer evaluation.module_id = previous_module_id;
    switch (unit.kind) {
        .drawing => |drawing_unit| {
            // Predicate evaluation cannot create placements, so this array is stable.
            for (evaluation.pending_drawings.items) |*drawing| {
                if (drawing.producer != drawing_unit.producer or drawing.key != drawing_unit.key) continue;
                const previous = evaluation.module_id;
                evaluation.module_id = drawing.module_id;
                defer evaluation.module_id = previous;
                var value = invokeFunctionRef(evaluation, drawing.page_id, drawing.scope, drawing.predicate, drawing.origin, &.{}) catch |err| {
                    if (err != error.Canceled) try reportLowerError(state, err, drawing.origin);
                    return err;
                };
                defer value.deinit(evaluation.allocator);
                drawing.result = try resolveValueBoolean(value);
            }
        },
        .display => |display| {
            const plan = state.displays.plans.items[display.plan];
            const step = plan.steps.items[display.step];
            const index = evaluation.execution_unit.?;
            const inputs = evaluation.display_inputs.items[index].items;
            const first_unit = index - display.step;
            for (step.children.items) |child_step| {
                try evaluation.display_inputs.items[first_unit + child_step].ensureUnusedCapacity(evaluation.allocator, inputs.len);
            }
            for (inputs) |id| {
                const children = try evaluation.expandDisplayTarget(id, step.target);
                if (children.len != step.children.items.len) return error.InvalidDisplayPlan;
                for (children, step.children.items) |child, child_step| {
                    evaluation.display_inputs.items[first_unit + child_step].appendAssumeCapacity(child);
                }
            }
        },
        .document_statement => |document_statement| {
            const entry = try document_states.getOrPut(unit.module_id);
            if (!entry.found_existing) entry.value_ptr.* = TopLevelState.init(state.allocator);
            try executeTopLevelStatement(evaluation, entry.value_ptr, state.graph.document_id, .document, document_statement.stmt);
        },
        .page_statement => |page_statement| {
            const page_id = evaluation.graph.pageNode(page_statement.page);
            const entry = try page_states.getOrPut(page_id);
            if (!entry.found_existing) entry.value_ptr.* = TopLevelState.init(state.allocator);
            try executeTopLevelStatement(evaluation, entry.value_ptr, page_id, .page, page_statement.stmt);
        },
    }
}

fn executeTopLevelStatement(
    evaluation: *EvalContext,
    execution_state: *TopLevelState,
    page_id: core.NodeId,
    scope: EvalScope,
    stmt: Statement,
) !void {
    const state = evaluation.state;
    const diagnostic_start = state.diagnostics.entries.items.len;
    const flow = executeStatement(evaluation, page_id, scope, &execution_state.env, stmt) catch |err| {
        if (err == error.Canceled) return err;
        // A failure that already reported an error needs no generic report.
        if (!hasErrorSince(state, diagnostic_start)) try reportLowerError(state, err, state.sourceOrigin(evaluation.module_id, stmt.span));
        return err;
    };
    switch (flow) {
        .none => {},
        .returned => |value| {
            var owned = value;
            owned.deinit(state.allocator);
            return error.ReturnOutsideFunction;
        },
    }
}

fn hasErrorSince(state: *const core.DocumentState, start: usize) bool {
    const entries = state.diagnostics.entries.items;
    for (entries[@min(start, entries.len)..]) |diagnostic| {
        if (diagnostic.severity == .@"error") return true;
    }
    return false;
}

pub fn executeStatement(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    stmt: Statement,
) anyerror!ExecFlow {
    const state = evaluation.state;
    try checkCancellation(evaluation);
    const origin = state.sourceOrigin(evaluation.module_id, stmt.span);
    switch (stmt.kind) {
        .hole => return error.HoleStatement,
        .let_binding => |binding| {
            var value = try evalExpr(evaluation, page_id, scope, env, origin, binding.expr);
            // `_` evaluates its initializer without binding a name. Placements
            // created by the initializer remain in the document.
            if (names.isDiscardBindingName(binding.name)) {
                value.deinit(state.allocator);
                return .none;
            }
            if (scope == .page and evaluation.frames.depth == 0) {
                try addValueObjectSources(state, page_id, evaluation.module_id, binding.name, null, stmt.span, value);
            }
            try env.putOwned(binding.name, value);
            if (binding.binding_id) |id| {
                if (state.scheduled_bindings.items[id].referenced) {
                    if (value != .object or evaluation.placements_by_binding[id] != null) return error.InvalidReferenceTarget;
                    evaluation.placements_by_binding[id] = value.object;
                }
            }
        },
        .return_expr => |expr| {
            const value = try evalExpr(evaluation, page_id, scope, env, origin, expr);
            return .{ .returned = value };
        },
        .return_void => return .{ .returned = .{ .void = {} } },
        .property_set => |property_set| {
            if (property_set.path.items.len == 0) return .none;
            var base = try evalExpr(evaluation, page_id, scope, env, origin, property_set.target);
            defer base.deinit(state.allocator);
            var value = try evalExpr(evaluation, page_id, scope, env, origin, property_set.value);
            defer value.deinit(state.allocator);
            try writePropertyPath(evaluation, page_id, scope, origin, base, property_set.path.items, value);
        },
        .if_stmt => |if_stmt| {
            var value = try evalExpr(evaluation, page_id, scope, env, origin, if_stmt.condition);
            defer value.deinit(state.allocator);
            const condition = try resolveValueBoolean(value);
            const branch = if (condition) if_stmt.then_statements.items else if_stmt.else_statements.items;
            var branch_env = Environment.child(state.allocator, env);
            defer branch_env.deinit();
            for (branch) |nested| {
                const flow = try executeStatement(evaluation, page_id, scope, &branch_env, nested);
                switch (flow) {
                    .none => {},
                    .returned => return flow,
                }
            }
        },
        .constrain => |decl| switch (decl.action) {
            .add => {
                var rules = try evalExpr(evaluation, page_id, scope, env, origin, decl.expr);
                defer rules.deinit(state.allocator);
                if (rules != .constraints) return error.ExpectedConstraintSet;
                try registerConstraints(evaluation, rules.constraints.items.items, origin);
            },
            .update => try updateConstraint(evaluation, page_id, scope, env, origin, decl),
        },
        .expr_stmt => |expr| {
            var value = try evalExpr(evaluation, page_id, scope, env, origin, expr);
            defer value.deinit(state.allocator);
            if (scope == .page and evaluation.frames.depth == 0) {
                const binding_base = switch (expr) {
                    .call => |call| call.callee.name,
                    else => "",
                };
                try addValueObjectSources(state, page_id, evaluation.module_id, "", binding_base, stmt.span, value);
            }
        },
    }
    return .none;
}
