//! The abstract interpreter shared by every static check of execution: one
//! value domain (`domain.zig`), one transfer function per construct
//! (`transfer.zig`, `primitives.zig`) and one memo of activations. An
//! activation's summary is its returned value, the resources it accesses
//! (`access.zig`) and its effects on the dynamic context: placing values,
//! itself or through callbacks it received, and requiring the current page.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const registry = @import("../../language/registry.zig");
const arguments_api = @import("../../language/arguments.zig");
const semantic_env = @import("../../language/env.zig");
const limits = @import("../../language/limits.zig");
const captures = @import("../captures.zig");
const domain = @import("domain.zig");
const access_api = @import("access.zig");
const keys_api = @import("keys.zig");
const closures_api = @import("closures.zig");
const transfer = @import("transfer.zig");
const primitives = @import("primitives.zig");

const SemanticEnv = semantic_env.SemanticEnv;
pub const Value = domain.Value;
pub const Label = domain.Label;
pub const LabelMap = domain.LabelMap;
pub const AccessSummary = access_api.AccessSummary;
pub const Resource = access_api.Resource;
pub const Env = keys_api.Env;
pub const PageId = domain.PageId;

/// The value of an expression and the resources evaluating it accesses.
pub const Fact = struct {
    value: Value,
    access: AccessSummary,
    /// The setting read by a member access, for fallback guards.
    property: ?PropertyRead = null,

    pub fn of(self: *const Interpreter, value: Value) Fact {
        return .{ .value = value, .access = AccessSummary.init(self.allocator) };
    }
};

pub const PropertyRead = struct { owner: domain.Owner, key: []const u8 };

/// The dynamic scope of the root being analyzed. Page capability is a
/// static effect: an operation that requires the current page is rejected
/// when it is reachable from document scope.
pub const Scope = enum(u8) {
    /// Declarations analyzed without a caller.
    open,
    /// Document statements and constant initializers.
    document,
    /// Page statements and displays.
    page,
};

pub const Mode = enum {
    /// Open declarations: termination, placement effects and capabilities.
    declarations,
    /// Joins scheduled binding values and display inputs to a fixed point.
    discovery,
    /// Closed roots: every call and dereference must be resolved, and every
    /// statement is summarized for scheduling.
    roots,
};

const RootCall = struct {
    origin: ?core.SourceOrigin,
    name: []const u8,
};

/// The effects observed while one function or constant is active.
pub const EffectFrame = struct {
    function: ?core.FunctionKey = null,
    /// The activation places values itself, including through functions it
    /// calls, but not through function values it received as parameters.
    places_own: bool = false,
    /// It places values only by applying function values it received.
    places_forwarded: bool = false,
    /// It applies a function value whose candidates are unknown and which
    /// is not one of its parameters, so it may place values itself.
    may_place: bool = false,
    /// The activation evaluates an operation that requires the current page.
    needs_page: bool = false,
    parameter_functions: ?LabelMap = null,
    forwarding_depth: usize = 0,
    /// The module of the activated function or closure, and the source
    /// position of its caller when it was entered.
    module_id: ?core.SourceModuleId = null,
    entry_origin: ?core.SourceOrigin = null,

    pub fn places(self: EffectFrame) bool {
        return self.places_own or self.places_forwarded;
    }
};

pub const Summary = struct {
    value: Value,
    access: AccessSummary,
    places: bool,
    needs_page: bool,
    may_place: bool = false,
    /// It read an input that discovery may still grow.
    reads_inputs: bool = false,
};

const ActivationState = union(enum) { active, complete: Summary };

pub const TypedInput = struct { input: ast.Type, receiver: Value };

pub const Interpreter = struct {
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    sema: SemanticEnv,
    mode: Mode,
    keys: keys_api.Keys,
    activations: std.StringHashMap(ActivationState),
    effect_frames: std.ArrayList(EffectFrame) = .empty,
    const_visiting: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    const_values: ConstantMemo,
    /// Initializers as displays evaluate them, where a write is an error.
    display_const_values: ConstantMemo,
    closures: closures_api.Closures,
    capture_index: captures.Index,
    bindings: closures_api.Bindings,
    typed_inputs: std.ArrayList(TypedInput) = .empty,
    /// Pages of scheduled bindings, by module and page index.
    page_ids: std.AutoHashMapUnmanaged(PageKey, ?PageId) = .empty,
    inputs_changed: bool = false,
    inputs_complete: bool = false,
    /// Counts reads of the inputs discovery grows: scheduled binding values
    /// and display inputs. An evaluation that adds none has the same result
    /// in every round.
    input_reads: usize = 0,
    /// The current round of discovery.
    round: usize = 0,
    checking_display: bool = false,
    current_origin: ?core.SourceOrigin = null,
    current_page: ?PageId = null,
    /// The scope of scheduled variables and of the settings an operation
    /// defines for its caller.
    variable_scope: domain.PageScope = .any,
    call_depth: usize = 0,
    scope: Scope = .open,
    /// Frames from this index belong to the current root or constant.
    scope_frames: usize = 0,
    /// The outermost call of the current root outside named functions.
    root_call: ?RootCall = null,
    /// Function declarations whose open activation places values itself.
    own_placements: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    /// Function declarations whose open activation applies unknown functions.
    unknown_placements: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    /// Set by a call of a function-typed parameter of the innermost function
    /// just before its value is applied: a callback, not an unknown callee.
    applying_parameter: bool = false,
    /// A statement whose access summary a dependency query inspects.
    probe: ?Probe = null,
    /// Owns the setting names of resources, which outlive the pass.
    strings: std.mem.Allocator,
    type_values: transfer.TypeValues,
    record_defaults: std.AutoHashMap(*const ast.TypeDecl, transfer.RecordDefaults),
    /// The record types whose type values are being built, innermost last.
    expanding_records: std.ArrayList(core.NominalId) = .empty,

    const ConstantMemo = std.HashMap(core.FunctionKey, ConstantSummary, core.FunctionKeyContext, std.hash_map.default_max_load_percentage);
    const ConstantSummary = struct { summary: Summary, round: usize };

    pub const PageKey = struct { module_id: core.SourceModuleId, index: usize };
    pub const Probe = struct {
        module_id: core.SourceModuleId,
        span: ast.Span,
        found: ?AccessSummary = null,
    };

    pub fn init(allocator: std.mem.Allocator, key_allocator: std.mem.Allocator, state: *core.DocumentState, sema: *const SemanticEnv, mode: Mode) Interpreter {
        return .{
            .allocator = allocator,
            .state = state,
            .sema = sema.*,
            .mode = mode,
            .keys = .{ .allocator = allocator, .key_allocator = key_allocator },
            .activations = .init(allocator),
            .const_visiting = .init(allocator),
            .const_values = .init(allocator),
            .display_const_values = .init(allocator),
            .closures = .init(allocator),
            .capture_index = captures.Index.init(allocator),
            .bindings = .{ .allocator = allocator },
            .own_placements = .init(allocator),
            .unknown_placements = .init(allocator),
            .strings = allocator,
            .type_values = .init(allocator),
            .record_defaults = .init(allocator),
        };
    }

    // Transfer functions are defined with the constructs they interpret.
    pub const expr = transfer.expr;
    pub const statement = transfer.statement;
    pub const block = transfer.block;
    pub const memberValue = transfer.memberValue;
    pub const typeValue = transfer.typeValue;
    pub const primitive = primitives.call;

    pub fn discovering(self: *const Interpreter) bool {
        return self.mode == .discovery;
    }

    /// Calls and dereferences must have known targets.
    pub fn strict(self: *const Interpreter) bool {
        return self.mode == .roots;
    }

    /// Whether summaries record resources. Only closed roots are scheduled,
    /// and only a dependency query inspects other statements.
    pub fn tracksAccess(self: *const Interpreter) bool {
        return self.mode == .roots or self.probe != null;
    }

    pub fn emptyFact(self: *const Interpreter) Fact {
        return Fact.of(self, Value.init(self.allocator));
    }

    pub fn addRead(self: *const Interpreter, access: *AccessSummary, resource: Resource) !void {
        if (self.tracksAccess()) try access.addRead(resource);
    }

    pub fn addWrite(self: *const Interpreter, access: *AccessSummary, resource: Resource) !void {
        if (self.tracksAccess()) try access.addWrite(resource);
    }

    pub fn addSelectionRead(self: *const Interpreter, access: *AccessSummary, resource: Resource) !void {
        if (self.tracksAccess()) try access.addSelectionRead(resource);
    }

    pub fn sourceOrigin(self: *const Interpreter, span: ?ast.Span) ?core.SourceOrigin {
        return if (span) |value| self.state.sourceOrigin(self.sema.module_id, value) else self.current_origin;
    }

    pub fn withModule(self: *Interpreter, module_id: core.SourceModuleId) SemanticEnv {
        const previous = self.sema;
        self.sema = self.sema.forModule(module_id);
        return previous;
    }

    // Name resolution ---------------------------------------------------

    pub const Resolved = union(enum) {
        local: struct { value: Value, binding: ?u32 = null },
        constant: semantic_env.ResolvedConst,
        function: semantic_env.ResolvedFunction,
        primitive: registry.PrimitiveDescriptor,
        operator,
        unknown,
    };

    /// What a name occurrence denotes: the reference the checker recorded,
    /// read from the abstract environment when it is a lexical binding.
    /// Unchecked bodies, such as generic declarations, resolve by name.
    pub fn resolve(self: *Interpreter, name: ast.CallableName, id: ?u64, env: *const Env) !Resolved {
        if (id) |ref| if (self.state.resolved_references.get(ref)) |reference| return switch (reference) {
            .local => try self.local(name, env) orelse .unknown,
            .constant => |key| if (self.state.constants.declarations.get(key)) |decl|
                .{ .constant = .{ .key = key, .module_id = key.module_id, .decl = decl } }
            else
                .unknown,
            .function => |key| if (self.state.functions.get(key)) |decl|
                .{ .function = .{ .key = key, .module_id = key.module_id, .decl = decl } }
            else
                .unknown,
            .primitive => |op| .{ .primitive = registry.descriptorFor(@fromBackingInt(@intCast(op))) },
            .operator => .operator,
        };
        if (try self.local(name, env)) |value| return value;
        return switch (try self.sema.resolveValue(void, name, null)) {
            .local => .unknown,
            .constant => |resolved| .{ .constant = resolved },
            .function => |resolved| .{ .function = self.sema.instantiatedFunction(name) orelse resolved },
            .primitive => |descriptor| .{ .primitive = descriptor },
            .operator => .operator,
            .unknown => .unknown,
        };
    }

    fn local(self: *Interpreter, name: ast.CallableName, env: *const Env) !?Resolved {
        if (name.isQualified() or name.resolution != .lexical) return null;
        if (env.get(name.name)) |value| return .{ .local = .{ .value = value } };
        const scope = env.scheduled orelse return null;
        const id = scope.get(name.name) orelse return null;
        return .{ .local = .{ .value = try self.readBinding(id), .binding = id } };
    }

    /// The value of a scheduled binding, as far as discovery has grown it.
    pub fn readBinding(self: *Interpreter, id: u32) !Value {
        self.input_reads += 1;
        return self.bindings.read(id);
    }

    /// The scope a scheduled binding's variable resource lives in.
    pub fn bindingScope(self: *const Interpreter, id: u32) domain.PageScope {
        const binding = self.state.scheduled_bindings.items[id];
        const index = binding.page_index orelse return .{ .document = binding.module_id };
        const page = self.page_ids.get(.{ .module_id = binding.module_id, .index = index }) orelse return self.variable_scope;
        return if (page) |value| .{ .page = value } else self.variable_scope;
    }

    // Effects ------------------------------------------------------------

    pub fn recordPlacement(self: *Interpreter) !void {
        if (self.checking_display) return self.rejectDisplayWrite();
        // A function value has no placement effect until it is invoked. Apply
        // the same rule through named calls, closures, defaults and caches.
        for (self.effect_frames.items) |*frame| {
            if (frame.forwarding_depth != 0) {
                frame.places_forwarded = true;
            } else frame.places_own = true;
            const key = frame.function orelse continue;
            const function = self.sema.functions.get(key) orelse continue;
            if (function.isDisplay()) return self.rejectDisplayWrite();
            if (frame.forwarding_depth != 0) continue;
            if (self.mode == .declarations) try self.own_placements.put(key, {});
            if (std.mem.endsWith(u8, function.name, "!")) continue;
            try self.state.addValidationDiagnostic(.@"error", null, null, self.state.sourceOrigin(key.module_id, function.name_span orelse function.span), .{
                .report = .{ .code = .PlacementEffect, .message = try std.fmt.allocPrint(self.state.allocator, "function '{s}' calls a placing operation and must end with '!'", .{function.name}) },
            });
            return error.DiagnosticsFailed;
        }
    }

    /// Record that an activation applies a function value with unknown
    /// candidates. Its caller cannot tell whether it places values, so the
    /// placement marker of every enclosing function is not checked as unused.
    pub fn recordUnknownCall(self: *Interpreter) !void {
        if (self.mode != .declarations) return;
        for (self.effect_frames.items) |*frame| {
            if (frame.forwarding_depth != 0) continue;
            frame.may_place = true;
            if (frame.function) |key| try self.unknown_placements.put(key, {});
        }
    }

    /// Whether `name` is a function-typed parameter of the innermost named
    /// function: applying it applies a callback the caller supplied.
    pub fn isCallbackParameter(self: *const Interpreter, name: []const u8) bool {
        var index = self.effect_frames.items.len;
        while (index > 0) {
            index -= 1;
            const key = self.effect_frames.items[index].function orelse continue;
            const function = self.sema.functions.get(key) orelse return false;
            for (function.params.items) |param| {
                if (std.mem.eql(u8, param.name, name)) return param.ty.kind == .function;
            }
            return false;
        }
        return false;
    }

    /// Record that evaluation requires the current page. In document scope
    /// this is rejected at the outermost call written outside named functions,
    /// which is the call the author can change.
    pub fn requirePage(self: *Interpreter, origin: ?core.SourceOrigin, name: []const u8) !void {
        for (self.effect_frames.items[@min(self.scope_frames, self.effect_frames.items.len)..]) |*frame| frame.needs_page = true;
        if (self.scope != .document) return;
        const site = self.root_call orelse RootCall{ .origin = origin, .name = name };
        const message = if (std.mem.eql(u8, site.name, registry.contextual_page_name))
            try self.state.allocator.dupe(u8, "'page' refers to the current page, which exists only in page blocks and the functions they call; pass a Page to use one from a document block")
        else
            try std.fmt.allocPrint(self.state.allocator, "'{s}' requires the current page, which exists only in page blocks and the functions they call; pass a Page to use one from a document block", .{site.name});
        try self.state.addValidationDiagnostic(.@"error", null, null, site.origin orelse self.current_origin, .{
            .report = .{ .code = .NoCurrentPage, .message = message },
        });
        return error.DiagnosticsFailed;
    }

    /// Whether a named function is active above the current root or constant.
    fn inNamedFunction(self: *const Interpreter) bool {
        for (self.effect_frames.items[@min(self.scope_frames, self.effect_frames.items.len)..]) |frame| {
            if (frame.function != null) return true;
        }
        return false;
    }

    /// Make `call` the site of page requirements found while invoking it,
    /// unless an enclosing call already is.
    pub fn enterCallSite(self: *Interpreter, call: ast.CallExpr) ?RootCall {
        const previous = self.root_call;
        if (self.scope == .document and !self.inNamedFunction()) {
            const span = call.callee.span orelse call.callee.name_span;
            self.root_call = .{
                .origin = self.sourceOrigin(span),
                .name = call.callee.name,
            };
        }
        return previous;
    }

    pub fn leaveCallSite(self: *Interpreter, previous: ?RootCall) void {
        self.root_call = previous;
    }

    fn functionFrame(self: *Interpreter, key: core.FunctionKey, env: *const Env) !EffectFrame {
        var callbacks = LabelMap.init(self.allocator);
        if (self.sema.functions.get(key)) |function| {
            for (function.params.items) |param| if (env.get(param.name)) |value| try value.collectFunctions(&callbacks);
        }
        return .{ .function = key, .parameter_functions = callbacks };
    }

    pub fn rejectDisplayWrite(self: *Interpreter) anyerror {
        try self.state.addValidationDiagnostic(.@"error", null, null, self.displayWriteOrigin(), .{
            .report = .{ .code = .ImpureDisplayFunction, .message = try self.state.allocator.dupe(u8, "display functions must be pure and read-only, including indirect calls") },
        });
        return error.ImpureDisplayFunction;
    }

    /// Where a display reaches a write: the innermost position, below the
    /// outermost display on the stack, that lies in a source file rather
    /// than in an embedded standard-library module. Whether a callee's
    /// summary is already cached decides how deep the analysis is when it
    /// finds the write, so the report must not name a library internal.
    fn displayWriteOrigin(self: *const Interpreter) ?core.SourceOrigin {
        const frames = self.effect_frames.items;
        const display = for (frames, 0..) |frame, index| {
            const key = frame.function orelse continue;
            const function = self.sema.functions.get(key) orelse continue;
            if (function.isDisplay()) break index;
        } else return self.current_origin;
        // The position inside the innermost frame is the current origin;
        // inside each enclosing frame, it is where the next one was entered.
        var origin = self.current_origin;
        var index = frames.len;
        while (index > display) {
            index -= 1;
            const frame = frames[index];
            if (frame.module_id) |module_id| if (self.state.moduleById(module_id)) |module| if (module.path != null) return origin;
            origin = frame.entry_origin orelse origin;
        }
        return origin;
    }

    pub fn analysisLimit(self: *Interpreter, origin: ?core.SourceOrigin, message: []const u8) anyerror {
        try self.state.addValidationDiagnostic(.@"error", null, null, origin orelse self.current_origin, .{
            .report = .{ .code = .FunctionAnalysisLimitExceeded, .message = try self.state.allocator.dupe(u8, message) },
        });
        return error.FunctionAnalysisLimitExceeded;
    }

    // Activations -------------------------------------------------------

    fn context(self: *const Interpreter) keys_api.Context {
        return .{
            .current_page = self.current_page,
            .scope = @backingInt(self.scope),
            .variable_scope = self.variable_scope,
            .display = self.checking_display,
        };
    }

    /// Apply each function a value may denote to `args`.
    pub fn invokeValue(self: *Interpreter, callee: Value, args: []const Value) anyerror!Fact {
        const parameter = self.applying_parameter;
        self.applying_parameter = false;
        if (callee.unknown and !parameter) try self.recordUnknownCall();
        if (callee.unknown and self.strict()) {
            try self.state.addValidationDiagnostic(.@"error", null, null, self.current_origin, .{
                .report = .{ .code = .UnresolvedFunctionCall, .message = try self.state.allocator.dupe(u8, "cannot establish termination: function call candidates are unknown") },
            });
            return error.UnresolvedFunctionCall;
        }
        var result = Fact.of(self, if (callee.unknown) Value.unknownValue(self.allocator) else Value.init(self.allocator));
        var iterator = callee.labels.keyIterator();
        var first = true;
        while (iterator.next()) |label| {
            const returned = try self.invokeLabel(label.*, args);
            try result.value.unionWith(returned.value);
            // Alternative candidates are alternative paths.
            try result.access.mergeArm(returned.access, first);
            first = false;
        }
        return result;
    }

    fn invokeLabel(self: *Interpreter, label: Label, args: []const Value) anyerror!Fact {
        // Higher-order functions forward effects supplied by their arguments.
        // Their callers still observe those effects, and display remains pure.
        var forwarding_frames = std.ArrayList(usize).empty;
        for (self.effect_frames.items, 0..) |*frame, index| if (frame.parameter_functions) |callbacks| {
            if (!callbacks.contains(label)) continue;
            try forwarding_frames.append(self.allocator, index);
            frame.forwarding_depth += 1;
        };
        defer for (forwarding_frames.items) |index| {
            self.effect_frames.items[index].forwarding_depth -= 1;
        };
        const returned = switch (label) {
            .function => |key| blk: {
                const func = self.sema.functions.get(key) orelse break :blk self.emptyFact();
                // A function passed as a value is the site of its own
                // requirements when no call written at the root encloses it.
                const previous = self.root_call;
                defer self.root_call = previous;
                if (self.root_call == null and self.scope == .document and !self.inNamedFunction()) {
                    self.root_call = .{ .origin = self.current_origin, .name = func.name };
                }
                break :blk try self.invokeNamed(label, key.module_id, func, args, null);
            },
            .lambda => |lambda_key| blk: {
                const captured = self.closures.entries.get(lambda_key) orelse break :blk Fact.of(self, Value.unknownValue(self.allocator));
                var env = try captured.environment.clone();
                for (captured.lambda.params.items, 0..) |param, index| {
                    try env.put(param.name, try self.argumentValue(if (index < args.len) args[index] else null, param.ty));
                }
                const summary = try self.enter(label, env, null);
                break :blk Fact{ .value = summary.value, .access = summary.access };
            },
        };
        for (forwarding_frames.items) |index| try returned.value.collectFunctions(&self.effect_frames.items[index].parameter_functions.?);
        return returned;
    }

    /// A parameter's value: its argument, with the settings owner its
    /// declared type implies when the argument does not establish one.
    pub fn argumentValue(self: *Interpreter, argument: ?Value, ty: ast.Type) !Value {
        var value = argument orelse return self.typeValue(ty, 0);
        if (value.owner == null) value.owner = ownerForType(ty);
        return value;
    }

    /// Invokes a declared function with source-ordered arguments. `sources`
    /// binds them to parameters for a call with named arguments; otherwise
    /// they bind by position. Defaults follow, in parameter order.
    pub fn invokeNamed(self: *Interpreter, label: Label, module_id: core.SourceModuleId, func: ast.FunctionDecl, args: []const Value, sources: ?[]const ast.ParamSource) anyerror!Fact {
        var env = Env.init(self.allocator);
        var defaults = false;
        for (func.params.items, 0..) |param, position| {
            if (arguments_api.argumentFor(sources, position, args.len)) |argument| {
                try env.put(param.name, try self.argumentValue(args[argument], param.ty));
            } else defaults = true;
        }
        var result = self.emptyFact();
        if (defaults) try self.bindDefaults(label, module_id, func, args.len, sources, &env, &result.access);
        const summary = try self.enter(label, env, func);
        try result.access.appendSequential(summary.access);
        result.value = summary.value;
        return result;
    }

    /// Binds the parameters a call leaves to their defaults, in parameter
    /// order. Kept out of `invokeNamed`, whose frame is on every level of
    /// recursive analysis.
    noinline fn bindDefaults(self: *Interpreter, label: Label, module_id: core.SourceModuleId, func: ast.FunctionDecl, count: usize, sources: ?[]const ast.ParamSource, env: *Env, access: *AccessSummary) anyerror!void {
        for (self.effect_frames.items) |frame| if (frame.function) |key| {
            if (key.eql(label.function)) {
                try reportRecursiveFunction(self.state, module_id, func);
                return error.RecursiveFunction;
            }
        };
        if (self.effect_frames.items.len >= limits.max_call_depth) {
            return self.analysisLimit(self.state.sourceOrigin(module_id, func.span), "cannot establish termination within the function analysis depth limit");
        }
        // Defaults run in the callee's module and see earlier parameters.
        try self.effect_frames.append(self.allocator, try self.functionFrame(label.function, env));
        defer _ = self.effect_frames.pop();
        const previous = self.withModule(module_id);
        defer self.sema = previous;
        for (func.params.items, 0..) |param, index| {
            if (arguments_api.argumentFor(sources, index, count) != null) continue;
            if (param.default_value) |default_value| {
                const default = try self.expr(default_value.*, env);
                try access.appendSequential(default.access);
                try env.put(param.name, try self.argumentValue(default.value, param.ty));
            } else try env.put(param.name, try self.typeValue(param.ty, 0));
        }
    }

    /// Analyze a function or closure body once per abstract environment and
    /// dynamic context, and replay its summary on every later activation.
    /// Discovery replays only bodies whose result cannot change: those that
    /// read none of the inputs it grows.
    pub fn enter(self: *Interpreter, label: Label, env: Env, owner: ?ast.FunctionDecl) anyerror!Summary {
        if (self.call_depth >= limits.max_call_depth) {
            return self.analysisLimit(activationOrigin(self.state, label), "cannot establish termination within the function analysis depth limit");
        }
        self.call_depth += 1;
        defer self.call_depth -= 1;
        const key = try self.keys.encode(label, &env, self.context());
        defer self.keys.free(key);
        const frame_index = self.effect_frames.items.len;
        var frame = if (label == .function) try self.functionFrame(label.function, &env) else EffectFrame{};
        frame.module_id = label.moduleId();
        frame.entry_origin = self.current_origin;
        try self.effect_frames.append(self.allocator, frame);
        defer _ = self.effect_frames.pop();
        if (self.activations.get(key)) |state| switch (state) {
            .active => {
                try self.reportRecursiveActivation(label, owner);
                return error.RecursiveFunction;
            },
            .complete => |cached| {
                if (cached.places) {
                    // The cached activation already checked its own body. Its
                    // effect must still be checked in the current caller.
                    self.effect_frames.items[frame_index].forwarding_depth += 1;
                    defer self.effect_frames.items[frame_index].forwarding_depth -= 1;
                    try self.recordPlacement();
                }
                if (cached.may_place) {
                    self.effect_frames.items[frame_index].forwarding_depth += 1;
                    defer self.effect_frames.items[frame_index].forwarding_depth -= 1;
                    try self.recordUnknownCall();
                }
                if (cached.needs_page) try self.requirePage(activationOrigin(self.state, label), switch (label) {
                    .function => |function_key| function_key.name,
                    .lambda => "this function value",
                });
                return cached;
            },
        };

        const previous = self.withModule(label.moduleId());
        defer self.sema = previous;
        const input_reads = self.input_reads;
        try self.activations.put(key, .active);
        // The map borrows the key until the summary is stored.
        var stored = false;
        defer if (!stored) {
            _ = self.activations.remove(key);
        };
        var result = Value.init(self.allocator);
        var access = AccessSummary.init(self.allocator);
        switch (label) {
            .function => |function_key| {
                const func = self.sema.functions.get(function_key) orelse return .{ .value = result, .access = access, .places = false, .needs_page = false };
                var body_env = env;
                var returned = transfer.Returned{};
                access = try self.block(func.statements.items, &body_env, .local, &returned, .{}, null);
                result = returned.value orelse result;
            },
            .lambda => |lambda_key| {
                const captured = self.closures.entries.get(lambda_key) orelse return .{ .value = result, .access = access, .places = false, .needs_page = false };
                const previous_origin = self.current_origin;
                self.current_origin = self.state.sourceOrigin(lambda_key.module_id, lambda_key.span);
                defer self.current_origin = previous_origin;
                const body = try self.expr(captured.lambda.body.*, &env);
                result = body.value;
                access = body.access;
            },
        }
        const effects = self.effect_frames.items[frame_index];
        const summary = Summary{
            .value = result,
            .access = access,
            .places = effects.places(),
            .needs_page = effects.needs_page,
            .may_place = effects.may_place,
            .reads_inputs = self.input_reads != input_reads,
        };
        if (self.discovering() and summary.reads_inputs) return summary;
        const owned_key = try self.allocator.dupe(u8, key);
        const entry = self.activations.getEntry(key).?;
        entry.key_ptr.* = owned_key;
        entry.value_ptr.* = .{ .complete = summary };
        stored = true;
        return summary;
    }

    /// The value of a constant and the resources its initializer accesses.
    /// Initializers run once, in document scope, whoever first reads them.
    pub fn constant(self: *Interpreter, resolved: semantic_env.ResolvedConst) anyerror!Fact {
        // Runtime constants retain their first value, including object identity.
        // Check initializer purity again in displays, independently of whether
        // an ordinary construction call has already forced the constant.
        const memo = if (self.checking_display) &self.display_const_values else &self.const_values;
        if (memo.get(resolved.key)) |known| if (self.isCurrent(known)) {
            const summary = known.summary;
            if (summary.places) try self.recordPlacement();
            if (summary.reads_inputs) self.input_reads += 1;
            return .{ .value = summary.value, .access = try summary.access.clone(self.allocator) };
        };
        if (self.const_visiting.contains(resolved.key)) {
            // The value depends on the constants being evaluated.
            self.input_reads += 1;
            return self.emptyFact();
        }
        try self.const_visiting.put(resolved.key, {});
        defer _ = self.const_visiting.remove(resolved.key);

        const previous = self.withModule(resolved.module_id);
        defer self.sema = previous;
        const previous_page = self.current_page;
        const previous_variables = self.variable_scope;
        self.current_page = null;
        self.variable_scope = .{ .document = resolved.module_id };
        defer {
            self.current_page = previous_page;
            self.variable_scope = previous_variables;
        }
        const env = Env.init(self.allocator);
        const frame_index = self.effect_frames.items.len;
        try self.effect_frames.append(self.allocator, .{});
        defer _ = self.effect_frames.pop();
        // Its page requirement is its own, not an effect of the use site.
        const previous_scope = self.scope;
        const previous_frames = self.scope_frames;
        const previous_call = self.root_call;
        self.scope = .document;
        self.scope_frames = frame_index;
        self.root_call = null;
        defer {
            self.scope = previous_scope;
            self.scope_frames = previous_frames;
            self.root_call = previous_call;
        }
        const input_reads = self.input_reads;
        var fact = try self.expr(resolved.decl.value, &env);
        // A constant has no name ending in '!': its initializer may not place.
        if (self.effect_frames.items[frame_index].places()) {
            try self.state.addValidationDiagnostic(.@"error", null, null, self.state.sourceOrigin(resolved.module_id, resolved.decl.name_span orelse resolved.decl.span), .{
                .report = .{ .code = .PlacementInConstant, .message = try std.fmt.allocPrint(self.state.allocator, "the initializer of constant '{s}' places values; place the value from a function whose name ends with '!' or from a page block", .{resolved.decl.name}) },
            });
            return error.DiagnosticsFailed;
        }
        fact.access.defined_settings.clear();
        fact.property = null;
        try memo.put(resolved.key, .{ .round = self.round, .summary = .{
            .value = fact.value,
            .access = try fact.access.clone(self.allocator),
            .places = self.effect_frames.items[frame_index].places(),
            .needs_page = false,
            .reads_inputs = self.input_reads != input_reads,
        } });
        return fact;
    }

    /// Whether a constant still has the value of an earlier evaluation.
    /// Discovery evaluates one that reads its inputs again in each round, and
    /// for each binding whose value it contributes to.
    fn isCurrent(self: *const Interpreter, known: ConstantSummary) bool {
        if (!known.summary.reads_inputs or !self.discovering()) return true;
        return known.round == self.round and self.bindings.active == null;
    }

    /// Forget every summary, before a pass that interprets bodies differently.
    pub fn forgetSummaries(self: *Interpreter) void {
        self.activations.clearRetainingCapacity();
        self.const_values.clearRetainingCapacity();
        self.display_const_values.clearRetainingCapacity();
    }

    fn reportRecursiveActivation(self: *Interpreter, label: Label, owner: ?ast.FunctionDecl) !void {
        if (label == .function) {
            if (owner) |func| {
                try reportRecursiveFunction(self.state, label.moduleId(), func);
                return;
            }
        }
        try self.state.addValidationDiagnostic(.@"error", null, null, activationOrigin(self.state, label), .{
            .report = .{ .code = .RecursiveFunction, .message = try self.state.allocator.dupe(u8, "recursive function value application") },
        });
    }

    // Display inputs ------------------------------------------------------

    /// Join a receiver into the inputs of its display type, during discovery.
    pub fn rememberInput(self: *Interpreter, input: ast.Type, receiver: Value) !void {
        if (!self.discovering()) return;
        const profile = @import("utils").profile;
        const measure_start = profile.start();
        defer profile.recordAnalysis(.semantics_input_join, measure_start);
        for (self.typed_inputs.items) |*entry| {
            if (!ast.Type.eql(entry.input, input)) continue;
            if (try entry.receiver.join(receiver)) self.inputs_changed = true;
            return;
        }
        try self.typed_inputs.append(self.allocator, .{ .input = input, .receiver = receiver });
        self.inputs_changed = true;
    }

    /// The receivers of every display input a selection of `input` can find.
    pub fn selectedInput(self: *Interpreter, input: ast.Type) !Value {
        self.input_reads += 1;
        var result = Value.init(self.allocator);
        for (self.typed_inputs.items) |entry| if (ast.Type.accepts(input, entry.input) or ast.Type.accepts(entry.input, input)) try result.unionWith(entry.receiver);
        return result;
    }
};

pub fn ownerForType(ty: ast.Type) ?domain.Owner {
    return switch (ty.kind) {
        .document => .document,
        .page => .{ .page = null },
        .scope => .any,
        .selection => if (ty.selectionItem().kind == .page) .{ .page = null } else null,
        .optional => if (ty.optional_child) |child| ownerForType(child.*) else null,
        else => null,
    };
}

pub fn reportRecursiveFunction(state: *core.DocumentState, module_id: core.SourceModuleId, func: ast.FunctionDecl) !void {
    const origin = state.sourceOrigin(module_id, func.span);
    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .recursive_function = .{ .function_name = func.name },
    });
}

fn activationOrigin(state: *const core.DocumentState, label: Label) ?core.SourceOrigin {
    return switch (label) {
        .function => |key| if (state.functions.get(key)) |func|
            state.sourceOrigin(key.module_id, func.span)
        else
            null,
        .lambda => |key| state.sourceOrigin(key.module_id, key.span),
    };
}
