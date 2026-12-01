//! Closures and scheduled bindings: the two stores of the abstract
//! environment that outlive one activation. Both belong to a pass arena.
const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const domain = @import("domain.zig");
const keys_api = @import("keys.zig");
const captures = @import("../captures.zig");
const scheduled_bindings = @import("../scheduled_bindings.zig");

const Value = domain.Value;
const Label = domain.Label;
const LambdaKey = domain.LambdaKey;
pub const Env = keys_api.Env;

// Syntax and its captured environment form one entry. All entries and their
// immutable captures belong to the analysis pass arena.
pub const Closures = struct {
    pub const Entry = struct {
        lambda: ast.LambdaExpr,
        environment: Env,
    };

    allocator: std.mem.Allocator,
    entries: std.AutoHashMap(LambdaKey, Entry),
    keys: std.StringHashMap(Label),

    pub fn init(allocator: std.mem.Allocator) Closures {
        return .{ .allocator = allocator, .entries = .init(allocator), .keys = .init(allocator) };
    }

    /// The label of `lambda` closed over the names it references in `env`.
    /// Equal captures share one label.
    pub fn register(self: *Closures, module_id: core.SourceModuleId, lambda: ast.LambdaExpr, env: *const Env, references: []const []const u8, keys: *keys_api.Keys) !Label {
        var label = Label{ .lambda = .{ .module_id = module_id, .span = lambda.span, .analysis_id = lambda.analysis_id } };
        const captured = try self.capture(env, references);
        const key = try keys.encode(label, &captured, null);
        defer keys.free(key);
        if (self.keys.get(key)) |existing| return existing;
        label.lambda.capture_id = self.keys.count() + 1;
        try self.entries.put(label.lambda, .{ .lambda = lambda, .environment = captured });
        try self.keys.put(try self.allocator.dupe(u8, key), label);
        return label;
    }

    fn capture(self: *Closures, env: *const Env, references: []const []const u8) !Env {
        var captured = Env.init(self.allocator);
        var scheduled: scheduled_bindings.Scope = .{};
        for (references) |name| {
            if (env.get(name)) |value| {
                try captured.put(name, value);
                continue;
            }
            const outer = env.scheduled orelse continue;
            const id = outer.get(name) orelse continue;
            try scheduled.put(self.allocator, name, id);
        }
        if (scheduled.count() != 0) {
            const scope = try self.allocator.create(scheduled_bindings.Scope);
            scope.* = scheduled;
            captured.scheduled = scope;
        }
        return captured;
    }
};

/// The values of scheduled bindings. Discovery joins each binding's value to
/// a fixed point; a binding that grows revisits the bindings that read it.
pub const Bindings = struct {
    const Entry = struct {
        value: Value,
        environment: ?Env = null,
        names: ?[]const []const u8 = null,
        readers: std.array_hash_map.Auto(u32, void) = .empty,
    };

    allocator: std.mem.Allocator,
    entries: []Entry = &.{},
    active: ?u32 = null,
    pending: std.array_hash_map.Auto(u32, void) = .empty,

    pub fn allocate(self: *Bindings, count: usize) !void {
        self.entries = try self.allocator.alloc(Entry, count);
        @memset(self.entries, .{ .value = Value.init(self.allocator) });
    }

    pub fn beginPass(self: *Bindings) void {
        for (self.entries) |*entry| entry.environment = null;
    }

    pub fn read(self: *Bindings, id: u32) !Value {
        if (id >= self.entries.len) return Value.unknownValue(self.allocator);
        const entry = &self.entries[id];
        if (self.active) |reader| try entry.readers.put(self.allocator, reader, {});
        return entry.value;
    }

    pub fn publish(self: *Bindings, id: u32, value: Value) !bool {
        const entry = &self.entries[id];
        if (!try entry.value.join(value)) return false;
        for (entry.readers.keys()) |reader| {
            if (self.entries[reader].environment != null) try self.pending.put(self.allocator, reader, {});
        }
        return true;
    }

    /// The environment an initializer is evaluated in: the values and
    /// scheduled identities of the names it references.
    pub fn capture(self: *Bindings, id: u32, initializer: ast.Expr, env: *const Env, index: *captures.Index) !Env {
        const entry = &self.entries[id];
        const names = entry.names orelse blk: {
            const names = try index.expressionNames(initializer, &.{});
            entry.names = names;
            break :blk names;
        };
        var captured = Env.init(self.allocator);
        captured.scheduled = env.scheduled;
        for (names) |name| if (env.get(name)) |value| try captured.put(name, value);
        entry.environment = captured;
        return captured;
    }

    pub fn next(self: *Bindings) ?u32 {
        return if (self.pending.pop()) |entry| entry.key else null;
    }
};
