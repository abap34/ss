//! Transfer functions of expressions and statements. Each returns the
//! abstract value of a construct together with the resources it accesses.
//! Statement sequences also track the settings defined on every path, so
//! a read that a definition earlier on the same path satisfies is closed.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const names = @import("../../language/names.zig");
const placement = @import("../../language/placement.zig");
const limits = @import("../../language/limits.zig");
const control = @import("../flow.zig");
const settings = @import("../defined_settings.zig");
const domain = @import("domain.zig");
const access_api = @import("access.zig");
const interpreter = @import("interpreter.zig");

const Interpreter = interpreter.Interpreter;
const Fact = interpreter.Fact;
const Env = interpreter.Env;
const Value = domain.Value;
const Resource = access_api.Resource;
const AccessSummary = access_api.AccessSummary;

pub const LetPolicy = enum {
    /// A statement of a document or page block: its bindings are variables
    /// other execution units can read.
    scheduled,
    /// Function bodies and the arms of conditionals.
    local,
};

pub const Returned = struct {
    collect: bool = true,
    value: ?Value = null,
    exits: control.Exits = .{},

    fn add(self: *Returned, value: Value) !void {
        if (self.value) |*joined| {
            try joined.unionWith(value);
        } else self.value = value;
    }
};

pub fn expr(self: *Interpreter, e: ast.Expr, env: *const Env) anyerror!Fact {
    try self.state.checkAnalysisCanceled();
    const allocator = self.allocator;
    return switch (e) {
        .hole => self.emptyFact(),
        .ident => |ident| identFact(self, ident, env),
        .string, .color, .number, .enum_case => Fact.of(self, Value.presentValue(allocator)),
        .boolean => |flag| Fact.of(self, Value.boolean(allocator, .from(flag))),
        .none => Fact.of(self, .{ .allocator = allocator, .present = .no }),
        .lambda => |lambda| lambdaFact(self, lambda, env),
        .record => |record| recordFact(self, record, env),
        .record_update => |update| recordUpdateFact(self, update, env),
        .patch => |literal| blk: {
            var fact = Fact.of(self, Value.presentValue(allocator));
            fact.value = try patchBodyValue(self, &fact, literal.analysis_id, literal.fields.items, null, env);
            break :blk fact;
        },
        .call => |call| callFact(self, call, env),
        .apply => |apply| blk: {
            var fact = try expr(self, apply.callee.*, env);
            fact.property = null;
            const args = try arguments(self, apply.args.items, env, .sequential);
            try fact.access.appendSequential(args.access);
            const invoked = try self.invokeValue(fact.value, args.values);
            try fact.access.appendSequential(invoked.access);
            fact.value = invoked.value;
            break :blk fact;
        },
        .member => |member| memberFact(self, member, env),
        .binding_ref => |ref| blk: {
            var value = Value.presentValue(allocator);
            if (ref.binding_id) |id| value.targets = try domain.BindingTargets.one(allocator, id);
            break :blk Fact.of(self, value);
        },
        .dereference => |operand| dereferenceFact(self, operand.target.*, env),
        .optional_check => |check| blk: {
            var fact = try expr(self, check.target.*, env);
            fact.property = null;
            fact.value = Value.boolean(allocator, fact.value.present);
            break :blk fact;
        },
        .coalesce => |coalesce| coalesceFact(self, coalesce, env),
    };
}

fn recordUpdateFact(self: *Interpreter, update: ast.RecordUpdateExpr, env: *const Env) !Fact {
    var fact = try expr(self, update.target.*, env);
    fact.property = null;
    if (update.operand) |operand| {
        const patch = try expr(self, operand.*, env);
        try fact.access.appendSequential(patch.access);
        fact.value = try domain.PatchOps.apply(.{ .arena = self.allocator }, fact.value, patch.value);
        return fact;
    }
    fact.value = try patchBodyValue(self, &fact, update.analysis_id, update.fields.items, fact.value, env);
    return fact;
}

/// The value of a `with` body through the shared patch algebra: the patch
/// it denotes, or that patch applied to `base`. Entry accesses are appended
/// to `fact` in source order.
fn patchBodyValue(
    self: *Interpreter,
    fact: *Fact,
    analysis_id: ?u64,
    fields: []const ast.RecordUpdateFieldExpr,
    base: ?Value,
    env: *const Env,
) !Value {
    const values = try self.allocator.alloc(Value, fields.len);
    const ops = try self.allocator.alloc(core.patch.Op, fields.len);
    for (fields, values, ops) |field, *value, *op| {
        const entry = try expr(self, field.value, env);
        try fact.access.appendSequential(entry.access);
        value.* = entry.value;
        op.* = switch (field.op) {
            .set => .set,
            .apply => .apply,
        };
    }
    const d = domain.PatchDomain{ .arena = self.allocator };
    const layout = if (analysis_id) |id| self.state.patch_layouts.get(id) else null;
    if (layout) |checked| {
        const trie = try domain.PatchOps.literal(d, checked.paths, ops, values);
        if (base) |record| return domain.PatchOps.applyTrie(d, record, trie);
        return d.wrap(Value.presentValue(self.allocator), trie);
    }
    // Groups and the bodies of unchecked generic declarations have no
    // layout. Record the entry facts by name; a base-less body may also
    // leave every field unchanged.
    var result = base orelse Value.presentValue(self.allocator);
    for (fields, values) |field, value| {
        if (field.path.items.len == 0) continue;
        var entry = value;
        if (field.op == .apply) {
            var current = result;
            for (field.path.items) |segment| current = current.getField(segment.name);
            try entry.unionWith(current);
        }
        try result.updatePath(field.path.items, entry);
    }
    if (base == null) result.patch = .{};
    return result;
}

fn identFact(self: *Interpreter, ident: @FieldType(ast.Expr, "ident"), env: *const Env) !Fact {
    switch (try self.resolve(ident.reference(), ident.ref_id, env)) {
        .local => |local| {
            var fact = Fact.of(self, local.value);
            if (local.binding) |id| try self.addRead(&fact.access, Resource.makeVariable(self.bindingScope(id), ident.name));
            for (local.value.selection_reads) |read| try self.addSelectionRead(&fact.access, read);
            return fact;
        },
        .constant => |resolved| return self.constant(resolved),
        .function => |resolved| return Fact.of(self, try Value.singleton(self.allocator, .{ .function = resolved.key })),
        .primitive, .operator => return Fact.of(self, Value.unknownValue(self.allocator)),
        .unknown => {
            var fact = Fact.of(self, Value.unknownValue(self.allocator));
            try self.addRead(&fact.access, Resource.makeVariable(self.variable_scope, ident.name));
            return fact;
        },
    }
}

fn lambdaFact(self: *Interpreter, lambda: ast.LambdaExpr, env: *const Env) !Fact {
    const references = try self.capture_index.lambdaNames(lambda);
    const label = try self.closures.register(self.sema.module_id, lambda, env, references, &self.keys);
    var fact = Fact.of(self, try Value.singleton(self.allocator, label));
    if (!self.tracksAccess()) return fact;
    // Creating a closure reads the variables it captures.
    for (references) |name| {
        if (env.get(name)) |value| {
            for (value.selection_reads) |read| try self.addSelectionRead(&fact.access, read);
            continue;
        }
        const scope = env.scheduled orelse continue;
        const id = scope.get(name) orelse continue;
        try self.addRead(&fact.access, Resource.makeVariable(self.bindingScope(id), name));
        for ((try self.readBinding(id)).selection_reads) |read| try self.addSelectionRead(&fact.access, read);
    }
    return fact;
}

fn recordFact(self: *Interpreter, record: ast.RecordExpr, env: *const Env) !Fact {
    var fact = Fact.of(self, Value.presentValue(self.allocator));
    // Build the unpublished field table once. Persistent updates are needed
    // only after a value has been shared.
    var fields: Value.Fields = .empty;
    if (self.sema.recordConstruction(record)) |resolved| {
        const defaults = try recordDefaults(self, resolved);
        if (defaults.open.len == 0 and record.fields.items.len == 0) {
            fact.value.fields = defaults.closed;
            return fact;
        }
        fields = try defaults.closed.clone(self.allocator);
        const previous = self.withModule(resolved.module_id);
        defer self.sema = previous;
        const default_env = Env.init(self.allocator);
        for (defaults.open) |field| {
            if (record.hasField(field.name)) continue;
            const default_value = field.default_value orelse continue;
            const default = try expr(self, default_value.*, &default_env);
            try fact.access.appendSequential(default.access);
            if (resolved.decl.type_params.items.len == 0 and !default.value.isEmpty()) try fields.put(self.allocator, field.name, default.value);
        }
    } else fact.value.unknown = true;
    for (record.fields.items) |field| {
        const provided = try expr(self, field.value, env);
        try fact.access.appendSequential(provided.access);
        if (provided.value.isEmpty()) {
            _ = fields.orderedRemove(field.name);
        } else try fields.put(self.allocator, field.name, provided.value);
    }
    if (fields.count() != 0) fact.value.fields = try fact.value.freeze(fields);
    return fact;
}

/// The defaults of a record type. Those that read nothing are evaluated once:
/// they have the same value in every record.
pub const RecordDefaults = struct {
    closed: *const Value.Fields = &.{},
    open: []const ast.FieldDecl = &.{},
};

fn recordDefaults(self: *Interpreter, resolved: core.declarations.RecordDescriptor) anyerror!RecordDefaults {
    if (self.record_defaults.get(resolved.decl)) |known| return known;
    // A default that constructs its own type is open.
    try self.record_defaults.put(resolved.decl, .{ .open = resolved.decl.fields.items });
    const previous = self.withModule(resolved.module_id);
    defer self.sema = previous;
    const env = Env.init(self.allocator);
    var closed: Value.Fields = .empty;
    var open = std.ArrayList(ast.FieldDecl).empty;
    for (resolved.decl.fields.items) |field| {
        const default = field.default_value orelse continue;
        if (!try readsNothing(self, default.*)) {
            try open.append(self.allocator, field);
            continue;
        }
        if (resolved.decl.type_params.items.len != 0) continue;
        const value = (try expr(self, default.*, &env)).value;
        if (!value.isEmpty()) try closed.put(self.allocator, field.name, value);
    }
    var defaults = RecordDefaults{ .open = open.items };
    if (closed.count() != 0) {
        const table = try self.allocator.create(Value.Fields);
        table.* = closed;
        defaults.closed = table;
    }
    try self.record_defaults.put(resolved.decl, defaults);
    return defaults;
}

/// Whether an expression is built from literals and closed defaults alone.
fn readsNothing(self: *Interpreter, e: ast.Expr) anyerror!bool {
    return switch (e) {
        .string, .color, .number, .enum_case, .boolean, .none => true,
        .record => |record| blk: {
            const resolved = self.sema.recordConstruction(record) orelse break :blk false;
            for (record.fields.items) |field| if (!try readsNothing(self, field.value)) break :blk false;
            for ((try recordDefaults(self, resolved)).open) |field| {
                if (field.default_value != null and !record.hasField(field.name)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// The value of a member of `target`. A setting of a document or page has
/// the facts of its declared type.
pub fn memberValue(self: *Interpreter, target: Value, name: []const u8) !Value {
    // Explicit record updates refine even an otherwise unknown record.
    if (target.fields.get(name)) |field| return field;
    if (target.owner != null) if (self.sema.settingsField(name)) |descriptor| return self.typeValue(descriptor.value_type, 0);
    return target.getField(name);
}

/// A chain of member accesses reads one setting: the path from the
/// receiver nearest the access that owns settings.
fn memberFact(self: *Interpreter, member: ast.MemberExpr, env: *const Env) !Fact {
    var chain = std.ArrayList(*const ast.MemberExpr).empty;
    try chain.append(self.allocator, &member);
    var base = member.target;
    while (base.* == .member) {
        try chain.append(self.allocator, &base.member);
        base = base.member.target;
    }
    var fact = try expr(self, base.*, env);
    fact.property = null;
    var receiver = fact.value;
    const Owned = struct { owner: domain.Owner, from: usize };
    var owned: ?Owned = if (receiver.owner) |owner| .{ .owner = owner, .from = chain.items.len } else null;
    var index = chain.items.len;
    while (index > 0) {
        index -= 1;
        const access = chain.items[index];
        const value = if (receiver.path.no_value)
            receiver
        else if (access.optional and receiver.present == .no)
            Value{ .allocator = self.allocator, .present = .no }
        else blk: {
            var value = try memberValue(self, receiver, access.name);
            value.present = control.memberPresence(receiver.present, value.present, access.optional);
            break :blk value;
        };
        if (index != 0) if (value.owner) |owner| {
            owned = .{ .owner = owner, .from = index };
        };
        receiver = value;
    }
    fact.value = receiver;
    const found = owned orelse return fact;
    // Page geometry is not a setting of the page.
    if (found.from == 1 and found.owner == .page and (names.parseAnchorName(member.name) != null or placement.dimensionAxis(member.name) != null)) return fact;
    var path = std.ArrayList([]const u8).empty;
    var position = found.from;
    while (position > 0) {
        position -= 1;
        try path.append(self.allocator, chain.items[position].name);
    }
    const key = try std.mem.join(self.strings, ".", path.items);
    const resource = Resource.makeProperty(found.owner, key);
    if (!fact.access.defined_settings.satisfies(resource)) try self.addRead(&fact.access, resource);
    if (found.owner == .page) try inheritedRead(self, &fact.access, found.owner.page, key);
    fact.property = .{ .owner = found.owner, .key = key };
    return fact;
}

/// A page that does not define a setting reads the document's: record that
/// read unless the page itself defines the setting.
fn inheritedRead(self: *Interpreter, access: *AccessSummary, page: ?domain.PageId, key: []const u8) !void {
    if (self.sema.settingsField(core.PropertyPath.root(key)) == null) return;
    var read = Resource.makeProperty(.document, key);
    read.property.unless_defined_on = page;
    if (!access.defined_settings.satisfies(read)) try self.addRead(access, read);
}

fn dereferenceFact(self: *Interpreter, target: ast.Expr, env: *const Env) !Fact {
    var fact = try expr(self, target, env);
    fact.property = null;
    const handle = fact.value;
    if (handle.path.no_value) return fact;
    if (self.strict()) {
        const ids = handle.path.reads(handle.targets) catch {
            try self.state.addValidationDiagnostic(.@"error", null, null, self.current_origin, .{
                .report = .{ .code = .UnresolvedPlacementReference, .message = try self.state.allocator.dupe(u8, "cannot establish the possible placement bindings read by '*'") },
            });
            return error.UnresolvedPlacementReference;
        };
        for (ids) |id| try self.addRead(&fact.access, .{ .placement_binding = .{ .id = id, .name = self.state.scheduled_bindings.items[id].name } });
    } else for (handle.targets.ids) |id| {
        try self.addRead(&fact.access, .{ .placement_binding = .{ .id = id, .name = self.state.scheduled_bindings.items[id].name } });
    }
    if (!self.discovering() and !self.strict()) {
        fact.value = Value.unknownValue(self.allocator);
        return fact;
    }
    var result = Value.init(self.allocator);
    for (handle.targets.ids) |id| try result.unionWith(try self.readBinding(id));
    fact.value = result;
    return fact;
}

fn coalesceFact(self: *Interpreter, coalesce: ast.CoalesceExpr, env: *const Env) !Fact {
    var fact = try expr(self, coalesce.target.*, env);
    const guard = fact.property;
    fact.property = null;
    const present = if (self.discovering()) fact.value.present else fact.value.present.orUnknown();
    const route = control.coalesce(present);
    switch (route) {
        .pending => fact.value = Value.init(self.allocator),
        .left => {},
        .right, .both => {
            var fallback = try expr(self, coalesce.fallback.*, env);
            guardFallback(self, guard, &fallback.access);
            if (route == .both) fallback.access.defined_settings.clear();
            try fact.access.appendSequential(fallback.access);
            if (route == .right) {
                fact.value = fallback.value;
            } else {
                fact.value.present = .yes;
                try fact.value.unionWith(fallback.value);
            }
        },
    }
    return fact;
}

/// `a and b` and `a or b` evaluate `b` only when `a` does not decide the
/// result. Like an arm of a conditional, `b` runs on some paths only when
/// the truth of `a` is unknown, so its effects are possible but its
/// setting definitions do not hold afterwards.
fn logicalFact(self: *Interpreter, call: ast.CallExpr, implementation: ast.types.operators.Implementation, env: *const Env) !Fact {
    var fact = try expr(self, call.args.items[0], env);
    fact.property = null;
    const decided: domain.Alternatives = if (implementation == .boolean_or) .yes else .no;
    const left = if (self.discovering()) fact.value.truth else fact.value.truth.orUnknown();
    if (left == .bottom) {
        // A pending input has no successor yet; discovery revisits it.
        fact.value = Value.init(self.allocator);
        return fact;
    }
    if (left == decided) {
        fact.value = Value.boolean(self.allocator, decided);
        return fact;
    }
    var right = try expr(self, call.args.items[1], env);
    if (left == .either) right.access.defined_settings.clear();
    try fact.access.appendSequential(right.access);
    const truth = if (self.discovering()) right.value.truth else right.value.truth.orUnknown();
    fact.value = Value.boolean(self.allocator, if (left == .either) truth.join(decided) else truth);
    return fact;
}

/// A page setting with a document fallback reads the document setting only
/// when that page does not define the setting itself.
fn guardFallback(self: *Interpreter, guard: ?interpreter.PropertyRead, fallback: *AccessSummary) void {
    const read = guard orelse return;
    if (read.owner != .page or read.owner.page == null or self.sema.settingsField(read.key) == null) return;
    for ([_][]Resource{ fallback.reads.items, fallback.reads_before_write.items }) |reads| for (reads) |*item| {
        if (item.* != .property or item.property.owner != .document or item.property.unless_defined_on != null) continue;
        if (item.property.key.displayName()) |key| if (std.mem.eql(u8, key, read.key)) {
            item.property.unless_defined_on = read.owner.page;
        };
    };
}

pub const Order = enum {
    /// The evaluator evaluates the arguments in this order.
    sequential,
    /// No order is assumed between the arguments.
    unordered,
};

pub const Arguments = struct {
    values: []Value,
    facts: []Fact,
    access: AccessSummary,
};

pub fn arguments(self: *Interpreter, args: []const ast.Expr, env: *const Env, order: Order) !Arguments {
    var result = Arguments{
        .values = try self.allocator.alloc(Value, args.len),
        .facts = try self.allocator.alloc(Fact, args.len),
        .access = AccessSummary.init(self.allocator),
    };
    for (args, result.values, result.facts) |arg, *value, *fact| {
        fact.* = try expr(self, arg, env);
        value.* = fact.value;
        switch (order) {
            .sequential => try result.access.appendSequential(fact.access),
            .unordered => try result.access.merge(fact.access),
        }
    }
    return result;
}

/// Reorders the source-ordered arguments of a primitive call with named
/// arguments into parameter order, as the primitive reads them.
pub fn parameterOrder(self: *Interpreter, call: ast.CallExpr, args: *Arguments) !void {
    const sources = self.state.argumentMap(call) orelse return;
    const values = try self.allocator.alloc(Value, sources.len);
    const facts = try self.allocator.alloc(Fact, sources.len);
    for (sources, values, facts) |source, *value, *fact| {
        const position = switch (source) {
            .argument => |index| index,
            .default => unreachable,
        };
        value.* = args.values[position];
        fact.* = args.facts[position];
    }
    args.values = values;
    args.facts = facts;
}

fn callFact(self: *Interpreter, call: ast.CallExpr, env: *const Env) !Fact {
    if (call.callee.name_hole != null) {
        const args = try arguments(self, call.args.items, env, .unordered);
        return .{ .value = Value.init(self.allocator), .access = args.access };
    }
    switch (try self.resolve(call.callee, call.callee.call_id, env)) {
        .local => |local| {
            var fact = self.emptyFact();
            if (local.binding) |id| try self.addRead(&fact.access, Resource.makeVariable(self.bindingScope(id), call.callee.name));
            for (local.value.selection_reads) |read| try self.addSelectionRead(&fact.access, read);
            const callback = local.binding == null and self.isCallbackParameter(call.callee.name);
            return applyCalleeWith(self, call, env, fact, local.value, callback);
        },
        .constant => |resolved| {
            const callee = try self.constant(resolved);
            var fact = self.emptyFact();
            try fact.access.merge(callee.access);
            return applyCallee(self, call, env, fact, callee.value);
        },
        .function => |resolved| {
            var fact = self.emptyFact();
            const args = try arguments(self, call.args.items, env, .sequential);
            try fact.access.appendSequential(args.access);
            const previous = self.enterCallSite(call);
            defer self.leaveCallSite(previous);
            const invoked = try self.invokeNamed(.{ .function = resolved.key }, resolved.module_id, resolved.decl, args.values, self.state.argumentMap(call));
            try fact.access.appendSequential(invoked.access);
            fact.value = invoked.value;
            return fact;
        },
        .primitive => |descriptor| return self.primitive(call, descriptor, env),
        .operator => {
            if (call.callee.call_id) |id| if (self.state.operator_overloads.get(id)) |implementation| {
                if (ast.types.operators.shortCircuits(implementation)) return logicalFact(self, call, implementation, env);
            };
            const args = try arguments(self, call.args.items, env, .unordered);
            return .{ .value = try @import("primitives.zig").operatorValue(self, call, args.values), .access = args.access };
        },
        .unknown => {
            const args = try arguments(self, call.args.items, env, .unordered);
            // Name resolution reports undefined names during type checking.
            return .{ .value = Value.unknownValue(self.allocator), .access = args.access };
        },
    }
}

fn applyCallee(self: *Interpreter, call: ast.CallExpr, env: *const Env, fact_in: Fact, callee: Value) !Fact {
    return applyCalleeWith(self, call, env, fact_in, callee, false);
}

fn applyCalleeWith(self: *Interpreter, call: ast.CallExpr, env: *const Env, fact_in: Fact, callee: Value, callback: bool) !Fact {
    var fact = fact_in;
    const args = try arguments(self, call.args.items, env, .sequential);
    try fact.access.appendSequential(args.access);
    const previous = self.enterCallSite(call);
    defer self.leaveCallSite(previous);
    self.applying_parameter = callback;
    const invoked = try self.invokeValue(callee, args.values);
    try fact.access.appendSequential(invoked.access);
    fact.value = invoked.value;
    return fact;
}

const TypeKey = struct {
    module_id: core.SourceModuleId,
    ty: ast.Type,
    depth: usize,
};

pub const TypeKeyContext = struct {
    pub fn hash(_: TypeKeyContext, key: TypeKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, key.module_id);
        std.hash.autoHash(&hasher, key.depth);
        key.ty.hashInto(&hasher);
        return hasher.final();
    }

    pub fn eql(_: TypeKeyContext, left: TypeKey, right: TypeKey) bool {
        return left.module_id == right.module_id and left.depth == right.depth and ast.Type.eql(left.ty, right.ty);
    }
};

pub const TypeValues = std.HashMap(TypeKey, Value, TypeKeyContext, std.hash_map.default_max_load_percentage);

/// The facts every value of a type has: its truth and presence, the
/// settings owner it denotes and the facts of its record fields. A type
/// that can hold functions has unknown candidates.
pub fn typeValue(self: *Interpreter, ty: ast.Type, depth: usize) anyerror!Value {
    if (depth >= limits.max_value_depth) return Value.unknownValue(self.allocator);
    // Include the lexical module for unresolved nominal types.
    const key = TypeKey{ .module_id = self.sema.module_id, .ty = ty, .depth = depth };
    if (self.type_values.get(key)) |value| return value;
    const value = try buildTypeValue(self, ty, depth);
    try self.type_values.put(.{ .module_id = key.module_id, .ty = try ty.clone(self.allocator), .depth = depth }, value);
    return value;
}

fn buildTypeValue(self: *Interpreter, ty: ast.Type, depth: usize) anyerror!Value {
    const allocator = self.allocator;
    switch (ty.kind) {
        .boolean => return Value.boolean(allocator, .either),
        .optional => {
            const child = ty.optional_child orelse return Value.unknownValue(allocator);
            var payload = try typeValue(self, child.*, depth + 1);
            payload.present = .either;
            return payload;
        },
        .function, .any, .parameter, .unresolved, .hole => return Value.unknownValue(allocator),
        // A whole value of T, or any patch of T: applying it keeps the base.
        // A patch of a record whose fields are being expanded, such as the
        // heading patches of a text style, has unknown facts: expanding the
        // record again would repeat it at every depth below.
        .patch => {
            const target = ty.patchTarget() orelse return Value.unknownValue(allocator);
            var value = if (expandingRecord(self, target)) Value.unknownValue(allocator) else try typeValue(self, target, depth + 1);
            value.patch = .{};
            return value;
        },
        else => {},
    }
    var value = Value{ .allocator = allocator, .present = control.presence(ty) };
    if (interpreter.ownerForType(ty)) |owner| value.owner = owner;
    if (ty.kind == .selection) value.path = value.path.selection(.either);
    if (ty.kind != .record) return value;
    const record = self.sema.record(ty.nominal_module_id, ty.type_name orelse return Value.unknownValue(allocator)) orelse return Value.unknownValue(allocator);
    if (ty.nominalId()) |id| try self.expanding_records.append(allocator, id);
    defer if (ty.nominalId() != null) {
        _ = self.expanding_records.pop();
    };
    var fields: Value.Fields = .empty;
    for (record.decl.fields.items) |field| {
        const field_type = (try self.sema.recordFieldType(allocator, ty, field.name)) orelse continue;
        const field_value = try typeValue(self, field_type, depth + 1);
        if (!field_value.isEmpty()) try fields.put(allocator, field.name, field_value);
    }
    if (fields.count() != 0) value.fields = try value.freeze(fields);
    return value;
}

fn expandingRecord(self: *const Interpreter, ty: ast.Type) bool {
    const id = ty.nominalId() orelse return false;
    for (self.expanding_records.items) |item| if (item.eql(id)) return true;
    return false;
}

// Statements ------------------------------------------------------------

const SettingExits = struct {
    // Only continuing paths reach the next source statement. Both kinds of
    // exit count when publishing the postcondition of a function call.
    next: settings.Join = .{},
    returned: settings.Join = .{},
    next_reads: std.ArrayList(Resource) = .empty,
};

fn addOpenReads(allocator: std.mem.Allocator, open: *std.ArrayList(Resource), reads: []const Resource, prior: settings.Definitions) !void {
    for (reads) |read| {
        if (settings.Key.fromResource(read) == null or prior.satisfies(read)) continue;
        for (open.items) |existing| {
            if (existing.eql(read)) break;
        } else try open.append(allocator, read);
    }
}

/// The access summary of a statement of a document or page block.
pub fn statement(self: *Interpreter, stmt: ast.Statement, env: *Env) anyerror!AccessSummary {
    const previous = self.current_origin;
    self.current_origin = self.state.sourceOrigin(self.sema.module_id, stmt.span);
    defer self.current_origin = previous;
    var summary = AccessSummary.init(self.allocator);
    var paths = SettingExits{};
    const exits = try statementEffects(self, stmt, env, .scheduled, null, &summary, .{}, &paths);
    if (stmt.kind == .if_stmt) {
        if (exits.next) try paths.returned.add(self.allocator, paths.next.definitions);
        std.mem.swap(settings.Definitions, &summary.defined_settings, &paths.returned.definitions);
    }
    closeRegisteredStructureReads(self, &summary);
    return summary;
}

/// The access summary of a statement sequence, binding its locals in `env`.
pub fn block(self: *Interpreter, items: []const ast.Statement, env: *Env, policy: LetPolicy, returned: ?*Returned, entry: settings.Definitions, exits_out: ?*SettingExits) anyerror!AccessSummary {
    var parts = std.ArrayList(AccessSummary).empty;
    var pass = Block{ .interpreter = self, .env = env, .policy = policy, .returned = returned, .parts = &parts };
    try pass.fallthrough.include(self.allocator, entry);
    const exits = try control.block(&pass, items);
    if (returned) |result| result.exits = exits;

    var summary = AccessSummary.init(self.allocator);
    for (parts.items) |part| try summary.mergeEffects(part);
    if (exits_out) |out| {
        if (exits.next) {
            try out.next.add(self.allocator, pass.fallthrough);
            try addOpenReads(self.allocator, &out.next_reads, pass.open_reads.items, .{});
        }
        if (exits.returned) try out.returned.add(self.allocator, pass.returns.definitions);
    } else {
        if (exits.next) try pass.returns.add(self.allocator, pass.fallthrough);
        try summary.defined_settings.include(self.allocator, pass.returns.definitions);
    }
    closeRegisteredStructureReads(self, &summary);
    return summary;
}

const Block = struct {
    interpreter: *Interpreter,
    env: *Env,
    policy: LetPolicy,
    returned: ?*Returned,
    parts: *std.ArrayList(AccessSummary),
    fallthrough: settings.Definitions = .{},
    open_reads: std.ArrayList(Resource) = .empty,
    returns: settings.Join = .{},

    pub fn visit(pass: *@This(), stmt: ast.Statement, _: bool) anyerror!control.Exits {
        const self = pass.interpreter;
        const allocator = self.allocator;
        const previous = self.current_origin;
        self.current_origin = self.state.sourceOrigin(self.sema.module_id, stmt.span);
        defer self.current_origin = previous;
        var effects = AccessSummary.init(allocator);
        var paths = SettingExits{};
        const exits = try statementEffects(self, stmt, pass.env, pass.policy, pass.returned, &effects, pass.fallthrough, &paths);
        effects.closeSettingReads(pass.fallthrough);
        for (effects.writes.items) |write| try effects.checkLaterWrite(write, pass.open_reads.items);
        if (exits.next) try addOpenReads(allocator, &pass.open_reads, if (stmt.kind == .if_stmt) paths.next_reads.items else effects.reads.items, pass.fallthrough);
        if (stmt.kind == .if_stmt) {
            if (exits.returned) try pass.returns.add(allocator, paths.returned.definitions);
            std.mem.swap(settings.Definitions, &pass.fallthrough, &paths.next.definitions);
        } else {
            try pass.fallthrough.include(allocator, effects.defined_settings);
            if (exits.returned) try pass.returns.add(allocator, pass.fallthrough);
        }
        if (self.probe) |*probe| if (probe.found == null and probe.module_id == self.sema.module_id and probe.span.start == stmt.span.start and probe.span.end == stmt.span.end) {
            probe.found = try effects.clone(allocator);
        };
        try pass.parts.append(allocator, effects);
        return exits;
    }
};

fn statementEffects(self: *Interpreter, stmt: ast.Statement, env: *Env, policy: LetPolicy, returned: ?*Returned, effects: *AccessSummary, entry: settings.Definitions, paths: *SettingExits) anyerror!control.Exits {
    var arms = AccessSummary.init(self.allocator);
    var pass = Flow{ .interpreter = self, .env = env, .policy = policy, .returned = returned, .effects = effects, .arms = &arms, .entry = entry, .paths = paths };
    const exits = try control.statement(&pass, stmt);
    if (stmt.kind == .if_stmt) {
        if (exits.next) try addOpenReads(self.allocator, &paths.next_reads, effects.reads.items, entry);
        try effects.appendSequential(arms);
    }
    return exits;
}

const Flow = struct {
    interpreter: *Interpreter,
    env: *Env,
    policy: LetPolicy,
    returned: ?*Returned,
    effects: *AccessSummary,
    arms: *AccessSummary,
    entry: settings.Definitions,
    arm_entry: settings.Definitions = .{},
    paths: *SettingExits,

    pub fn condition(pass: *@This(), condition_expr: ast.Expr) !control.Alternatives {
        const self = pass.interpreter;
        const fact = try expr(self, condition_expr, pass.env);
        try pass.effects.merge(fact.access);
        try pass.arm_entry.include(self.allocator, pass.entry);
        try pass.arm_entry.include(self.allocator, fact.access.defined_settings);
        // A pending input has no successor yet; discovery revisits it.
        return if (self.discovering()) fact.value.truth else fact.value.truth.orUnknown();
    }

    pub fn arm(pass: *@This(), body: []const ast.Statement, _: usize) anyerror!control.Exits {
        const self = pass.interpreter;
        var branch = Returned{ .collect = if (pass.returned) |result| result.collect else false };
        var env = try pass.env.clone();
        const effects = try block(self, body, &env, .local, &branch, pass.arm_entry, pass.paths);
        try pass.arms.mergeEffects(effects);
        if (pass.returned) |result| if (branch.value) |value| try result.add(value);
        return branch.exits;
    }

    pub fn onReturn(pass: *@This(), value: ?ast.Expr) !void {
        const returned_expr = value orelse return;
        const fact = try expr(pass.interpreter, returned_expr, pass.env);
        try pass.effects.merge(fact.access);
        if (pass.returned) |result| if (result.collect) try result.add(fact.value);
    }

    pub fn simple(pass: *@This(), stmt: ast.Statement) !void {
        return simpleStatement(pass.interpreter, stmt, pass.env, pass.policy, pass.effects);
    }
};

fn simpleStatement(self: *Interpreter, stmt: ast.Statement, env: *Env, policy: LetPolicy, summary: *AccessSummary) !void {
    switch (stmt.kind) {
        .hole => {},
        .let_binding => |binding| {
            const fact = if (self.discovering() and binding.binding_id != null)
                Fact.of(self, try discoverBinding(self, binding.binding_id.?, env))
            else
                try expr(self, binding.expr, env);
            try summary.merge(fact.access);
            if (names.isDiscardBindingName(binding.name)) return;
            if (binding.binding_id) |id| try self.addWrite(summary, .{ .placement_binding = .{ .id = id, .name = binding.name } });
            if (policy == .scheduled) try self.addWrite(summary, Resource.makeVariable(self.variable_scope, binding.name));
            // Scheduled bindings are read from their discovered values.
            if (binding.binding_id == null) try env.put(binding.name, fact.value);
        },
        .property_set => |assignment| {
            if (self.checking_display) return self.rejectDisplayWrite();
            const target = try expr(self, assignment.target, env);
            try summary.merge(target.access);
            const value = try expr(self, assignment.value, env);
            try summary.appendSequential(value.access);
            var receiver = target.value;
            var path = assignment.path.items;
            var owner = receiver.owner;
            while (owner == null and path.len > 1) {
                receiver = try self.memberValue(receiver, path[0].name);
                path = path[1..];
                owner = receiver.owner;
            }
            const property_name = if (path.len == 0) null else try ast.formatRecordPath(self.strings, path);
            const resolved_owner = owner orelse .any;
            // A nested write updates a copy of the page's effective setting,
            // which the page may inherit from the document.
            if (path.len > 1 and resolved_owner == .page) try inheritedRead(self, summary, resolved_owner.page, path[0].name);
            try self.addWrite(summary, Resource.makeProperty(resolved_owner, property_name));
            if (property_name) |name| if (self.tracksAccess()) try summary.defined_settings.define(self.allocator, resolved_owner, name, value.value.present == .yes);
            summary.writes_layout_input = true;
        },
        .constrain => |decl| {
            if (self.checking_display) return self.rejectDisplayWrite();
            const constraint = try expr(self, decl.expr, env);
            try summary.merge(constraint.access);
            if (decl.replacement) |replacement| {
                const source = try expr(self, replacement, env);
                try summary.merge(source.access);
            }
            summary.writes_layout_input = true;
        },
        .expr_stmt => |value| {
            const fact = try expr(self, value, env);
            try summary.merge(fact.access);
        },
        .if_stmt, .return_expr, .return_void => unreachable,
    }
}

/// The value of a scheduled binding's initializer, evaluated in its own
/// page or document and in the environment of the names it references.
pub fn bindingValue(self: *Interpreter, id: u32, env: *const Env) anyerror!Value {
    const previous = self.bindings.active;
    self.bindings.active = id;
    defer self.bindings.active = previous;
    const target = self.state.scheduled_bindings.items[id];
    const previous_page = self.current_page;
    const previous_scope = self.scope;
    const previous_variables = self.variable_scope;
    defer {
        self.current_page = previous_page;
        self.scope = previous_scope;
        self.variable_scope = previous_variables;
    }
    self.variable_scope = self.bindingScope(id);
    self.current_page = if (self.variable_scope == .page) self.variable_scope.page else null;
    self.scope = if (target.page_index != null) .page else .document;
    return (try expr(self, target.initializer.*, env)).value;
}

fn discoverBinding(self: *Interpreter, id: u32, env: *const Env) !Value {
    // Each round captures the binding's environment again.
    self.input_reads += 1;
    const target = self.state.scheduled_bindings.items[id];
    const captured = try self.bindings.capture(id, target.initializer.*, env, &self.capture_index);
    const value = try bindingValue(self, id, &captured);
    if (try self.bindings.publish(id, value)) self.inputs_changed = true;
    return value;
}

/// Reads of a registration's group structure are satisfied by the
/// registration itself: only user displays create later structure.
fn closeRegisteredStructureReads(self: *Interpreter, summary: *AccessSummary) void {
    var index: usize = 0;
    while (index < summary.reads.items.len) {
        if (isRegisteredStructureRead(self, summary.reads.items[index])) {
            _ = summary.reads.orderedRemove(index);
        } else index += 1;
    }
}

fn isRegisteredStructureRead(self: *Interpreter, read: Resource) bool {
    if (read != .objects) return false;
    const call = read.objects.placement.call orelse return false;
    const plan_index = self.state.displays.call_targets.get(call) orelse return false;
    const plan = self.state.displays.plans.items[plan_index];
    // Once a root reference exists, all of its input-group structure is
    // registered. A user display is the only source of later children.
    for (plan.steps.items) |step| {
        const member = Resource{ .objects = .{
            .input_type = step.input,
            .placement = .exact(call, step.path),
        } };
        if (!member.intersects(read)) continue;
        var ancestor = step.parent;
        while (ancestor) |parent| {
            if (plan.steps.items[parent].target != .group) return false;
            ancestor = plan.steps.items[parent].parent;
        }
    }
    return true;
}
