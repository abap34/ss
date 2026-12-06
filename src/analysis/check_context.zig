const std = @import("std");
const core = @import("core");
const Type = @import("ast").Type;
const TypeInfo = @import("types.zig").TypeInfo;

/// State shared by one type-checking run: name resolution, declaration
/// visits, scheduled binding facts and inference counters, and the display
/// facts checking records for the display preparation step that follows.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    visiting: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    invalid_declarations: std.HashMap(core.FunctionKey, void, core.FunctionKeyContext, std.hash_map.default_max_load_percentage),
    name_resolution: @import("cache.zig").NameResolutionCache,
    binding_arguments: std.AutoHashMap(u64, []const Type.Substitution),
    binding_infos: std.AutoHashMap(u32, TypeInfo),
    /// The input type of each checked placement call. Display plans are
    /// prepared from these after inference, in the order they were checked.
    placement_inputs: std.ArrayList(PlacementInput) = .empty,
    /// The group type of each checked call that adopts existing placements
    /// instead of displaying inputs, in the order they were checked.
    adoptions: std.ArrayList(Adoption) = .empty,
    expression_visits: usize = 0,

    pub const PlacementInput = struct {
        call: ?u64,
        module_id: core.SourceModuleId,
        input: Type,
        origin: core.SourceOrigin,
    };

    pub const Adoption = struct {
        call: u64,
        group: Type,
    };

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

    pub fn recordPlacementInput(self: *Cache, call: ?u64, module_id: core.SourceModuleId, input: Type, origin: core.SourceOrigin) !void {
        var owned = try input.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        try self.placement_inputs.append(self.allocator, .{ .call = call, .module_id = module_id, .input = owned, .origin = origin });
    }

    pub fn recordAdoption(self: *Cache, call: u64, group: Type) !void {
        var owned = try group.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        try self.adoptions.append(self.allocator, .{ .call = call, .group = owned });
    }

    pub fn deinit(self: *Cache) void {
        for (self.placement_inputs.items) |*placement| placement.input.deinit(self.allocator);
        self.placement_inputs.deinit(self.allocator);
        for (self.adoptions.items) |*adoption| adoption.group.deinit(self.allocator);
        self.adoptions.deinit(self.allocator);
        self.visiting.deinit();
        self.binding_arguments.deinit();
        self.binding_infos.deinit();
        self.invalid_declarations.deinit();
        self.name_resolution.deinit();
    }
};
