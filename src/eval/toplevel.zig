const std = @import("std");
const core = @import("core");
const builtin = @import("builtin.zig");
const eval_functions = @import("functions.zig");
const eval_value = @import("value.zig");
const utils = @import("utils");
const fs_utils = utils.fs;
const ast = @import("ast");
const names = @import("../language/names.zig");
const semantic_env = @import("../language/env.zig");
const declarations = @import("core").declarations;
const registry = @import("../language/registry.zig");
const analysis_cache = @import("../analysis/cache.zig");
const execution = @import("../analysis/execution.zig");
const value_contracts = @import("value_contracts.zig");
const environment = @import("environment.zig");
const Environment = environment.Environment;
const Binding = environment.Binding;
const CaptureIndex = @import("../analysis/captures.zig").Index;

const FunctionDecl = ast.FunctionDecl;
const Statement = ast.Statement;
const Expr = ast.Expr;
const CallExpr = ast.CallExpr;
const SemanticEnv = semantic_env.SemanticEnv;
const MAX_READLINES_BYTES = 1024 * 1024;

const ExecFlow = union(enum) {
    none,
    returned: core.Value,
};

const EvalScope = enum {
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

    fn add(self: *ClosureStore, lambda: ast.LambdaExpr, env: *const Environment, names_to_capture: []const []const u8) !usize {
        var captured = try Environment.capture(self.allocator, env, names_to_capture);
        errdefer captured.deinit();
        const id = self.items.items.len;
        try self.items.append(self.allocator, .{ .lambda = lambda, .env = captured });
        return id;
    }

    fn get(self: *ClosureStore, id: usize) ?Closure {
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
    name_resolution_cache: analysis_cache.NameResolutionCache,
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
            .name_resolution_cache = analysis_cache.NameResolutionCache.init(allocator),
            .cancellation = options.cancellation,
        };
        errdefer result.deinit();
        result.placements_by_binding = try allocator.alloc(?core.NodeId, state.scheduled_bindings.items.len);
        @memset(result.placements_by_binding, null);
        try checkCancellation(&result);
        try result.name_resolution_cache.reserve(state);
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
        self.name_resolution_cache.deinit();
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
        return invokeUserFunctionValues(self, page_id, .page, target.module_id, function, origin, &.{.{ .object = id }});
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
                            .user_report = .{
                                .code = "InvalidFontAwesomeIcon",
                                .message = try std.fmt.allocPrint(self.state.allocator, "Unknown Font Awesome icon '{s}'. Use a bundled icon name such as 'fa-solid:star'.", .{source}),
                            },
                        });
                        return err;
                    },
                    else => return err,
                };
                const input = if (kind == .image) output.record.field("source").?.record else null;
                const image_kind = if (input) |source| std.meta.stringToEnum(core.ImageSourceKind, source.field("kind").?.enum_case.case_name) orelse return error.InvalidNativeDisplay else null;
                if (image_kind == .file or image_kind == .pdf) {
                    const payload_kind: core.PayloadKind = if (image_kind == .pdf) .pdf_ref else .image_ref;
                    const path = input.?.field("source").?.string;
                    const origin = core.ContentProvenance.originForSpan(self.state.stringProvenance(path), 0, path.len) orelse node.origin;
                    try validateAssetPath(self.state, placement.page_id, id, path, payload_kind, origin);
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

fn enterCall(
    evaluation: *EvalContext,
    module_id: core.SourceModuleId,
    origin: core.SourceOrigin,
    captured: ?*const Environment,
) !*call_frames.Frame {
    try checkCancellation(evaluation);
    const frame = evaluation.frames.push(module_id, evaluation.module_id, origin, captured) catch |err| {
        if (err == error.EvaluationResourceLimit) {
            try evaluation.state.addValidationDiagnostic(.@"error", null, null, origin, .{
                .user_report = .{
                    .code = "EvaluationResourceLimit",
                    .message = try std.fmt.allocPrint(evaluation.state.allocator, "evaluation exceeded its limit of {d} active call frames", .{evaluation.frames.maximum}),
                },
            });
        }
        return err;
    };
    evaluation.module_id = frame.module_id;
    return frame;
}

fn leaveCall(evaluation: *EvalContext, frame: *call_frames.Frame) void {
    evaluation.module_id = frame.caller_module_id;
    evaluation.frames.pop(frame);
}

fn checkCancellation(evaluation: *EvalContext) !void {
    if (evaluation.cancellation) |cancellation| try cancellation.check();
}

fn resolvedFunction(evaluation: *EvalContext, sema: *const SemanticEnv, callee: ast.CallableName) !?semantic_env.ResolvedFunction {
    return evaluation.name_resolution_cache.resolvedFunction(sema, callee);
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
        invalid_arity: struct {
            actual: usize,
            min: usize,
            max: usize,
        },
        invalid_value_tag: struct {
            expected: core.ValueTag,
            actual: core.ValueTag,
        },
        generic: void,
    };
};

fn reportUnknownFunction(state: *core.DocumentState, name: []const u8, origin: core.SourceOrigin) !void {
    try reportNamedResolutionError(state, error.UnknownFunction, "function", name, origin);
}

fn reportUnknownCallable(state: *core.DocumentState, sema: *const SemanticEnv, callee: ast.CallableName, origin: core.SourceOrigin) !void {
    switch (sema.resolveFunction(callee)) {
        .unknown_alias => |alias| try reportNamedResolutionError(state, error.UnknownFunction, "import alias", alias, origin),
        else => {
            const name = try callee.displayAlloc(state.allocator);
            defer state.allocator.free(name);
            try reportUnknownFunction(state, name, origin);
        },
    }
}

fn reportUnknownQuery(state: *core.DocumentState, name: []const u8, origin: core.SourceOrigin) !void {
    try reportNamedResolutionError(state, error.UnknownQuery, "query", name, origin);
}

fn reportUnknownIdentifier(state: *core.DocumentState, name: []const u8, origin: core.SourceOrigin) !void {
    try reportNamedResolutionError(state, error.UnknownIdentifier, "identifier", name, origin);
}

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

fn reportDuplicatePropertyDefinition(state: *core.DocumentState, origin: core.SourceOrigin, node_id: core.NodeId, key: []const u8) !void {
    const message = if (state.conflictingPropertyDefinition(node_id, key)) |previous| blk: {
        if (previous.origin) |previous_origin| {
            if (previous_origin.span) |span| {
                break :blk try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target; overlaps '{s}' at {s}:bytes:{d}-{d}", .{ key, previous.path, previous_origin.path orelse "<unknown>", span.start, span.end });
            }
        }
        break :blk try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target; overlaps '{s}'", .{ key, previous.path });
    } else try std.fmt.allocPrint(state.allocator, "property '{s}' is already defined on this target", .{key});
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{
            .code = "DuplicatePropertyDefinition",
            .message = message,
        },
    });
}

fn reportRecordUpdateError(state: *core.DocumentState, origin: core.SourceOrigin, code: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{
            .code = code,
            .message = try std.fmt.allocPrint(state.allocator, fmt, args),
        },
    });
}

fn reportInvalidTypeConstruction(state: *core.DocumentState, origin: core.SourceOrigin, type_name: []const u8) !void {
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{
            .code = "InvalidTypeConstruction",
            .message = try std.fmt.allocPrint(state.allocator, "{s} is an enum type; use {s}.<case>", .{ type_name, type_name }),
        },
    });
}

fn reportLowerDiagnostic(state: *core.DocumentState, diagnostic: LowerDiagnostic) !void {
    var message_buf: [256]u8 = undefined;
    const message = formatLowerDiagnostic(&message_buf, diagnostic);
    try state.addValidationDiagnostic(.@"error", null, null, diagnostic.origin, .{
        .user_report = .{ .code = lowerDiagnosticCode(diagnostic), .message = try state.allocator.dupe(u8, message) },
    });
}

fn formatLowerDiagnostic(buf: []u8, diagnostic: LowerDiagnostic) []const u8 {
    return switch (diagnostic.data) {
        .unknown_name => |data| std.fmt.bufPrint(buf, "unknown {s}: {s}", .{ data.kind, data.name }) catch "unknown name",
        .invalid_arity => |data| blk: {
            if (data.min == data.max) {
                break :blk std.fmt.bufPrint(buf, "expected {d}, got {d}", .{ data.min, data.actual }) catch formatGenericLowerDiagnostic(buf, diagnostic.err);
            }
            break :blk std.fmt.bufPrint(buf, "expected {d}..{d}, got {d}", .{ data.min, data.max, data.actual }) catch formatGenericLowerDiagnostic(buf, diagnostic.err);
        },
        .invalid_value_tag => |data| std.fmt.bufPrint(buf, "expected {s}, got {s}", .{ @tagName(data.expected), @tagName(data.actual) }) catch formatGenericLowerDiagnostic(buf, diagnostic.err),
        .generic => formatGenericLowerDiagnostic(buf, diagnostic.err),
    };
}

fn lowerDiagnosticCode(diagnostic: LowerDiagnostic) []const u8 {
    return switch (diagnostic.data) {
        .unknown_name => |data| unknownNameCode(data.kind),
        .invalid_arity => "InvalidArity",
        .invalid_value_tag => "InvalidValueTag",
        .generic => if (lowerErrorMessage(diagnostic.err) != null) @errorName(diagnostic.err) else "LoweringFailed",
    };
}

fn unknownNameCode(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "function")) return "UnknownFunction";
    if (std.mem.eql(u8, kind, "import alias")) return "UnknownModuleAlias";
    if (std.mem.eql(u8, kind, "query")) return "UnknownQuery";
    if (std.mem.eql(u8, kind, "identifier")) return "UnknownIdentifier";
    if (std.mem.eql(u8, kind, "type")) return "UnknownType";
    if (std.mem.eql(u8, kind, "anchor")) return "UnknownAnchor";
    return "UnknownName";
}

fn formatGenericLowerDiagnostic(buf: []u8, err: anyerror) []const u8 {
    if (lowerErrorMessage(err)) |message| return message;
    var reason_buf: [256]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "document evaluation could not finish: {s}",
        .{utils.err.formatErrorReason(&reason_buf, err)},
    ) catch "document evaluation could not finish";
}

fn lowerErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ReturnOutsideFunction => "return is only valid inside a function",
        error.InvalidArity => "wrong number of arguments",
        error.InvalidValueTag => "value has the wrong semantic kind",
        error.RecursiveFunction => "recursive functions are not allowed",
        error.RecursiveConst => "recursive constants are not allowed",
        error.EmptySelection => "selection is empty",
        error.InvalidSelectionItemType => "selection item kinds do not match",
        error.InvalidSelectionMutation => "primitive callbacks must not add objects or pages to the selection being iterated",
        error.ExecutionDependencyCycle => "document evaluation dependencies contain a cycle",
        error.DuplicateObjectParent => "object occurs under multiple parents in the placed group",
        error.DuplicatePropertyDefinition => "property is already defined on this target",
        error.ExpectedSelection => "expected a selection value",
        error.ExpectedConstraintSet => "expected a constraint set",
        error.ExpectedStringArgument => "expected a string argument",
        error.ExpectedNumberArgument => "expected a number argument",
        error.ExpectedPathCommand => "expected a PathCommand argument",
        error.DuplicateGroupChild => "group contains the same placement more than once",
        error.DuplicatePlacementParent => "placement already has a group parent; group its existing parent or create a fresh placement",
        error.CrossPageGroup => "group children must belong to the same page",
        error.InvalidGroupPage => "an empty group requires a current page",
        error.InvalidGroupInput => "group! requires live placement references",
        error.InvalidPathArity => "path expects between 1 and 255 commands",
        error.InvalidPathCommandOrder => "drawing commands require an open subpath",
        error.InvalidPathVerb => "unknown path command verb",
        error.MissingPathCommandField => "path command field is missing",
        error.InvalidPathCommandField => "path command field has the wrong type",
        error.NonFinitePathCoordinate => "path coordinates must be finite",
        error.InvalidArcRadius => "arc radii must not be negative",
        error.ExpectedObject => "expected an object argument",
        error.NoCurrentPage => "this operation is only valid inside a page block",
        error.UnknownAnchor => "unknown anchor",
        error.PageCannotBeConstraintTarget => "a page anchor or dimension cannot be a constraint target; constrain a placement relative to the page instead",
        error.InvalidConstraint => "'==' relates anchors to anchors and dimensions to dimensions or numbers",
        error.ConstraintAxisMismatch => "a constraint relates a horizontal endpoint to a vertical one",
        error.SelfDimensionConstraint => "a dimension cannot be constrained by its own extent",
        error.DegenerateDimensionConstraint => "the constrained dimension is scaled by zero",
        error.FunctionDidNotReturnValue => "function did not return a value",
        error.EvaluationResourceLimit => "evaluation exhausted its call-frame resource limit",
        else => null,
    };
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
            const entry = try page_states.getOrPut(page_statement.page_id);
            if (!entry.found_existing) entry.value_ptr.* = TopLevelState.init(state.allocator);
            try executeTopLevelStatement(evaluation, entry.value_ptr, page_statement.page_id, .page, page_statement.stmt);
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

fn evalExpr(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) anyerror!core.Value {
    const state = evaluation.state;
    const functions = evaluation.functions;
    try checkCancellation(evaluation);
    return switch (expr) {
        .hole => error.HoleExpression,
        .ident => |ident| blk: {
            const name = ident.name;
            const sema = SemanticEnv.init(state, evaluation.declarations, functions).forModule(evaluation.module_id);
            switch (try evaluation.name_resolution_cache.resolveValue(&sema, core.Value, ident.reference(), env.get(name))) {
                .local => |value| break :blk try value.clone(state.allocator),
                .constant => |resolved| break :blk try evalConstValue(evaluation, current_origin, resolved),
                .function => |resolved| break :blk .{ .function = .{ .name = resolved.decl.name, .module_id = resolved.module_id } },
                .primitive, .unknown => {},
            }
            try reportUnknownIdentifier(state, name, current_origin);
            break :blk error.UnknownIdentifier;
        },
        .string => |literal| blk: {
            try registerStringLiteralProvenance(evaluation, literal);
            break :blk .{ .string = literal.text };
        },
        .color => |text| .{ .string = text },
        .number => |value| .{ .number = value },
        .boolean => |value| .{ .boolean = value },
        .none => .{ .none = {} },
        .enum_case => |case| .{ .enum_case = .{
            .enum_name = case.enum_name,
            .module_id = case.module_id,
            .case_name = case.case_name,
        } },
        .call => |call| try evalCall(evaluation, page_id, scope, env, current_origin, call),
        .apply => |apply| try evalApply(evaluation, page_id, scope, env, current_origin, apply),
        .lambda => |lambda| try evalLambda(evaluation, env, lambda),
        .record => |record| try evalRecord(evaluation, page_id, scope, env, current_origin, record),
        .record_update => |update| try evalRecordUpdate(evaluation, page_id, scope, env, current_origin, update),
        .member => |member| try evalMember(evaluation, page_id, scope, env, current_origin, member),
        .binding_ref => |ref| .{ .binding_ref = ref.binding_id orelse return error.InvalidReferenceTarget },
        .dereference => |operand| blk: {
            var handle = try evalExpr(evaluation, page_id, scope, env, current_origin, operand.target.*);
            defer handle.deinit(evaluation.allocator);
            if (handle != .binding_ref) return error.ExpectedPlacementReference;
            if (handle.binding_ref >= evaluation.placements_by_binding.len) return error.InvalidReferenceTarget;
            break :blk .{ .object = evaluation.placements_by_binding[handle.binding_ref] orelse return error.UnscheduledPlacementReference };
        },
        .optional_check => |check| blk: {
            var value = try evalExpr(evaluation, page_id, scope, env, current_origin, check.target.*);
            defer value.deinit(state.allocator);
            break :blk .{ .boolean = value_contracts.runtimeKind(value) != .none };
        },
        .coalesce => |coalesce| blk: {
            var value = try evalExpr(evaluation, page_id, scope, env, current_origin, coalesce.target.*);
            if (value_contracts.runtimeKind(value) != .none) break :blk value;
            value.deinit(state.allocator);
            break :blk try evalExpr(evaluation, page_id, scope, env, current_origin, coalesce.fallback.*);
        },
    };
}

fn registerStringLiteralProvenance(evaluation: *EvalContext, literal: ast.StringLiteral) !void {
    const state = evaluation.state;
    const source_span = literal.source_span orelse return;
    const origin = state.sourceOrigin(evaluation.module_id, source_span);
    const provenance = [_]core.ContentProvenance{.{
        .content_start = 0,
        .content_end = literal.text.len,
        .origin = origin,
    }};
    try state.setStringProvenance(literal.text, &provenance);
}

fn evalConstValue(
    evaluation: *EvalContext,
    current_origin: core.SourceOrigin,
    resolved: semantic_env.ResolvedConst,
) anyerror!core.Value {
    const value = try borrowConstValue(evaluation, current_origin, resolved);
    return value.clone(evaluation.state.allocator);
}

// Constants own their cached values until DocumentState is released. Return a
// shallow value, not a pointer into the map: evaluating later arguments may
// grow that map, while the cached aggregate's backing storage stays valid.
fn borrowConstValue(
    evaluation: *EvalContext,
    current_origin: core.SourceOrigin,
    resolved: semantic_env.ResolvedConst,
) anyerror!core.Value {
    const state = evaluation.state;
    if (state.constants.values.get(resolved.key)) |value| return value;
    if (state.constants.eval_states.get(resolved.key)) |eval_state| {
        if (eval_state == 1) return error.RecursiveConst;
    }
    try state.constants.eval_states.put(resolved.key, 1);
    var state_committed = false;
    errdefer {
        if (!state_committed) _ = state.constants.eval_states.remove(resolved.key);
    }

    var local_env = Environment.init(state.allocator);
    defer local_env.deinit();

    const previous_module_id = evaluation.module_id;
    evaluation.module_id = resolved.module_id;
    defer evaluation.module_id = previous_module_id;

    const start_node_count = state.nodeCount();
    // A document constant has one store entry. The page that forces it cannot
    // provide an implicit page for its initializer; a closure gets one at call time.
    const document = state.graph.document_id;
    var value = try evalExpr(evaluation, document, .document, &local_env, current_origin, resolved.decl.value);
    var value_moved = false;
    errdefer if (!value_moved) value.deinit(state.allocator);
    try value_contracts.ensureValueConformsToType(state, document, value, resolved.decl.value_type, current_origin, .UnmatchedReturnType);
    try state.markCreatedObjectOrigins(start_node_count, current_origin);
    try state.constants.values.put(resolved.key, value);
    value_moved = true;
    try state.constants.eval_states.put(resolved.key, 2);
    state_committed = true;
    return state.constants.values.get(resolved.key).?;
}

fn evalMember(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    member: ast.MemberExpr,
) !core.Value {
    const state = evaluation.state;
    if (try borrowValue(evaluation, page_id, scope, env, current_origin, member.target.*)) |target| {
        if (member.optional and target == .none) return .{ .none = {} };
        return evalMemberValue(state, target, member.name);
    }
    var target = try evalExpr(evaluation, page_id, scope, env, current_origin, member.target.*);
    defer target.deinit(state.allocator);
    if (member.optional and target == .none) return .{ .none = {} };
    return evalMemberValue(state, target, member.name);
}

fn borrowValue(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *const Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) anyerror!?core.Value {
    return switch (expr) {
        .ident => |ident| blk: {
            const sema = SemanticEnv.init(evaluation.state, evaluation.declarations, evaluation.functions).forModule(evaluation.module_id);
            break :blk switch (try evaluation.name_resolution_cache.resolveValue(&sema, core.Value, ident.reference(), env.get(ident.name))) {
                .local => |value| value,
                .constant => |resolved| try borrowConstValue(evaluation, current_origin, resolved),
                else => null,
            };
        },
        .member => |member| blk: {
            const target = (try borrowValue(evaluation, page_id, scope, env, current_origin, member.target.*)) orelse break :blk null;
            if (member.optional and target == .none) break :blk .{ .none = {} };
            if (target != .record) break :blk null;
            break :blk target.record.field(member.name) orelse .{ .none = {} };
        },
        else => null,
    };
}

fn evalMemberValue(
    state: *core.DocumentState,
    target: core.Value,
    name: []const u8,
) !core.Value {
    if (target == .group) {
        if (std.mem.eql(u8, name, "gap")) return .{ .number = target.group.gap };
        return error.UnknownField;
    }
    if (target == .record) {
        const value = target.record.field(name) orelse return .{ .none = {} };
        return try value.clone(state.allocator);
    }
    if (target == .object) return eval_value.placementMember(state, target.object, name);
    if (target == .page) {
        if (names.parseAnchorName(name)) |anchor| {
            return .{ .anchor = .{ .page = .{ .page_id = target.page, .anchor = anchor } } };
        }
        if (@import("../language/placement.zig").dimensionAxis(name)) |axis| {
            return .{ .dimension = .{ .node_id = target.page, .page = true, .axis = axis } };
        }
    }
    const node_id = switch (target) {
        .document => |id| id,
        .page => |id| id,
        else => return error.InvalidValueTag,
    };
    const node = state.getNode(node_id) orelse return error.UnknownNode;
    var value = (try core.fields.get(state.allocator, state, node, name)) orelse return .{ .none = {} };
    defer value.deinit(state.allocator);
    return try value.value.clone(state.allocator);
}

fn evalRecord(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    record: ast.RecordExpr,
) !core.Value {
    const state = evaluation.state;
    const instance = state.type_instances.construction(record);
    const resolved = (if (instance) |concrete| declarations.RecordDescriptor{
        .decl = &concrete.declaration,
        .name = concrete.declaration.name,
        .module_id = concrete.ty.nominal_module_id.?,
    } else findRecordDecl(state, record.module_id, record.type_name)) orelse {
        if (findEnumDecl(state, record.module_id, record.type_name) != null) {
            try reportInvalidTypeConstruction(state, current_origin, record.type_name);
            return error.InvalidType;
        }
        try reportNamedResolutionError(state, error.UnknownType, "type", record.type_name, current_origin);
        return error.UnknownType;
    };
    const caller_module_id = evaluation.module_id;
    defer evaluation.module_id = caller_module_id;

    if (resolved.decl.type_params.items.len != 0) return error.InvalidType;
    var value = core.RecordValue.init(if (instance) |concrete|
        try concrete.ty.clone(state.allocator)
    else
        ast.Type.recordType(resolved.decl.name).inModule(resolved.module_id));
    errdefer value.deinit(state.allocator);

    var default_env = Environment.init(state.allocator);
    defer default_env.deinit();
    evaluation.module_id = resolved.module_id;
    for (resolved.decl.fields.items) |field| {
        if (record.hasField(field.name)) continue;
        const default_expr = field.default_value orelse {
            try reportRecordUpdateError(state, current_origin, "MissingField", "value of type '{s}' requires field '{s}'", .{ record.type_name, field.name });
            return error.InvalidType;
        };
        const field_value = try evalExpr(evaluation, page_id, scope, &default_env, current_origin, default_expr.*);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, false);
    }

    evaluation.module_id = caller_module_id;
    for (record.fields.items) |field| {
        const field_value = try evalExpr(evaluation, page_id, scope, env, current_origin, field.value);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, true);
    }
    return .{ .record = value };
}

fn evalRecordDefaults(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    current_origin: core.SourceOrigin,
    record_id: core.NominalId,
) !core.RecordValue {
    const state = evaluation.state;
    const resolved = findRecordDecl(state, record_id.module_id, record_id.name) orelse {
        try reportNamedResolutionError(state, error.UnknownType, "type", record_id.name, current_origin);
        return error.UnknownType;
    };
    const caller_module_id = evaluation.module_id;
    defer evaluation.module_id = caller_module_id;

    var value = core.RecordValue.init(ast.Type.recordType(resolved.decl.name).inModule(resolved.module_id));
    errdefer value.deinit(state.allocator);

    var default_env = Environment.init(state.allocator);
    defer default_env.deinit();
    evaluation.module_id = resolved.module_id;
    for (resolved.decl.fields.items) |field| {
        const default_expr = field.default_value orelse continue;
        const field_value = try evalExpr(evaluation, page_id, scope, &default_env, current_origin, default_expr.*);
        try putRecordFieldValue(state.allocator, &value, field.name, field_value, false);
    }
    return value;
}

fn evalRecordUpdate(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    update: ast.RecordUpdateExpr,
) !core.Value {
    const state = evaluation.state;
    var target = try evalExpr(evaluation, page_id, scope, env, current_origin, update.target.*);
    errdefer target.deinit(state.allocator);
    if (target != .record and target != .group) {
        try reportRecordUpdateError(state, current_origin, "InvalidValueUpdate", "with expects a value with fields", .{});
        return error.InvalidValueTag;
    }

    for (update.fields.items) |field| {
        var field_value = try evalExpr(evaluation, page_id, scope, env, current_origin, field.value);
        var field_value_moved = false;
        errdefer if (!field_value_moved) field_value.deinit(state.allocator);
        updateRecordFieldPath(state.allocator, &target, field.path.items, field_value) catch |err| switch (err) {
            error.InvalidValueTag => {
                const path = try ast.formatRecordPath(state.allocator, field.path.items);
                defer state.allocator.free(path);
                try reportRecordUpdateError(state, current_origin, "InvalidValueUpdatePath", "'{s}' does not resolve to a nested value with fields", .{path});
                return err;
            },
            error.UnknownField => {
                const path = try ast.formatRecordPath(state.allocator, field.path.items);
                defer state.allocator.free(path);
                try reportRecordUpdateError(state, current_origin, "MissingField", "value update path '{s}' is not present at runtime", .{path});
                return err;
            },
            else => return err,
        };
        field_value_moved = true;
    }
    return target;
}

fn updateRecordFieldPath(
    allocator: std.mem.Allocator,
    target: *core.Value,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    if (path.len == 0) return error.UnknownField;
    if (target.* == .group) {
        if (!std.mem.eql(u8, path[0].name, "gap")) return error.UnknownField;
        if (path.len != 1 or value != .number) return error.InvalidValueTag;
        target.group.gap = value.number;
        return;
    }
    if (target.* != .record) return error.InvalidValueTag;
    if (path.len == 1) {
        try putRecordFieldValue(allocator, &target.record, path[0].name, value, true);
        return;
    }
    for (target.record.fields.items) |*field| {
        if (!std.mem.eql(u8, field.name, path[0].name)) continue;
        try updateRecordFieldPath(allocator, &field.value, path[1..], value);
        return;
    }
    return error.UnknownField;
}

fn findRecordDecl(state: *const core.DocumentState, module_id: ?core.SourceModuleId, type_name: []const u8) ?declarations.RecordDescriptor {
    return state.declaration_index.record(.{ .module_id = module_id orelse return null, .name = type_name });
}

fn findEnumDecl(state: *const core.DocumentState, module_id: ?core.SourceModuleId, type_name: []const u8) ?declarations.EnumDescriptor {
    return state.declaration_index.enumInModule(module_id orelse return null, type_name);
}

fn putRecordFieldValue(allocator: std.mem.Allocator, record: *core.RecordValue, name: []const u8, value: core.Value, explicit: bool) !void {
    var owned = value;
    errdefer owned.deinit(allocator);
    for (record.fields.items) |*field| {
        if (!std.mem.eql(u8, field.name, name)) continue;
        field.value.deinit(allocator);
        field.value = owned;
        field.explicit = explicit;
        return;
    }
    try record.fields.append(allocator, .{
        .name = name,
        .value = owned,
        .explicit = explicit,
    });
}

fn materializePropertyRecord(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    node: *const core.Node,
    key: []const u8,
    ty: ast.Type,
) !core.RecordValue {
    const state = evaluation.state;
    if (try core.fields.get(state.allocator, state, node, key)) |slot_value| {
        var slot = slot_value;
        defer slot.deinit(state.allocator);
        if (slot.value != .record) return error.InvalidValueTag;
        if (slot.owns_tagged_text) return try cloneTaggedRecordForRuntime(state, slot.value.record);
        return try slot.value.record.clone(state.allocator);
    }
    const record_id = ty.nominalId() orelse {
        try reportRecordUpdateError(state, origin, "InvalidValueUpdatePath", "the updated value has a record type without a resolved declaration", .{});
        return error.InvalidType;
    };
    return evalRecordDefaults(evaluation, page_id, scope, origin, record_id);
}

fn cloneTaggedRecordForRuntime(state: *core.DocumentState, record: core.RecordValue) anyerror!core.RecordValue {
    var cloned = core.RecordValue.init(try record.ty.clone(state.allocator));
    errdefer cloned.deinit(state.allocator);
    try retainTypeNames(state, &cloned.ty);
    for (record.fields.items) |field| {
        const name = try state.copyString(field.name);
        const value = try cloneTaggedValueForRuntime(state, field.value);
        try putRecordFieldValue(state.allocator, &cloned, name, value, field.explicit);
    }
    return cloned;
}

fn retainTypeNames(state: *core.DocumentState, ty: *ast.Type) anyerror!void {
    if (ty.type_name) |name| ty.type_name = try state.copyString(name);
    if (ty.enum_name) |name| ty.enum_name = try state.copyString(name);
    for (ty.mutableArguments()) |*argument| try retainTypeNames(state, argument);
    for (ty.fn_params) |*parameter| try retainTypeNames(state, parameter);
    if (ty.fn_result) |result| try retainTypeNames(state, result);
    if (ty.optional_child) |child| try retainTypeNames(state, child);
}

fn cloneTaggedValueForRuntime(state: *core.DocumentState, value: core.Value) anyerror!core.Value {
    return switch (value) {
        .string => |text| .{ .string = try state.copyString(text) },
        .enum_case => |case| .{ .enum_case = .{
            .enum_name = try state.copyString(case.enum_name),
            .module_id = case.module_id,
            .case_name = try state.copyString(case.case_name),
        } },
        .record => |record| .{ .record = try cloneTaggedRecordForRuntime(state, record) },
        .none => .{ .none = {} },
        .number => |number| .{ .number = number },
        .boolean => |boolean| .{ .boolean = boolean },
        else => try value.clone(state.allocator),
    };
}

fn evalCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
) anyerror!core.Value {
    const state = evaluation.state;
    const functions = evaluation.functions;
    const sema = SemanticEnv.init(state, evaluation.declarations, functions).forModule(evaluation.module_id);
    const binding = try evaluation.name_resolution_cache.resolveValue(&sema, core.Value, call.callee, env.get(call.callee.name));
    return switch (binding) {
        .local => |value| blk: {
            const func_ref = switch (value) {
                .function => |func| func,
                else => {
                    try reportUnknownFunction(state, call.callee.name, current_origin);
                    return error.UnknownFunction;
                },
            };
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeFunctionRef(evaluation, page_id, scope, func_ref, current_origin, args.items(.value));
        },
        .constant => |resolved| blk: {
            var const_value = try evalConstValue(evaluation, current_origin, resolved);
            defer const_value.deinit(state.allocator);
            const function = switch (const_value) {
                .function => |function| function,
                else => {
                    try reportUnknownFunction(state, call.callee.name, current_origin);
                    return error.UnknownFunction;
                },
            };
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeFunctionRef(evaluation, page_id, scope, function, current_origin, args.items(.value));
        },
        .function => |resolved| blk: {
            try validateUserFunctionArity(state, call.args.items.len, resolved.decl, current_origin);
            var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, call.args.items);
            defer deinitCallArgs(state.allocator, &args);
            break :blk try invokeUserFunctionValues(evaluation, page_id, scope, resolved.module_id, resolved.decl, current_origin, args.items(.value));
        },
        .primitive => |primitive| try evalPrimitiveCall(evaluation, page_id, scope, env, current_origin, call, primitive),
        .unknown => {
            try reportUnknownCallable(state, &sema, call.callee, current_origin);
            return error.UnknownFunction;
        },
    };
}

fn evalLambda(
    evaluation: *EvalContext,
    env: *Environment,
    lambda: ast.LambdaExpr,
) !core.Value {
    const closures = &evaluation.closures;
    const free_names = evaluation.captures.names(lambda) orelse return error.MissingLambdaCaptures;
    const id = try closures.add(lambda, env, free_names);
    return .{ .function = .{
        .name = "#lambda",
        .module_id = evaluation.module_id,
        .closure_id = id,
    } };
}

fn evalApply(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    apply: ast.ApplyExpr,
) anyerror!core.Value {
    const state = evaluation.state;
    var callee = try evalExpr(evaluation, page_id, scope, env, current_origin, apply.callee.*);
    defer callee.deinit(state.allocator);
    const function = switch (callee) {
        .function => |function| function,
        else => return error.InvalidValueTag,
    };
    var args = try evalCallArgs(evaluation, page_id, scope, env, current_origin, apply.args.items);
    defer deinitCallArgs(state.allocator, &args);
    return try invokeFunctionRef(evaluation, page_id, scope, function, current_origin, args.items(.value));
}

const CallArguments = std.MultiArrayList(Binding);

fn deinitCallArgs(allocator: std.mem.Allocator, args: *CallArguments) void {
    for (args.items(.value), args.items(.owned)) |*value, owned| {
        if (owned) value.deinit(allocator);
    }
    args.deinit(allocator);
}

fn evalArgument(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    expr: Expr,
) !Binding {
    try checkCancellation(evaluation);
    if (try borrowValue(evaluation, page_id, scope, env, current_origin, expr)) |value| return .{ .value = value, .owned = false };
    return .{ .value = try evalExpr(evaluation, page_id, scope, env, current_origin, expr), .owned = true };
}

fn evalCallArgs(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    args: []const Expr,
) !CallArguments {
    const state = evaluation.state;
    var values = CallArguments{};
    errdefer deinitCallArgs(state.allocator, &values);
    try values.ensureTotalCapacity(state.allocator, args.len);
    for (args) |arg| {
        values.appendAssumeCapacity(try evalArgument(evaluation, page_id, scope, env, current_origin, arg));
    }
    return values;
}

const BuiltinContext = struct {
    evaluation: *EvalContext,
    state: *core.DocumentState,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,

    pub fn checkArityRange(self: *const BuiltinContext, actual: usize, min: usize, max: usize) !void {
        try validateArityRange(self.state, actual, min, max, self.current_origin);
    }

    pub fn defineTheme(self: *BuiltinContext, call: CallExpr) !core.Value {
        var value = try self.evalExprValue(call.args.items[0]);
        defer value.deinit(self.state.allocator);
        const owner = if (self.scope == .page) self.page_id else self.state.graph.document_id;
        try writeNodeFieldValue(self.state, owner, "theme", value, self.current_origin, self.evaluation.frames.depth);
        return .{ .void = {} };
    }

    pub fn currentPageValue(self: *const BuiltinContext) !core.Value {
        std.debug.assert(self.scope == .page);
        return .{ .page = self.page_id };
    }

    pub fn currentDocumentValue(self: *const BuiltinContext) core.Value {
        return .{ .document = self.state.graph.document_id };
    }

    pub fn runSelectCall(self: *BuiltinContext, call: CallExpr) anyerror!core.Value {
        return try evalSelectCall(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, call);
    }

    pub fn runDrawingCall(self: *BuiltinContext, call: CallExpr) anyerror!core.Value {
        var predicate = try self.evalExprValue(call.args.items[1]);
        defer predicate.deinit(self.state.allocator);
        if (predicate != .function) return error.InvalidValueTag;
        const index = self.evaluation.pending_drawings.items.len;
        try self.evaluation.pending_drawings.append(self.state.allocator, .{
            .producer = self.evaluation.execution_unit orelse return error.InvalidDrawingScope,
            .key = call.callee.call_id orelse return error.InvalidDrawingScope,
            .module_id = self.evaluation.module_id,
            .page_id = self.page_id,
            .scope = self.scope,
            .predicate = predicate.function,
            .origin = if (call.callee.span) |span| self.state.sourceOrigin(self.evaluation.module_id, span) else self.current_origin,
            .parent = self.evaluation.active_drawing,
        });
        const previous = self.evaluation.active_drawing;
        self.evaluation.active_drawing = index;
        defer self.evaluation.active_drawing = previous;
        return self.evalExprValue(call.args.items[0]);
    }

    pub fn evalExprValue(self: *BuiltinContext, expr: Expr) anyerror!core.Value {
        return try evalExpr(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, expr);
    }

    pub fn evalStringArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror![]const u8 {
        return try evalCallStringArg(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, call, index);
    }

    pub fn evalNumberArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror!f32 {
        return try evalCallNumberArg(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, call, index);
    }

    pub fn evalObjectArg(self: *BuiltinContext, call: CallExpr, index: usize) anyerror!core.NodeId {
        return try evalCallObjectArg(self.evaluation, self.page_id, self.scope, self.env, self.current_origin, call, index);
    }

    pub fn ownString(self: *BuiltinContext, text: []u8) ![]const u8 {
        return try self.state.ownString(text);
    }

    pub fn ownStringWithProvenance(self: *BuiltinContext, text: []u8, entries: []const core.ContentProvenance) ![]const u8 {
        return try self.state.ownStringWithProvenance(text, entries);
    }

    pub fn readlines(self: *BuiltinContext, requested: []const u8) ![]const u8 {
        if (self.state.file_inputs) |inputs| try inputs.record(self.state.asset_base_dir, requested, .file);
        const resolved = try resolveAssetPath(self.state.allocator, self.state.asset_base_dir, requested);
        defer self.state.allocator.free(resolved);

        const bytes = utils.fs.readFileAllocWithOptions(self.evaluation.io, self.state.allocator, resolved, .{
            // Reader limits exclude the boundary; readlines allows this exact size.
            .limit = .limited(MAX_READLINES_BYTES + 1),
            .cancellation = self.evaluation.cancellation,
        }) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            var reason_buf: [320]u8 = undefined;
            const reason = switch (err) {
                error.StreamTooLong => std.fmt.bufPrint(
                    &reason_buf,
                    "the file exceeds the {d}-byte readlines limit",
                    .{MAX_READLINES_BYTES},
                ) catch "the file exceeds the readlines size limit",
                else => utils.err.formatErrorReason(&reason_buf, err),
            };
            const message = try std.fmt.allocPrint(
                self.state.allocator,
                "ReadlinesFailed: could not read {s} (resolved to {s}): {s}",
                .{ requested, resolved, reason },
            );
            defer self.state.allocator.free(message);
            try self.emitDiagnosticReport(.@"error", message);
            return try self.state.copyString("");
        };
        return try self.state.ownString(bytes);
    }

    pub fn assetPath(self: *BuiltinContext, requested: []const u8) ![]const u8 {
        const module = self.state.moduleById(self.evaluation.module_id).?;
        const base = if (module.kind == .project) self.state.asset_base_dir else if (module.path) |path| std.fs.path.dirname(path) orelse "." else self.state.asset_base_dir;
        const resolved = try resolveAssetPath(self.state.allocator, base, requested);
        return self.ownString(resolved);
    }

    pub fn anchorValueForObject(self: *BuiltinContext, node_id: core.NodeId, anchor_name: []const u8) !core.Value {
        const anchor = names.parseAnchorName(anchor_name) orelse {
            try reportNamedResolutionError(self.state, error.UnknownAnchor, "anchor", anchor_name, self.current_origin);
            return error.UnknownAnchor;
        };
        return .{ .anchor = .{ .node = .{ .node_id = node_id, .anchor = anchor } } };
    }

    pub fn pageAnchorValue(self: *BuiltinContext, page_id: core.NodeId, anchor_name: []const u8) !core.Value {
        const anchor = names.parseAnchorName(anchor_name) orelse {
            try reportNamedResolutionError(self.state, error.UnknownAnchor, "anchor", anchor_name, self.current_origin);
            return error.UnknownAnchor;
        };
        return .{ .anchor = .{ .page = .{ .page_id = page_id, .anchor = anchor } } };
    }

    pub fn makePage(self: *BuiltinContext, title: []const u8) !core.NodeId {
        return try self.state.addPage(title);
    }

    pub fn registerPlacement(self: *BuiltinContext, page_id: core.NodeId, input: core.Value, call_id: ?u64) !core.NodeId {
        const call = call_id orelse return error.UnpreparedDisplay;
        const plan_index = self.state.displays.call_targets.get(call) orelse return error.UnpreparedDisplay;
        const plan = self.state.displays.plans.items[plan_index];
        if (!ast.Type.eql(input.presentationType() orelse return error.InvalidValueTag, plan.steps.items[0].input)) return error.InvalidValueTag;
        const producer = self.evaluation.execution_unit orelse return error.UnpreparedDisplay;
        const unit = self.evaluation.display_entries.get(.{ .producer = producer, .call_id = call }) orelse return error.UnpreparedDisplay;
        const inputs = &self.evaluation.display_inputs.items[unit];
        try inputs.ensureUnusedCapacity(self.evaluation.allocator, 1);
        const id = try self.state.registerPlacement(page_id, input, self.current_origin);
        inputs.appendAssumeCapacity(id);
        if (self.evaluation.active_drawing) |index| try self.evaluation.pending_drawings.items[index].nodes.append(self.evaluation.allocator, id);
        return id;
    }

    pub fn adoptGroup(self: *BuiltinContext, ids: []const core.NodeId, composition: ast.GroupComposition, gap: f32) !core.NodeId {
        const id = try self.state.adoptGroup(self.page_id, ids, composition, gap, self.current_origin);
        if (self.evaluation.active_drawing) |index| try self.evaluation.pending_drawings.items[index].nodes.append(self.evaluation.allocator, id);
        return id;
    }

    pub fn invokeCallback(self: *BuiltinContext, function: core.FunctionRef, args: []const core.Value) !core.Value {
        return try invokeFunctionRef(self.evaluation, self.page_id, self.scope, function, self.current_origin, args);
    }

    pub fn pageIndex(self: *BuiltinContext, page_id: core.NodeId) usize {
        return self.state.pageIndexOf(page_id);
    }

    pub fn pageCount(self: *BuiltinContext) usize {
        return self.state.pageCount();
    }

    /// Reject a non-finite result of the operator `call`.
    pub fn finite(self: *BuiltinContext, call: CallExpr, value: f32) !f32 {
        if (std.math.isFinite(value)) return value;
        try reportNonFiniteNumber(self.state, self.operatorOrigin(call));
        return error.DiagnosticsFailed;
    }

    pub fn reportAtOperator(self: *BuiltinContext, call: CallExpr, code: []const u8, message: []const u8) !void {
        try self.state.addValidationDiagnostic(.@"error", null, null, self.operatorOrigin(call), .{
            .user_report = .{ .code = code, .message = try self.state.allocator.dupe(u8, message) },
        });
    }

    fn operatorOrigin(self: *const BuiltinContext, call: CallExpr) core.SourceOrigin {
        const span = call.callee.span orelse return self.current_origin;
        return if (self.current_origin.span != null) self.current_origin.withSpan(span) else self.current_origin;
    }

    pub fn relationConstraintSet(self: *BuiltinContext, target: core.Value, source: core.Value) !core.ConstraintSet {
        return try singleConstraintSet(self.state, try relationConstraint(self.state, target, source, self.current_origin));
    }

    pub fn emitDiagnosticReport(self: *BuiltinContext, severity: core.DiagnosticSeverity, message: []const u8) !void {
        try emitUserReport(self.state, self.page_id, self.current_origin, severity, message);
    }

    pub fn ensurePrimitiveArgType(self: *BuiltinContext, descriptor: registry.PrimitiveDescriptor, index: usize, value: core.Value) !void {
        const sema = SemanticEnv.init(self.state, self.evaluation.declarations, self.evaluation.functions).forModule(self.evaluation.module_id);
        const expected = sema.primitiveArgType(descriptor, index) orelse return;
        try value_contracts.ensureValueConformsToType(self.state, self.page_id, value, expected, self.current_origin, .UnmatchedArgumentType);
    }
};

fn evalPrimitiveCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    descriptor: registry.PrimitiveDescriptor,
) anyerror!core.Value {
    const state = evaluation.state;
    if (descriptor.context == .page and scope != .page) {
        const origin = if (call.callee.span) |span| state.sourceOrigin(evaluation.module_id, span) else current_origin;
        try state.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{ .code = "NoCurrentPage", .message = try std.fmt.allocPrint(state.allocator, "'{s}' is only valid inside a page block", .{descriptor.name}) },
        });
        return error.NoCurrentPage;
    }
    var ctx = BuiltinContext{
        .evaluation = evaluation,
        .state = state,
        .page_id = page_id,
        .scope = scope,
        .env = env,
        .current_origin = current_origin,
    };
    return try builtin.evalCall(&ctx, call, descriptor);
}

/// Numbers are finite. An operation that would produce an infinity or NaN
/// is rejected at its source span instead of flowing into layout or output.
fn reportNonFiniteNumber(state: *core.DocumentState, origin: core.SourceOrigin) !void {
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{ .code = "NonFiniteNumber", .message = try state.allocator.dupe(u8, "this computation does not produce a finite number") },
    });
}

fn emitUserReport(
    state: *core.DocumentState,
    page_id: core.NodeId,
    origin: core.SourceOrigin,
    severity: core.DiagnosticSeverity,
    message: []const u8,
) !void {
    try state.addValidationDiagnostic(
        severity,
        page_id,
        null,
        origin,
        .{ .user_report = .{ .code = "UserReport", .message = try state.allocator.dupe(u8, message) } },
    );
}

fn validateAssetPath(
    state: *core.DocumentState,
    page_id: core.NodeId,
    object_id: core.NodeId,
    requested: []const u8,
    payload_kind: ?core.PayloadKind,
    origin: ?core.SourceOrigin,
) !void {
    if (state.file_inputs) |inputs| try inputs.record(state.asset_base_dir, requested, .file);
    const resolved = try resolveAssetPath(state.allocator, state.asset_base_dir, requested);
    var resolved_owned = true;
    defer if (resolved_owned) state.allocator.free(resolved);
    if (!try fs_utils.fileExists(state.allocator, resolved)) {
        const requested_path = try state.allocator.dupe(u8, requested);
        resolved_owned = false;
        try state.addValidationDiagnostic(.@"error", page_id, object_id, origin, .{
            .asset_not_found = .{
                .requested_path = requested_path,
                .resolved_path = resolved,
                .payload_kind = payload_kind,
            },
        });
        return;
    }
}

const resolveAssetPath = utils.fs.resolveAssetPath;

fn evalSelectCall(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
) anyerror!core.Value {
    const state = evaluation.state;
    const functions = evaluation.functions;
    var base = try evalExpr(evaluation, page_id, scope, env, current_origin, call.args.items[0]);
    defer base.deinit(state.allocator);
    if (call.type_args.items.len != 0) {
        if (call.type_args.items.len != 1 or call.args.items.len != 1) return error.InvalidArity;
        return .{ .selection = try state.selectTypedPlacements(state.allocator, base, call.type_args.items[0]) };
    }
    if (call.args.items.len < 2) return error.InvalidArity;
    const op_name = try evalCallStringArg(evaluation, page_id, scope, env, current_origin, call, 1);
    const sema = SemanticEnv.init(null, null, functions);
    const descriptor = sema.query(op_name) orelse {
        try reportUnknownQuery(state, op_name, current_origin);
        return error.UnknownQuery;
    };
    registry.validateQueryArity(descriptor, call.args.items.len) catch |err| {
        if (err == error.InvalidArity) try validateFixedArity(state, call.args.items.len, descriptor.arity, current_origin);
        return err;
    };
    try value_contracts.ensureValueConformsToType(state, null, base, descriptor.input_type, current_origin, .UnmatchedInputType);
    switch (descriptor.op) {
        .self_placement => {
            return try state.select(state.allocator, base, core.Query.selfPlacement());
        },
        .previous_page => {
            return try state.select(state.allocator, base, core.Query.previousPage());
        },
        .document_pages => {
            return try state.select(state.allocator, base, core.Query.documentPages());
        },
    }
}

fn validateFixedArity(state: *core.DocumentState, actual: usize, expected: usize, origin: core.SourceOrigin) !void {
    if (actual != expected) {
        try reportLowerDiagnostic(state, .{
            .err = error.InvalidArity,
            .origin = origin,
            .data = .{ .invalid_arity = .{ .actual = actual, .min = expected, .max = expected } },
        });
        return error.InvalidArity;
    }
}

fn validateUserFunctionArity(state: *core.DocumentState, actual: usize, func: FunctionDecl, origin: core.SourceOrigin) !void {
    const range = eval_functions.arity(func);
    if (actual < range.min or actual > range.max) {
        try reportLowerDiagnostic(state, .{
            .err = error.InvalidArity,
            .origin = origin,
            .data = .{ .invalid_arity = .{ .actual = actual, .min = range.min, .max = range.max } },
        });
        return error.InvalidArity;
    }
}

fn validateArityRange(state: *core.DocumentState, actual: usize, min: usize, max: usize, origin: core.SourceOrigin) !void {
    if (actual < min or actual > max) {
        try reportLowerDiagnostic(state, .{
            .err = error.InvalidArity,
            .origin = origin,
            .data = .{ .invalid_arity = .{ .actual = actual, .min = min, .max = max } },
        });
        return error.InvalidArity;
    }
}

fn bindFunctionArgument(
    state: *core.DocumentState,
    page_id: core.NodeId,
    local_env: *Environment,
    param: ast.ParamDecl,
    current_origin: core.SourceOrigin,
    binding: Binding,
) !void {
    value_contracts.ensureValueConformsToType(state, page_id, binding.value, param.ty, current_origin, .UnmatchedArgumentType) catch |err| {
        var owned = binding;
        owned.deinit(state.allocator);
        return err;
    };
    try local_env.put(param.name, binding);
}

fn bindUserFunctionValueArgs(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    local_env: *Environment,
    module_id: core.SourceModuleId,
    func: FunctionDecl,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) !void {
    const state = evaluation.state;
    try validateUserFunctionArity(state, args.len, func, current_origin);
    for (func.params.items, 0..) |param, index| {
        const binding: Binding = if (index < args.len)
            .{ .value = args[index], .owned = false }
        else blk: {
            const previous_module_id = evaluation.module_id;
            evaluation.module_id = module_id;
            defer evaluation.module_id = previous_module_id;
            break :blk try evalArgument(evaluation, page_id, scope, local_env, current_origin, (param.default_value orelse return error.InvalidArity).*);
        };
        try bindFunctionArgument(state, page_id, local_env, param, current_origin, binding);
    }
}

fn resolveValueString(value: core.Value) ![]const u8 {
    return eval_value.string(value);
}

fn resolveValueNumber(value: core.Value) !f32 {
    return eval_value.number(value);
}

fn resolveValueBoolean(value: core.Value) !bool {
    return eval_value.boolean(value);
}

fn resolveValueObjectId(value: core.Value) !core.NodeId {
    return switch (value) {
        .object => |id| id,
        else => return error.ExpectedObject,
    };
}

fn evalCallArg(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    index: usize,
) anyerror!core.Value {
    return try evalExpr(evaluation, page_id, scope, env, current_origin, call.args.items[index]);
}

fn evalCallStringArg(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    index: usize,
) anyerror![]const u8 {
    return try resolveValueString(try evalCallArg(evaluation, page_id, scope, env, current_origin, call, index));
}

fn evalCallNumberArg(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    index: usize,
) anyerror!f32 {
    return try resolveValueNumber(try evalCallArg(evaluation, page_id, scope, env, current_origin, call, index));
}

fn evalCallObjectArg(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    current_origin: core.SourceOrigin,
    call: CallExpr,
    index: usize,
) anyerror!core.NodeId {
    return try resolveValueObjectId(try evalCallArg(evaluation, page_id, scope, env, current_origin, call, index));
}

fn singleConstraintSet(state: *core.DocumentState, constraint: core.Constraint) !core.ConstraintSet {
    var bundle = core.ConstraintSet.init();
    errdefer bundle.deinit(state.allocator);
    try bundle.items.append(state.allocator, constraint);
    return bundle;
}

/// The dynamic semantics of `target == source` on layout geometry, after
/// static typing has accepted the operands (see `analysis/infer.zig`).
/// A position relation keeps both anchors; a dimension relation constrains the
/// target's end anchor against its start anchor, optionally scaled by another
/// node's extent.
fn relationConstraint(state: *core.DocumentState, target: core.Value, source: core.Value, origin: core.SourceOrigin) !core.Constraint {
    switch (target) {
        .anchor => |anchor| {
            const source_anchor = switch (source) {
                .anchor => |value| value,
                else => return error.InvalidConstraint,
            };
            const node = switch (anchor) {
                .page => return error.PageCannotBeConstraintTarget,
                .node => |node| node,
            };
            const endpoint = switch (source_anchor) {
                .page => |page| page.anchor,
                .node => |source_node| source_node.anchor,
            };
            if (core.anchorAxis(node.anchor) != core.anchorAxis(endpoint)) return error.ConstraintAxisMismatch;
            const constraint_source = source_anchor.toConstraintSource();
            return .{
                .target_node = node.node_id,
                .target_anchor = node.anchor,
                .source = constraint_source,
                .offset = try finiteOffset(state, source_anchor.offset() - anchor.offset(), origin),
                .origin = origin,
                .role = core.constraintRoleForRelation(node.node_id, node.anchor, constraint_source),
                .page_id = if (source_anchor == .page) source_anchor.page.page_id else null,
            };
        },
        .dimension => |dimension| {
            if (dimension.page) return error.PageCannotBeConstraintTarget;
            if (dimension.scale == 0) return error.DegenerateDimensionConstraint;
            const target_anchor: core.Anchor = if (dimension.axis == .horizontal) .right else .top;
            const start_anchor: core.Anchor = if (dimension.axis == .horizontal) .left else .bottom;
            var constraint = core.Constraint{
                .target_node = dimension.node_id,
                .target_anchor = target_anchor,
                .source = .{ .node = .{ .node_id = dimension.node_id, .anchor = start_anchor } },
                .offset = 0,
                .origin = origin,
                .role = .size,
            };
            // scale * extent + offset == rhs, solved for the target extent.
            switch (source) {
                .number => |number| constraint.offset = try finiteOffset(state, (number - dimension.offset) / dimension.scale, origin),
                .dimension => |extent| {
                    if (extent.axis != dimension.axis) return error.ConstraintAxisMismatch;
                    if (!extent.page and extent.node_id == dimension.node_id) return error.SelfDimensionConstraint;
                    constraint.offset = try finiteOffset(state, (extent.offset - dimension.offset) / dimension.scale, origin);
                    constraint.source_extent_factor = try finiteOffset(state, extent.scale / dimension.scale, origin);
                    constraint.extent_node = extent.node_id;
                    if (extent.page) constraint.page_id = extent.node_id;
                },
                else => return error.InvalidConstraint,
            }
            return constraint;
        },
        else => return error.InvalidConstraint,
    }
}

fn finiteOffset(state: *core.DocumentState, value: f32, origin: core.SourceOrigin) !f32 {
    if (std.math.isFinite(value)) return value;
    try reportNonFiniteNumber(state, origin);
    return error.DiagnosticsFailed;
}

/// A constraint is registered on the page of its target placement. Its
/// source, a page anchor or extent, and any scaling placement must belong to
/// that page as well.
fn constraintPage(state: *core.DocumentState, rule: core.Constraint, origin: core.SourceOrigin) !core.NodeId {
    const page_id = placementPage(state, rule.target_node) orelse return error.ExpectedObject;
    var other: ?core.NodeId = rule.page_id;
    if (other == null or other.? == page_id) other = switch (rule.source) {
        .page => null,
        .node => |source| placementPage(state, source.node_id),
    };
    if (other == null or other.? == page_id) if (rule.extent_node) |extent| {
        const node = state.getNode(extent) orelse return error.UnknownNode;
        other = if (node.kind == .page) extent else placementPage(state, extent);
    };
    if (other) |found| if (found != page_id) {
        const message = try std.fmt.allocPrint(state.allocator, "constraint endpoints belong to page {d} and page {d}; relate placements on one page", .{ state.pageIndexOf(page_id), state.pageIndexOf(found) });
        try state.addValidationDiagnostic(.@"error", page_id, rule.target_node, origin, .{
            .user_report = .{ .code = "ConstraintAcrossPages", .message = message },
        });
        return error.DiagnosticsFailed;
    };
    return page_id;
}

fn placementPage(state: *core.DocumentState, node_id: core.NodeId) ?core.NodeId {
    const node = state.getNode(node_id) orelse return null;
    const placement = node.placement orelse return null;
    return placement.page_id;
}

fn registerConstraints(evaluation: *EvalContext, rules: []const core.Constraint, origin: core.SourceOrigin) !void {
    const state = evaluation.state;
    const pages = try state.allocator.alloc(core.NodeId, rules.len);
    defer state.allocator.free(pages);
    for (rules, pages) |rule, *page| page.* = try constraintPage(state, rule, origin);
    try state.constraints.active.ensureUnusedCapacity(state.allocator, rules.len);
    for (rules, pages) |rule, page_id| {
        var registered = rule;
        registered.page_id = page_id;
        registered.scope_depth = evaluation.frames.depth;
        registered.origin = origin;
        state.constraints.active.appendAssumeCapacity(registered);
    }
}

/// `~!~ member [== source]` releases the member's update slot in this scope
/// and optionally registers the replacement relation.
fn updateConstraint(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    env: *Environment,
    origin: core.SourceOrigin,
    decl: ast.ConstraintDecl,
) !void {
    const state = evaluation.state;
    var target = try evalExpr(evaluation, page_id, scope, env, origin, decl.expr);
    defer target.deinit(state.allocator);
    const slot: struct { node_id: core.NodeId, anchor: core.Anchor, role: core.ConstraintRole } = switch (target) {
        .anchor => |anchor| switch (anchor) {
            .page => return error.PageCannotBeConstraintTarget,
            .node => |node| .{ .node_id = node.node_id, .anchor = node.anchor, .role = .position },
        },
        .dimension => |dimension| blk: {
            if (dimension.page) return error.PageCannotBeConstraintTarget;
            break :blk .{ .node_id = dimension.node_id, .anchor = if (dimension.axis == .horizontal) .right else .top, .role = .size };
        },
        else => return error.InvalidConstraint,
    };
    var replacement: ?core.Constraint = null;
    if (decl.replacement) |expr| {
        var source = try evalExpr(evaluation, page_id, scope, env, origin, expr);
        defer source.deinit(state.allocator);
        var rule = try relationConstraint(state, target, source, origin);
        rule.page_id = try constraintPage(state, rule, origin);
        replacement = rule;
    }
    const role = if (replacement) |rule| rule.role else slot.role;
    try state.constraints.addUpdateReplacing(state.allocator, slot.node_id, slot.anchor, role, evaluation.frames.depth, replacement, origin);
}

fn writeNodeFieldValue(
    state: *core.DocumentState,
    node_id: core.NodeId,
    field_name: []const u8,
    value: core.Value,
    origin: core.SourceOrigin,
    scope_depth: u32,
) !void {
    state.setNodeFieldValueWithOrigin(node_id, field_name, value, scope_depth, origin) catch |err| switch (err) {
        error.DuplicatePropertyDefinition => {
            try reportDuplicatePropertyDefinition(state, origin, node_id, field_name);
            return err;
        },
        else => return err,
    };
}

fn isPropertyTargetValue(value: core.Value) bool {
    return switch (value) {
        .document, .page, .object, .selection => true,
        else => false,
    };
}

fn writePropertyPath(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    base: core.Value,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    const state = evaluation.state;
    if (path.len == 0) return;
    var current = try base.clone(state.allocator);
    defer current.deinit(state.allocator);

    var path_index: usize = 0;
    while (!isPropertyTargetValue(current)) {
        if (path_index >= path.len) return error.ExpectedObject;
        const next = try evalMemberValue(state, current, path[path_index].name);
        current.deinit(state.allocator);
        current = next;
        path_index += 1;
    }

    try writePropertyPathToTarget(evaluation, page_id, scope, origin, current, path[path_index..], value);
}

fn writePropertyPathToTarget(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    target: core.Value,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    if (path.len == 0) return error.ExpectedObject;
    switch (target) {
        .document => |id| try writePropertyPathToNode(evaluation, page_id, scope, origin, id, path, value),
        .page => |id| try writePropertyPathToNode(evaluation, page_id, scope, origin, id, path, value),
        .object => |id| try writePropertyPathToNode(evaluation, page_id, scope, origin, id, path, value),
        .selection => |selection| {
            if (selection.item_tag != .object) return error.InvalidSelectionItemType;
            for (selection.ids.items) |id| {
                try writePropertyPathToNode(evaluation, page_id, scope, origin, id, path, value);
            }
        },
        else => return error.ExpectedObject,
    }
}

fn writePropertyPathToNode(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    node_id: core.NodeId,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    const state = evaluation.state;
    const functions = evaluation.functions;
    if (path.len == 0) return error.ExpectedObject;
    const property_name = path[0].name;
    if (path.len == 1) {
        try writeNodeFieldValue(state, node_id, property_name, value, origin, evaluation.frames.depth);
        return;
    }

    const path_text = try ast.formatRecordPath(state.allocator, path);
    defer state.allocator.free(path_text);
    if (state.conflictingPropertyDefinition(node_id, path_text) != null) {
        try reportDuplicatePropertyDefinition(state, origin, node_id, path_text);
        return error.DuplicatePropertyDefinition;
    }
    const node = state.getNode(node_id) orelse return error.UnknownNode;
    const sema = SemanticEnv.init(state, evaluation.declarations, functions).forModule(evaluation.module_id);
    if (node.kind != .document and node.kind != .page) return error.InvalidType;
    const field_type = (sema.settingsField(property_name) orelse return error.InvalidType).value_type;
    if (field_type.kind != .record) return error.InvalidValueTag;
    var record = core.Value{ .record = try materializePropertyRecord(evaluation, page_id, scope, origin, node, property_name, field_type) };
    defer record.deinit(state.allocator);

    var value_copy = try value.clone(state.allocator);
    var value_moved = false;
    defer if (!value_moved) value_copy.deinit(state.allocator);
    updateRecordFieldPath(state.allocator, &record, path[1..], value_copy) catch |err| switch (err) {
        error.InvalidValueTag => {
            try reportRecordUpdateError(state, origin, "InvalidValueUpdatePath", "'{s}' does not resolve to a nested value with fields", .{path_text});
            return err;
        },
        error.UnknownField => {
            try reportRecordUpdateError(state, origin, "MissingField", "value update path '{s}' is not present at runtime", .{path_text});
            return err;
        },
        else => return err,
    };
    value_moved = true;
    state.defineNodeFieldPath(node_id, property_name, path_text, record, evaluation.frames.depth, origin) catch |err| switch (err) {
        error.DuplicatePropertyDefinition => {
            try reportDuplicatePropertyDefinition(state, origin, node_id, path_text);
            return err;
        },
        else => return err,
    };
}

fn executeStatement(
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

fn addValueObjectSources(
    state: *core.DocumentState,
    page_id: core.NodeId,
    module_id: core.SourceModuleId,
    path: []const u8,
    binding_base: ?[]const u8,
    span: ast.Span,
    value: core.Value,
) !void {
    switch (value) {
        .object => |node_id| try state.addObjectSource(node_id, page_id, module_id, path, binding_base, span),
        .record => |record| {
            for (record.fields.items) |field| {
                const field_path = if (path.len == 0)
                    try std.fmt.allocPrint(state.allocator, ".{s}", .{field.name})
                else
                    try std.fmt.allocPrint(state.allocator, "{s}.{s}", .{ path, field.name });
                defer state.allocator.free(field_path);
                try addValueObjectSources(state, page_id, module_id, field_path, binding_base, span, field.value);
            }
        },
        else => {},
    }
}

fn invokeFunctionRef(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    function: core.FunctionRef,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) anyerror!core.Value {
    const state = evaluation.state;
    const functions = evaluation.functions;
    if (function.closure_id) |closure_id| {
        return try invokeClosureValues(evaluation, page_id, scope, function.module_id, closure_id, current_origin, args);
    }
    const sema = SemanticEnv.init(state, evaluation.declarations, functions).forModule(function.module_id);
    const resolved = (try resolvedFunction(evaluation, &sema, ast.CallableName.bare(function.name))) orelse {
        try reportUnknownFunction(state, function.name, current_origin);
        return error.UnknownFunction;
    };
    return try invokeUserFunctionValues(evaluation, page_id, scope, resolved.module_id, resolved.decl, current_origin, args);
}

fn invokeClosureValues(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    module_id: core.SourceModuleId,
    closure_id: usize,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) anyerror!core.Value {
    const state = evaluation.state;
    const closures = &evaluation.closures;
    const closure = closures.get(closure_id) orelse {
        try reportUnknownFunction(state, "#lambda", current_origin);
        return error.UnknownFunction;
    };
    try validateFixedArity(state, args.len, closure.lambda.params.items.len, current_origin);

    const frame = try enterCall(evaluation, module_id, current_origin, &closure.env);
    defer leaveCall(evaluation, frame);
    const local_env = &frame.environment;
    for (closure.lambda.params.items, 0..) |param, index| {
        const value = args[index];
        try value_contracts.ensureValueConformsToType(state, page_id, value, param.ty, current_origin, .UnmatchedArgumentType);
        try local_env.putBorrowed(param.name, value);
    }
    const start_node_count = state.nodeCount();
    var value = try evalExpr(evaluation, page_id, scope, local_env, current_origin, closure.lambda.body.*);
    errdefer value.deinit(state.allocator);
    try state.markCreatedObjectOrigins(start_node_count, current_origin);
    return value;
}

fn invokeUserFunctionValues(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    module_id: core.SourceModuleId,
    func: FunctionDecl,
    current_origin: core.SourceOrigin,
    args: []const core.Value,
) anyerror!core.Value {
    const state = evaluation.state;
    const frame = try enterCall(evaluation, module_id, current_origin, null);
    defer leaveCall(evaluation, frame);
    const local_env = &frame.environment;
    const start_node_count = state.nodeCount();
    try bindUserFunctionValueArgs(evaluation, page_id, scope, local_env, module_id, func, current_origin, args);
    for (func.statements.items) |inner| {
        const flow = try executeStatement(evaluation, page_id, scope, local_env, inner);
        switch (flow) {
            .none => {},
            .returned => |result| {
                var value = result;
                errdefer value.deinit(state.allocator);
                try value_contracts.ensureValueConformsToType(state, page_id, value, func.result_type, current_origin, .UnmatchedReturnType);
                try state.markCreatedObjectOrigins(start_node_count, current_origin);
                return value;
            },
        }
    }

    if (func.result_type.kind == .void) {
        try state.markCreatedObjectOrigins(start_node_count, current_origin);
        return .{ .void = {} };
    }
    return error.FunctionDidNotReturnValue;
}
