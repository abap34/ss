const std = @import("std");
const ast = @import("ast");
const core = @import("core");

pub const Name = struct {
    qualifier: ?[]const u8 = null,
    name: []const u8,
};

/// A selected value binding. A non-callable local still shadows global values.
pub fn ValueResolution(comptime Local: type, comptime Constant: type, comptime Function: type) type {
    return union(enum) {
        local: Local,
        constant: Constant,
        function: Function,
        primitive: @import("registry.zig").PrimitiveDescriptor,
        /// A built-in operator; the checker selects its overload.
        operator: @import("language_type").operators.Operator,
        unknown,
    };
}

/// Select the binding before checking its type or invoking it. Qualified names
/// cannot resolve to lexical bindings. A primitive is a declaration of the
/// kernel module `std:internal/kernel`, visible only where a module exports
/// it; elaborated syntax reaches primitives intrinsically instead.
pub fn resolveValue(
    comptime Local: type,
    comptime Constant: type,
    comptime Function: type,
    resolver: anytype,
    callee: ast.CallableName,
    local: ?Local,
) !ValueResolution(Local, Constant, Function) {
    if (callee.name_hole != null) return .unknown;
    if (callee.resolution == .intrinsic) {
        if (@import("language_type").operators.lookup(callee.name)) |operator| return .{ .operator = operator };
        const primitive = @import("registry.zig").lookupSyntaxCall(callee.name) orelse return .unknown;
        return .{ .primitive = primitive };
    }
    if (callee.resolution == .function) {
        if (try resolver.function(callee)) |binding| return .{ .function = binding };
        return .unknown;
    }
    if (!callee.isQualified()) {
        if (local) |binding| return .{ .local = binding };
    }
    if (try resolver.constant(callee)) |binding| return .{ .constant = binding };
    if (try resolver.function(callee)) |binding| return .{ .function = binding };
    if (try resolver.primitive(callee)) |primitive| return .{ .primitive = primitive };
    return .unknown;
}

pub const OpenImport = struct {
    unqualified: bool,
    selected: []const ast.ImportDecl.SelectedName = &.{},
    module_id: ?core.SourceModuleId,

    /// The exported name a selection binds here as `name`, if any.
    fn selectedSource(self: OpenImport, name: []const u8, resolver: anytype) ?[]const u8 {
        for (self.selected) |item| {
            if (!shouldContinue(resolver)) return null;
            if (std.mem.eql(u8, item.local(), name)) return item.name;
        }
        return null;
    }
};

pub fn Resolution(comptime Resolved: type) type {
    return union(enum) {
        found: Resolved,
        unknown,
        unknown_alias: []const u8,
        /// Two open imports provide different declarations of the name.
        ambiguous,
    };
}

const ModuleVisitStack = struct {
    items: [256]core.SourceModuleId = undefined,
    len: usize = 0,

    fn push(self: *ModuleVisitStack, module_id: core.SourceModuleId) bool {
        for (self.items[0..self.len]) |item| if (item == module_id) return false;
        if (self.len >= self.items.len) return false;
        self.items[self.len] = module_id;
        self.len += 1;
        return true;
    }

    fn pop(self: *ModuleVisitStack) void {
        self.len -= 1;
    }
};

/// The candidates an unqualified name has among the open imports of a
/// module, when they disagree.
pub const Ambiguity = struct {
    /// The modules that define the competing declarations, in import order.
    modules: [max_candidates]core.SourceModuleId = undefined,
    len: usize = 0,

    pub const max_candidates = 8;

    pub fn slice(self: *const Ambiguity) []const core.SourceModuleId {
        return self.modules[0..self.len];
    }

    fn add(self: *Ambiguity, module_id: core.SourceModuleId) void {
        for (self.slice()) |existing| if (existing == module_id) return;
        if (self.len == max_candidates) return;
        self.modules[self.len] = module_id;
        self.len += 1;
    }
};

/// Resolve a name written in `current_module_id`.
///
/// A qualified name `m::x` denotes `x` in the exports of the module imported
/// as `m`. An unqualified name is looked up, by name and regardless of
/// declaration kind, in this order; the first that provides it decides:
///
/// 1. the module's own declarations, then the names its imports select
///    (`import m using { x }`, or `import m using { y as x }` to rename).
///    When several selected imports bind the same name, the last of them in
///    the source wins, and no diagnostic is reported: `import a using { x }`
///    followed by `import b using { x }` binds `x` to `b::x`;
/// 2. the exports of its open imports (`import m using *`), which must
///    agree on one declaration;
/// 3. the exports of the implicit prelude.
///
/// Open imports do not re-export: a module's exports are its declarations
/// and the names it selects from its imports.
pub fn resolve(comptime Resolved: type, resolver: anytype, current_module_id: core.SourceModuleId, name: Name) Resolution(Resolved) {
    if (!shouldContinue(resolver)) return .unknown;
    if (name.qualifier) |alias| {
        const module_id = resolver.resolveAlias(current_module_id, alias) orelse return .{ .unknown_alias = alias };
        return resolveExport(Resolved, resolver, module_id, name.name);
    }

    if (provides(resolver, current_module_id, name.name)) return resolveExport(Resolved, resolver, current_module_id, name.name);
    switch (openProvider(resolver, current_module_id, name.name, null)) {
        .none => {},
        .ambiguous => return .ambiguous,
        .module => |module_id| return resolveExport(Resolved, resolver, module_id, name.name),
    }
    var index = resolver.implicitImportCount(current_module_id);
    while (index > 0) {
        if (!shouldContinue(resolver)) return .unknown;
        index -= 1;
        const imported_id = resolver.implicitImport(current_module_id, index) orelse continue;
        if (provides(resolver, imported_id, name.name)) return resolveExport(Resolved, resolver, imported_id, name.name);
    }
    return .unknown;
}

/// The modules defining the competing declarations when the open imports of
/// `current_module_id` disagree on an unqualified name it does not declare
/// or select itself.
pub fn ambiguity(resolver: anytype, current_module_id: core.SourceModuleId, name: []const u8) ?Ambiguity {
    if (provides(resolver, current_module_id, name)) return null;
    var result = Ambiguity{};
    return switch (openProvider(resolver, current_module_id, name, &result)) {
        .ambiguous => result,
        else => null,
    };
}

const Provider = union(enum) { none, ambiguous, module: core.SourceModuleId };

fn openProvider(resolver: anytype, module_id: core.SourceModuleId, name: []const u8, candidates: ?*Ambiguity) Provider {
    var provider: ?core.SourceModuleId = null;
    var origin: ?core.SourceModuleId = null;
    var ambiguous = false;
    const count = resolver.explicitImportCount(module_id);
    for (0..count) |index| {
        if (!shouldContinue(resolver)) return .none;
        const import_info = resolver.explicitImport(module_id, index) orelse continue;
        if (!import_info.unqualified) continue;
        const imported_id = import_info.module_id orelse continue;
        const defined_in = exportOrigin(resolver, imported_id, name) orelse continue;
        if (candidates) |list| list.add(defined_in);
        if (origin) |existing| {
            if (existing != defined_in) ambiguous = true;
        } else {
            origin = defined_in;
            provider = imported_id;
        }
    }
    if (ambiguous) return .ambiguous;
    return if (provider) |id| .{ .module = id } else .none;
}

/// Whether the exports of a module contain the name in the resolver's
/// namespace, whatever kind of declaration it denotes.
fn provides(resolver: anytype, module_id: core.SourceModuleId, name: []const u8) bool {
    return exportOrigin(resolver, module_id, name) != null;
}

/// The module defining the declaration a module exports under `name`, in
/// the resolver's namespace: values (functions, constants and primitives)
/// or types.
fn exportOrigin(resolver: anytype, module_id: core.SourceModuleId, name: []const u8) ?core.SourceModuleId {
    return resolver.exportOrigin(module_id, name);
}

/// A module exports its declarations and explicitly selected imported names.
/// Resolution returns the original declaration, including its defining module.
pub fn resolveExport(comptime Resolved: type, resolver: anytype, module_id: core.SourceModuleId, name: []const u8) Resolution(Resolved) {
    var stack = ModuleVisitStack{};
    return resolveInModule(Resolved, resolver, module_id, name, &stack);
}

fn resolveInModule(
    comptime Resolved: type,
    resolver: anytype,
    module_id: core.SourceModuleId,
    name: []const u8,
    stack: *ModuleVisitStack,
) Resolution(Resolved) {
    if (!shouldContinue(resolver) or !stack.push(module_id)) return .unknown;
    defer stack.pop();
    if (resolver.findInModule(module_id, name)) |resolved| return .{ .found = resolved };

    // Selected imports bind their names in the module, after its own
    // declarations. Two selected imports of the same name do not conflict:
    // the imports are searched from the last one back, so the selection
    // that comes last in the source wins. This is the language's rule, not
    // an omission; `tests/modules/exports` pins it.
    var index = resolver.explicitImportCount(module_id);
    while (index > 0) {
        if (!shouldContinue(resolver)) return .unknown;
        index -= 1;
        const import_info = resolver.explicitImport(module_id, index) orelse continue;
        const source_name = import_info.selectedSource(name, resolver) orelse continue;
        const imported_id = import_info.module_id orelse continue;
        switch (resolveInModule(Resolved, resolver, imported_id, source_name, stack)) {
            .found => |resolved| return .{ .found = resolved },
            else => {},
        }
    }
    return .unknown;
}

fn shouldContinue(resolver: anytype) bool {
    if (@hasDecl(@TypeOf(resolver), "shouldContinue")) return resolver.shouldContinue();
    return true;
}
