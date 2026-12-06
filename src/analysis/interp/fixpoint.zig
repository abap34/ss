//! The analysis passes over one source generation. Each pass is the same
//! interpreter applied to different roots:
//!
//! - declarations: every function and constant without a caller, for
//!   termination, placement effects and the current-page capability;
//! - displays: every declared display with an unknown receiver, for purity;
//! - roots: the statements of the execution graph's blocks. Discovery joins
//!   scheduled binding values and display inputs to a fixed point, then a
//!   closed pass checks every call and dereference and summarizes each
//!   statement's accesses for scheduling.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const profile = @import("utils").profile;

const semantic_env = @import("../../language/env.zig");
const limits = @import("../../language/limits.zig");
const scheduled_bindings = @import("../scheduled_bindings.zig");
const domain = @import("domain.zig");
const access_api = @import("access.zig");
const interpreter = @import("interpreter.zig");
const transfer = @import("transfer.zig");

const SemanticEnv = semantic_env.SemanticEnv;
const Interpreter = interpreter.Interpreter;
const Env = interpreter.Env;
const Value = domain.Value;
const AccessSummary = access_api.AccessSummary;

/// A document or page block of the execution graph.
pub const Block = struct {
    module: *const core.SourceModule,
    statements: []const ast.Statement,
    /// The graph page of a page block.
    page: ?domain.PageId = null,
    /// The module page a page block comes from.
    page_index: ?usize = null,
};

/// Check every declaration without a caller.
pub fn checkDeclarations(allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv) !void {
    // These checks share no facts. Release each one's temporary store before
    // starting the next.
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var self = Interpreter.init(arena.allocator(), allocator, state, sema, .declarations);
        try declarations(&self);
        try settingsDefaults(&self);
    }
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var self = Interpreter.init(arena.allocator(), allocator, state, sema, .declarations);
        try declaredDisplays(&self);
    }
}

fn declarations(self: *Interpreter) !void {
    var constants = self.state.constants.declarations.iterator();
    while (constants.next()) |entry| {
        _ = try self.constant(.{ .key = entry.key_ptr.*, .module_id = entry.key_ptr.module_id, .decl = entry.value_ptr.* });
    }
    var defaults = self.sema.functions.iterator();
    while (defaults.next()) |entry| try parameterDefaults(self, entry.key_ptr.*, entry.value_ptr.*);
    var functions = self.sema.functions.iterator();
    while (functions.next()) |entry| {
        const func = entry.value_ptr.*;
        var env = Env.init(self.allocator);
        for (func.params.items) |param| try env.put(param.name, Value.unknownValue(self.allocator));
        _ = try self.enter(.{ .function = entry.key_ptr.* }, env, func);
    }
    try placementMarkers(self);
}

/// Default arguments are computations without a name, so they cannot be
/// marked with '!' and may not place objects.
fn parameterDefaults(self: *Interpreter, key: core.FunctionKey, func: ast.FunctionDecl) !void {
    const previous = self.withModule(key.module_id);
    defer self.sema = previous;
    var env = Env.init(self.allocator);
    for (func.params.items) |param| {
        if (param.default_value) |default| try placementFreeDefault(self, key.module_id, func, param, default.*, &env);
        // Later defaults see earlier parameters.
        try env.put(param.name, Value.unknownValue(self.allocator));
    }
}

fn placementFreeDefault(self: *Interpreter, module_id: core.SourceModuleId, func: ast.FunctionDecl, param: ast.ParamDecl, default: ast.Expr, env: *const Env) !void {
    const frame_index = self.effect_frames.items.len;
    try self.effect_frames.append(self.allocator, .{});
    defer _ = self.effect_frames.pop();
    const origin = self.state.sourceOrigin(module_id, param.name_span orelse func.span);
    self.current_origin = origin;
    _ = try self.expr(default, env);
    if (!self.effect_frames.items[frame_index].places()) return;
    try self.state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{ .code = "PlacementInDefault", .message = try std.fmt.allocPrint(self.state.allocator, "the default of parameter '{s}' of '{s}' places objects; pass the placement as an argument instead", .{ param.name, func.name }) },
    });
    return error.DiagnosticsFailed;
}

/// A name ends in '!' only if the function places objects itself. Applying
/// a function value with unknown candidates may place, so it satisfies the
/// marker; applying a callback parameter does not.
fn placementMarkers(self: *Interpreter) !void {
    var invalid = false;
    var reported = std.AutoHashMap(struct { core.SourceModuleId, usize }, void).init(self.allocator);
    var functions = self.sema.functions.iterator();
    while (functions.next()) |entry| {
        const key = entry.key_ptr.*;
        const func = entry.value_ptr.*;
        if (!std.mem.endsWith(u8, func.name, "!")) continue;
        if (self.own_placements.contains(key) or self.unknown_placements.contains(key)) continue;
        if (placesInAnyInstance(self, key, func)) continue;
        const slot = try reported.getOrPut(.{ key.module_id, func.span.start });
        if (slot.found_existing) continue;
        try self.state.addValidationDiagnostic(.@"error", null, null, self.state.sourceOrigin(key.module_id, func.name_span orelse func.span), .{
            .user_report = .{ .code = "UnusedPlacementMarker", .message = try std.fmt.allocPrint(self.state.allocator, "function '{s}' never places objects itself; remove '!' from its name (applying a callback it receives is its caller's placement)", .{func.name}) },
        });
        invalid = true;
    }
    if (invalid) return error.DiagnosticsFailed;
}

/// The instances of a generic declaration share its name and marker.
fn placesInAnyInstance(self: *Interpreter, key: core.FunctionKey, func: ast.FunctionDecl) bool {
    var functions = self.sema.functions.iterator();
    while (functions.next()) |entry| {
        const other = entry.key_ptr.*;
        if (other.module_id != key.module_id or entry.value_ptr.span.start != func.span.start or !std.mem.eql(u8, entry.value_ptr.name, func.name)) continue;
        if (self.own_placements.contains(other) or self.unknown_placements.contains(other)) return true;
    }
    return false;
}

/// Settings defaults are evaluated once in document scope before any
/// execution unit, so they can neither use the current page nor place.
fn settingsDefaults(self: *Interpreter) !void {
    const id = self.state.declaration_index.settingsId() orelse return;
    const record = self.state.declaration_index.record(id) orelse return;
    const previous = self.withModule(id.module_id);
    defer self.sema = previous;
    self.scope = .document;
    self.variable_scope = .{ .document = id.module_id };
    defer self.scope = .open;
    for (record.decl.fields.items) |field| {
        const default = field.default_value orelse continue;
        const origin = self.state.sourceOrigin(id.module_id, field.span);
        self.current_origin = origin;
        const frame_index = self.effect_frames.items.len;
        try self.effect_frames.append(self.allocator, .{});
        defer _ = self.effect_frames.pop();
        self.scope_frames = frame_index;
        const env = Env.init(self.allocator);
        _ = try self.expr(default.*, &env);
        if (self.effect_frames.items[frame_index].places()) {
            try self.state.addValidationDiagnostic(.@"error", null, null, origin, .{
                .user_report = .{ .code = "InvalidSettingDefault", .message = try std.fmt.allocPrint(self.state.allocator, "the default of setting '{s}' must not place objects; it is evaluated once before the document runs", .{field.name}) },
            });
            return error.DiagnosticsFailed;
        }
    }
}

fn declaredDisplays(self: *Interpreter) !void {
    const measure_start = profile.start();
    defer profile.recordAnalysis(.semantics_displays, measure_start);
    self.checking_display = true;
    self.scope = .page;
    var functions = self.sema.functions.iterator();
    while (functions.next()) |entry| {
        const func = entry.value_ptr.*;
        if (!func.isDisplay()) continue;
        var env = Env.init(self.allocator);
        for (func.params.items) |param| try env.put(param.name, Value.unknownValue(self.allocator));
        _ = try self.enter(.{ .function = entry.key_ptr.* }, env, func);
    }
}

/// The access summary of every statement of the roots, in block order.
pub const Roots = struct {
    /// Statement summaries of each block, owned by the caller's allocator.
    statements: []const []AccessSummary,
};

pub const RootOptions = struct {
    /// Owns the summaries and the resource names they contain.
    allocator: std.mem.Allocator,
    strings: std.mem.Allocator,
};

/// Analyze the statements of `blocks` as the evaluator runs them.
pub fn analyzeRoots(allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv, blocks: []const Block, options: RootOptions) !Roots {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var self = Interpreter.init(arena.allocator(), allocator, state, sema, .discovery);
    self.strings = options.strings;
    try preparePages(&self, blocks);
    try self.bindings.allocate(state.scheduled_bindings.items.len);
    if (state.scheduled_bindings.items.len != 0 or state.displays.call_targets.count() != 0 or state.displays.adoptions.count() != 0) {
        try discover(&self, blocks);
    }
    self.mode = .roots;
    clearPass(&self);
    const statements = try options.allocator.alloc([]AccessSummary, blocks.len);
    var built: usize = 0;
    errdefer {
        for (statements[0..built]) |summaries| {
            for (summaries) |*summary| summary.deinit();
            options.allocator.free(summaries);
        }
        options.allocator.free(statements);
    }
    for (blocks, statements) |block, *summaries| {
        summaries.* = try options.allocator.alloc(AccessSummary, block.statements.len);
        var count: usize = 0;
        errdefer {
            for (summaries.*[0..count]) |*summary| summary.deinit();
            options.allocator.free(summaries.*);
        }
        var root = try enterBlock(&self, block);
        defer root.leave();
        for (block.statements, 0..) |stmt, index| {
            const summary = try self.statement(stmt, &root.env);
            summaries.*[index] = try summary.clone(options.allocator);
            count += 1;
        }
        built += 1;
    }
    return .{ .statements = statements };
}

/// The access summary of a statement nested in a root statement or in a
/// function body, for a dependency query.
pub fn inspectStatement(allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv, blocks: []const Block, target: Inspection, strings: std.mem.Allocator) !?AccessSummary {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var self = Interpreter.init(arena.allocator(), allocator, state, sema, .discovery);
    self.strings = strings;
    try preparePages(&self, blocks);
    try self.bindings.allocate(state.scheduled_bindings.items.len);
    try discover(&self, blocks);
    self.probe = .{ .module_id = target.module_id, .span = target.span };
    switch (target.context) {
        .root => |root_index| {
            self.mode = .roots;
            clearPass(&self);
            const block = blocks[root_index.block];
            var root = try enterBlock(&self, block);
            defer root.leave();
            _ = try self.statement(block.statements[root_index.statement], &root.env);
        },
        .function => |key| {
            self.mode = .declarations;
            clearPass(&self);
            const func = state.functions.get(key) orelse return null;
            var env = Env.init(self.allocator);
            for (func.params.items) |param| try env.put(param.name, try self.typeValue(param.ty, 0));
            _ = try self.enter(.{ .function = key }, env, func);
        },
    }
    const found = self.probe.?.found orelse return null;
    return try found.clone(allocator);
}

pub const Inspection = struct {
    module_id: core.SourceModuleId,
    span: ast.Span,
    context: union(enum) {
        root: struct { block: usize, statement: usize },
        function: core.FunctionKey,
    },
};

fn preparePages(self: *Interpreter, blocks: []const Block) !void {
    for (blocks) |block| {
        const page = block.page orelse continue;
        const slot = try self.page_ids.getOrPut(self.allocator, .{ .module_id = block.module.id, .index = block.page_index.? });
        // The same syntax may be composed more than once; keep such references open.
        slot.value_ptr.* = if (slot.found_existing) null else page;
    }
}

fn clearPass(self: *Interpreter) void {
    self.activations.clearRetainingCapacity();
    self.const_values.clearRetainingCapacity();
}

const RootScope = struct {
    self: *Interpreter,
    env: Env,
    sema: SemanticEnv,

    fn leave(root: *RootScope) void {
        const self = root.self;
        self.sema = root.sema;
        self.scope = .open;
        self.current_page = null;
        self.variable_scope = .any;
    }
};

fn enterBlock(self: *Interpreter, block: Block) !RootScope {
    const root = RootScope{ .self = self, .env = Env.init(self.allocator), .sema = self.withModule(block.module.id) };
    var result = root;
    const scope = try self.allocator.create(scheduled_bindings.Scope);
    // Document statements of a module share one set of variables.
    scope.* = try scheduled_bindings.scopeFor(self.allocator, if (block.page != null) block.statements else block.module.syntax.document_statements.items);
    result.env.scheduled = scope;
    self.scope = if (block.page != null) .page else .document;
    self.current_page = block.page;
    self.variable_scope = if (block.page) |page| .{ .page = page } else .{ .document = block.module.id };
    return result;
}

// Queries start with no candidates. Join immutable inputs to a fixed point,
// then check executed calls strictly; discovery never licenses an unknown call.
fn discover(self: *Interpreter, blocks: []const Block) !void {
    const measure_start = profile.start();
    defer profile.recordAnalysis(.semantics_placement_inputs, measure_start);
    self.mode = .discovery;
    for (0..limits.max_fixpoint_rounds) |_| {
        self.inputs_changed = false;
        self.bindings.beginPass();
        clearPass(self);
        for (blocks) |block| {
            var root = try enterBlock(self, block);
            defer root.leave();
            for (block.statements) |stmt| _ = try self.statement(stmt, &root.env);
        }
        try propagateBindingValues(self);
        if (!self.inputs_changed) {
            if (self.inputs_complete) return;
            // Only a converged producer set can prove a selection empty.
            // Propagate that fact through the same binding worklist before
            // validating executed calls and dereferences.
            self.inputs_complete = true;
        }
    }
    return placementInputLimit(self);
}

fn placementInputLimit(self: *Interpreter) anyerror {
    return self.analysisLimit(null, "cannot establish a finite set of function candidates in placement inputs");
}

fn propagateBindingValues(self: *Interpreter) !void {
    // Bound growth of genuinely recursive abstract values without imposing
    // a depth limit on a finite chain of independent execution units.
    const limit = limits.max_fixpoint_rounds *| self.bindings.entries.len;
    var steps: usize = 0;
    while (self.bindings.next()) |id| {
        if (steps >= limit) return placementInputLimit(self);
        steps += 1;
        try self.state.checkAnalysisCanceled();
        const target = self.state.scheduled_bindings.items[id];
        const previous = self.withModule(target.module_id);
        defer self.sema = previous;
        self.current_origin = self.state.sourceOrigin(target.module_id, target.name_span orelse .{ .start = 0, .end = 0 });
        const value = try transfer.bindingValue(self, id, &self.bindings.entries[id].environment.?);
        if (try self.bindings.publish(id, value)) self.inputs_changed = true;
    }
}
