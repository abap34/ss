const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const semantic_env = @import("../language/env.zig");
const registry = @import("../language/registry.zig");

const SemanticEnv = semantic_env.SemanticEnv;

const NameResolutionKey = struct {
    module_id: core.SourceModuleId,
    qualifier: ?[]const u8,
    name: []const u8,
};

const NameResolutionKeyContext = struct {
    pub fn hash(_: NameResolutionKeyContext, key: NameResolutionKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.module_id));
        if (key.qualifier) |qualifier| {
            hasher.update(&.{1});
            hasher.update(qualifier);
        } else {
            hasher.update(&.{0});
        }
        hasher.update(key.name);
        return hasher.final();
    }

    pub fn eql(_: NameResolutionKeyContext, left: NameResolutionKey, right: NameResolutionKey) bool {
        if (left.module_id != right.module_id) return false;
        if (!std.mem.eql(u8, left.name, right.name)) return false;
        if (left.qualifier == null or right.qualifier == null) return left.qualifier == null and right.qualifier == null;
        return std.mem.eql(u8, left.qualifier.?, right.qualifier.?);
    }
};

const FunctionResolutionMap = std.HashMap(NameResolutionKey, ?semantic_env.ResolvedFunction, NameResolutionKeyContext, std.hash_map.default_max_load_percentage);
const ConstResolutionMap = std.HashMap(NameResolutionKey, ?semantic_env.ResolvedConst, NameResolutionKeyContext, std.hash_map.default_max_load_percentage);
const PrimitiveResolutionMap = std.HashMap(NameResolutionKey, ?registry.PrimitiveDescriptor, NameResolutionKeyContext, std.hash_map.default_max_load_percentage);

pub const NameResolutionCache = struct {
    functions: FunctionResolutionMap,
    constants: ConstResolutionMap,
    primitives: PrimitiveResolutionMap,

    pub fn init(allocator: std.mem.Allocator) NameResolutionCache {
        return .{
            .functions = FunctionResolutionMap.init(allocator),
            .constants = ConstResolutionMap.init(allocator),
            .primitives = PrimitiveResolutionMap.init(allocator),
        };
    }

    pub fn deinit(self: *NameResolutionCache) void {
        self.primitives.deinit();
        self.constants.deinit();
        self.functions.deinit();
    }

    pub fn reserve(self: *NameResolutionCache, state: *const core.DocumentState) !void {
        try self.functions.ensureTotalCapacity(@intCast(state.functions.count() * 2));
        try self.constants.ensureTotalCapacity(@intCast(state.constants.declarations.count() * 2));
    }

    pub fn resolveValue(self: *NameResolutionCache, sema: *const SemanticEnv, comptime Local: type, callee: ast.CallableName, local: ?Local) !@import("../language/name_resolution.zig").ValueResolution(Local, semantic_env.ResolvedConst, semantic_env.ResolvedFunction) {
        return @import("../language/name_resolution.zig").resolveValue(Local, semantic_env.ResolvedConst, semantic_env.ResolvedFunction, ValueResolver{ .cache = self, .sema = sema }, callee, local);
    }

    const ValueResolver = struct {
        cache: *NameResolutionCache,
        sema: *const SemanticEnv,

        pub fn constant(self: ValueResolver, callee: ast.CallableName) !?semantic_env.ResolvedConst {
            return self.cache.resolvedConst(self.sema, callee);
        }

        pub fn function(self: ValueResolver, callee: ast.CallableName) !?semantic_env.ResolvedFunction {
            return self.cache.resolvedFunction(self.sema, callee);
        }

        pub fn primitive(self: ValueResolver, callee: ast.CallableName) !?registry.PrimitiveDescriptor {
            return self.cache.resolvedPrimitive(self.sema, callee);
        }
    };

    pub fn resolvedFunction(self: *NameResolutionCache, sema: *const SemanticEnv, callee: ast.CallableName) !?semantic_env.ResolvedFunction {
        if (callee.resolution == .intrinsic) return null;
        if (sema.instantiatedFunction(callee)) |resolved| return resolved;
        const key = resolutionKey(sema, callee);
        if (self.functions.get(key)) |cached| return cached;
        const resolved = sema.resolvedFunction(callee);
        try self.functions.put(key, resolved);
        return resolved;
    }

    pub fn resolvedPrimitive(self: *NameResolutionCache, sema: *const SemanticEnv, callee: ast.CallableName) !?registry.PrimitiveDescriptor {
        if (callee.resolution != .lexical) return null;
        const key = resolutionKey(sema, callee);
        if (self.primitives.get(key)) |cached| return cached;
        const resolved = sema.resolvedPrimitive(callee);
        try self.primitives.put(key, resolved);
        return resolved;
    }

    pub fn resolvedConst(self: *NameResolutionCache, sema: *const SemanticEnv, callee: ast.CallableName) !?semantic_env.ResolvedConst {
        if (callee.resolution != .lexical) return null;
        const key = resolutionKey(sema, callee);
        if (self.constants.get(key)) |cached| return cached;
        const resolved = sema.resolvedConst(callee);
        try self.constants.put(key, resolved);
        return resolved;
    }
};

fn resolutionKey(sema: *const SemanticEnv, callee: ast.CallableName) NameResolutionKey {
    return .{
        .module_id = sema.module_id,
        .qualifier = callee.qualifier,
        .name = callee.name,
    };
}
