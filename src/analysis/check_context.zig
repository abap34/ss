const std = @import("std");
const core = @import("core");
const Type = @import("ast").Type;
const TypeInfo = @import("types.zig").TypeInfo;

/// State shared by one type-checking run: name resolution, declaration
/// visits, scheduled binding facts and inference counters.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    visiting: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    invalid_declarations: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    name_resolution: @import("cache.zig").NameResolutionCache,
    binding_arguments: std.AutoHashMap(u64, []const Type.Substitution),
    binding_infos: std.AutoHashMap(u32, TypeInfo),
    expression_visits: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{
            .allocator = allocator,
            .binding_arguments = .init(allocator),
            .binding_infos = .init(allocator),
            .visiting = .init(allocator),
            .invalid_declarations = .init(allocator),
            .name_resolution = .init(allocator),
        };
    }

    pub fn deinit(self: *Cache) void {
        self.visiting.deinit();
        self.binding_arguments.deinit();
        self.binding_infos.deinit();
        self.invalid_declarations.deinit();
        self.name_resolution.deinit();
    }
};
