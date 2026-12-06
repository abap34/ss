//! Access summaries: the resources an execution unit or function activation
//! may read and write, and the settings it definitely defines.
const std = @import("std");
const core = @import("core");
const settings = @import("../defined_settings.zig");
const resource_model = @import("../resources.zig");

pub const PropertyOwner = resource_model.PropertyOwner;
pub const PropertyKey = resource_model.PropertyKey;
pub const ResourceScope = resource_model.ResourceScope;
pub const PlacementScope = resource_model.PlacementScope;
pub const Resource = resource_model.Resource;
pub const PageId = resource_model.PageId;

pub const AccessSummary = struct {
    allocator: std.mem.Allocator,
    // Reads still needed on entry, writes possible on any path, and settings
    // defined on every successful exit of this execution unit or function.
    reads: std.ArrayList(Resource),
    writes: std.ArrayList(Resource),
    defined_settings: settings.Definitions = .{},
    // Entry reads that can also precede an overlapping write on the same path.
    // All entry reads still depend on writers in other execution units.
    reads_before_write: std.ArrayList(Resource) = .empty,
    selection_reads: std.ArrayList(Resource),
    placements: std.ArrayList(PlacementDefinition) = .empty,
    drawings: std.ArrayList(DrawingDefinition) = .empty,

    depends_on_caller_scope: bool = false,
    writes_layout_input: bool = false,
    places_objects: bool = false,
    // Diagnostics identify the execution unit; no offending resource is retained.
    invalid_selection_mutation: bool = false,
    invalid_drawing_condition: ?core.SourceOrigin = null,

    pub const DrawingDefinition = struct {
        key: u64,
        origin: core.SourceOrigin,
        condition: *AccessSummary,
    };

    pub const PlacementDefinition = struct {
        call_id: u64,
        steps: std.ArrayList(AccessSummary),
        page_scope: ResourceScope,
    };

    pub fn init(allocator: std.mem.Allocator) AccessSummary {
        return .{
            .allocator = allocator,
            .reads = .empty,
            .writes = .empty,
            .selection_reads = .empty,
        };
    }

    pub fn deinit(self: *AccessSummary) void {
        for (self.drawings.items) |drawing| {
            drawing.condition.deinit();
            self.allocator.destroy(drawing.condition);
        }
        self.drawings.deinit(self.allocator);
        for (self.placements.items) |*placement| {
            for (placement.steps.items) |*step| step.deinit();
            placement.steps.deinit(self.allocator);
        }
        self.placements.deinit(self.allocator);
        self.reads.deinit(self.allocator);
        self.writes.deinit(self.allocator);
        self.defined_settings.deinit(self.allocator);
        self.reads_before_write.deinit(self.allocator);
        self.selection_reads.deinit(self.allocator);
    }

    pub fn addRead(self: *AccessSummary, resource: Resource) !void {
        try appendUnique(self.allocator, &self.reads, resource);
    }

    pub fn closeSettingReads(self: *AccessSummary, prior: settings.Definitions) void {
        if (prior.entries.items.len == 0) return;
        closeReads(&self.reads, prior);
        closeReads(&self.reads_before_write, prior);
    }

    fn closeReads(list: *std.ArrayList(Resource), prior: settings.Definitions) void {
        var kept: usize = 0;
        for (list.items) |read| {
            if (prior.satisfies(read)) continue;
            list.items[kept] = read;
            kept += 1;
        }
        list.shrinkRetainingCapacity(kept);
    }

    pub fn checkLaterWrite(self: *AccessSummary, write: Resource, reads: []const Resource) !void {
        if (write != .property) return;
        for (reads) |read| {
            if (read.intersects(write) and settings.Key.fromResource(read) != null)
                try appendUnique(self.allocator, &self.reads_before_write, read);
        }
    }

    pub fn needsOwnWrite(self: AccessSummary, read: Resource) bool {
        // Broad owners retain the conservative graph rule.
        if (settings.Key.fromResource(read) == null) return true;
        for (self.reads_before_write.items) |pending| if (pending.eql(read)) return true;
        return false;
    }

    // Along alternative paths, may-effects are unioned and must facts intersect.
    pub fn mergeArm(self: *AccessSummary, other: AccessSummary, first: bool) !void {
        if (first) try self.defined_settings.include(self.allocator, other.defined_settings) else self.defined_settings.intersect(other.defined_settings);
        try self.mergeEffects(other);
    }

    pub fn addWrite(self: *AccessSummary, resource: Resource) !void {
        try self.checkLaterWrite(resource, self.reads.items);
        try appendUnique(self.allocator, &self.writes, resource);
    }

    pub fn addSelectionRead(self: *AccessSummary, resource: Resource) !void {
        try appendUnique(self.allocator, &self.selection_reads, resource);
        try self.addRead(resource);
    }

    pub fn addDrawing(self: *AccessSummary, key: u64, origin: core.SourceOrigin, condition: AccessSummary) std.mem.Allocator.Error!void {
        for (self.drawings.items) |*existing| if (existing.key == key) {
            try existing.condition.mergeArm(condition, false);
            return;
        };
        const copy = try self.allocator.create(AccessSummary);
        errdefer self.allocator.destroy(copy);
        copy.* = try condition.clone(self.allocator);
        errdefer copy.deinit();
        try self.drawings.append(self.allocator, .{ .key = key, .origin = origin, .condition = copy });
    }

    pub fn merge(self: *AccessSummary, other: AccessSummary) !void {
        // No evaluation order is promised by this composition.
        for (self.writes.items) |write| try self.checkLaterWrite(write, other.reads.items);
        for (other.writes.items) |write| try self.checkLaterWrite(write, self.reads.items);
        try self.defined_settings.include(self.allocator, other.defined_settings);
        try self.mergeEffects(other);
    }

    // Only use for operations that the evaluator executes in this order.
    pub fn appendSequential(self: *AccessSummary, other: AccessSummary) !void {
        for (other.writes.items) |write| try self.checkLaterWrite(write, self.reads.items);
        try self.mergeEffectsAfter(other, self.defined_settings);
        try self.defined_settings.include(self.allocator, other.defined_settings);
    }

    // Union effects of alternative paths, or of fragments whose order has
    // already been accounted for. Do not manufacture a read/write pair here.
    pub fn mergeEffects(self: *AccessSummary, other: AccessSummary) !void {
        try self.mergeEffectsAfter(other, .{});
    }

    fn mergeEffectsAfter(self: *AccessSummary, other: AccessSummary, prior: settings.Definitions) !void {
        for (other.drawings.items) |drawing| try self.addDrawing(drawing.key, drawing.origin, drawing.condition.*);
        for (other.placements.items) |placement| try self.addPlacement(placement);
        try self.reads.ensureUnusedCapacity(self.allocator, other.reads.items.len);
        try self.writes.ensureUnusedCapacity(self.allocator, other.writes.items.len);
        try self.selection_reads.ensureUnusedCapacity(self.allocator, other.selection_reads.items.len);
        for (other.reads.items) |resource| if (!prior.satisfies(resource)) try self.addRead(resource);
        for (other.reads_before_write.items) |read| {
            if (!prior.satisfies(read)) try appendUnique(self.allocator, &self.reads_before_write, read);
        }
        for (other.writes.items) |resource| try appendUnique(self.allocator, &self.writes, resource);
        for (other.selection_reads.items) |resource| try self.addSelectionRead(resource);
        self.depends_on_caller_scope = self.depends_on_caller_scope or other.depends_on_caller_scope;
        self.writes_layout_input = self.writes_layout_input or other.writes_layout_input;
        self.places_objects = self.places_objects or other.places_objects;
        self.invalid_selection_mutation = self.invalid_selection_mutation or other.invalid_selection_mutation;
        if (self.invalid_drawing_condition == null) self.invalid_drawing_condition = other.invalid_drawing_condition;
    }

    pub fn clone(self: AccessSummary, allocator: std.mem.Allocator) std.mem.Allocator.Error!AccessSummary {
        var copied = AccessSummary.init(allocator);
        errdefer copied.deinit();
        for (self.drawings.items) |drawing| try copied.addDrawing(drawing.key, drawing.origin, drawing.condition.*);
        for (self.placements.items) |placement| try copied.addPlacement(placement);
        try copied.reads.ensureTotalCapacity(allocator, @intCast(self.reads.items.len));
        try copied.writes.ensureTotalCapacity(allocator, @intCast(self.writes.items.len));
        try copied.selection_reads.ensureTotalCapacity(allocator, @intCast(self.selection_reads.items.len));
        copied.reads.appendSliceAssumeCapacity(self.reads.items);
        copied.writes.appendSliceAssumeCapacity(self.writes.items);
        try copied.reads_before_write.appendSlice(allocator, self.reads_before_write.items);
        try copied.defined_settings.entries.appendSlice(allocator, self.defined_settings.entries.items);
        copied.selection_reads.appendSliceAssumeCapacity(self.selection_reads.items);
        copied.depends_on_caller_scope = self.depends_on_caller_scope;
        copied.writes_layout_input = self.writes_layout_input;
        copied.places_objects = self.places_objects;
        copied.invalid_selection_mutation = self.invalid_selection_mutation;
        copied.invalid_drawing_condition = self.invalid_drawing_condition;
        return copied;
    }

    pub fn addPlacement(self: *AccessSummary, definition: PlacementDefinition) std.mem.Allocator.Error!void {
        for (self.placements.items) |*existing| {
            if (existing.call_id != definition.call_id) continue;
            std.debug.assert(existing.steps.items.len == definition.steps.items.len);
            for (existing.steps.items, definition.steps.items) |*step, other| try step.mergeArm(other, false);
            if (!existing.page_scope.eql(definition.page_scope)) existing.page_scope = .any;
            return;
        }
        var copied = std.ArrayList(AccessSummary).empty;
        errdefer {
            for (copied.items) |*step| step.deinit();
            copied.deinit(self.allocator);
        }
        try copied.ensureTotalCapacity(self.allocator, definition.steps.items.len);
        for (definition.steps.items) |step| copied.appendAssumeCapacity(try step.clone(self.allocator));
        try self.placements.append(self.allocator, .{ .call_id = definition.call_id, .steps = copied, .page_scope = definition.page_scope });
    }
};

pub const ScopeDisplayName = union(enum) {
    document: []const u8,
    page: []const u8,
    caller,
};

pub const ScopeDisplay = struct {
    scope: ResourceScope,
    name: ScopeDisplayName,
};

pub const AccessSummaryFormatOptions = struct {
    variable_scope_displays: []const ScopeDisplay = &.{},
    pages_scope_displays: []const ScopeDisplay = &.{},
};

pub fn formatAccessSummaryWithOptions(
    allocator: std.mem.Allocator,
    summary: AccessSummary,
    options: AccessSummaryFormatOptions,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "accesses of this statement:");
    var wrote_item = false;
    for (summary.reads.items) |resource| {
        try appendAccessLine(allocator, &out, "read", resource, options);
        wrote_item = true;
    }
    for (summary.writes.items) |resource| {
        try appendAccessLine(allocator, &out, "write", resource, options);
        wrote_item = true;
    }
    if (summary.writes_layout_input) {
        try appendFlagLine(allocator, &out, "writes_layout_input");
        wrote_item = true;
    }
    if (summary.places_objects) {
        try appendFlagLine(allocator, &out, "places_objects");
        wrote_item = true;
    }
    if (summary.invalid_selection_mutation) {
        try appendFlagLine(allocator, &out, "invalid_selection_mutation");
        wrote_item = true;
    }
    if (!wrote_item) try out.appendSlice(allocator, "\n  no reads, writes, or flags");
    return try out.toOwnedSlice(allocator);
}

fn appendAccessLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    access: []const u8,
    resource: Resource,
    options: AccessSummaryFormatOptions,
) !void {
    try out.appendSlice(allocator, "\n  ");
    try out.appendSlice(allocator, access);
    try out.appendSlice(allocator, " ");
    try appendResource(allocator, out, resource, options);
}

fn appendFlagLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), flag: []const u8) !void {
    try out.appendSlice(allocator, "\n  flag ");
    try out.appendSlice(allocator, flag);
}

pub fn appendResource(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    resource: Resource,
    options: AccessSummaryFormatOptions,
) !void {
    switch (resource) {
        .placement_binding => |binding| try out.print(allocator, "PlacementBinding({s}, {d})", .{ binding.name, binding.id }),
        .variable => |variable| {
            try out.appendSlice(allocator, "Variable(");
            try out.appendSlice(allocator, "scope=");
            try appendScope(allocator, out, variable.scope, options.variable_scope_displays);
            try out.appendSlice(allocator, ", name=");
            try out.appendSlice(allocator, variable.name);
            try out.append(allocator, ')');
        },
        .pages => |scope| {
            try out.appendSlice(allocator, "Pages(");
            try out.appendSlice(allocator, "scope=");
            try appendScope(allocator, out, scope, options.pages_scope_displays);
            try out.append(allocator, ')');
        },
        .objects => |members| {
            try out.appendSlice(allocator, "Placements(");
            try out.appendSlice(allocator, "type=");
            if (members.input_type) |ty| {
                try ty.formatInto(allocator, out);
            } else try out.appendSlice(allocator, "*");
            if (members.placement.call) |id| {
                const text = try std.fmt.allocPrint(allocator, "{d}", .{id});
                defer allocator.free(text);
                try out.appendSlice(allocator, ", placement=");
                try out.appendSlice(allocator, text);
            }
            if (members.placement.path.len != 0) {
                try out.appendSlice(allocator, ", path=");
                for (members.placement.path, 0..) |position, index| {
                    const segment = try std.fmt.allocPrint(allocator, "{s}{d}", .{ if (index == 0) "" else "/", position });
                    defer allocator.free(segment);
                    try out.appendSlice(allocator, segment);
                }
            }
            if (!members.placement.depth.eql(.{})) {
                const range = if (members.placement.depth.max) |limit|
                    try std.fmt.allocPrint(allocator, ", depth={d}..{d}", .{ members.placement.depth.min, limit })
                else
                    try std.fmt.allocPrint(allocator, ", depth={d}..", .{members.placement.depth.min});
                defer allocator.free(range);
                try out.appendSlice(allocator, range);
            }
            try out.appendSlice(allocator, ", page=");
            try appendScope(allocator, out, members.page_scope, options.pages_scope_displays);
            try out.append(allocator, ')');
        },
        .property => |property| {
            try out.appendSlice(allocator, "Property(");
            try out.appendSlice(allocator, "owner=");
            try appendPropertyOwner(allocator, out, property.owner, options);
            try out.appendSlice(allocator, ", key=");
            try appendOptionalNameOrAny(allocator, out, property.key.displayName());
            if (property.unless_defined_on) |id| {
                try out.appendSlice(allocator, ", unless defined on ");
                try appendScope(allocator, out, .{ .page = id }, options.pages_scope_displays);
            }
            try out.append(allocator, ')');
        },
    }
}

fn appendScope(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    scope: ResourceScope,
    displays: []const ScopeDisplay,
) !void {
    for (displays) |display| {
        if (scope.eql(display.scope)) {
            try appendScopeDisplayName(allocator, out, display.name);
            return;
        }
    }
    switch (scope) {
        .any => try out.appendSlice(allocator, "*"),
        .document => |id| {
            const text = try std.fmt.allocPrint(allocator, "document:{d}", .{id});
            defer allocator.free(text);
            try out.appendSlice(allocator, text);
        },
        .page => |id| {
            const text = try std.fmt.allocPrint(allocator, "page:{d}", .{id});
            defer allocator.free(text);
            try out.appendSlice(allocator, text);
        },
    }
}

fn appendScopeDisplayName(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: ScopeDisplayName) !void {
    switch (name) {
        .document => |value| {
            try out.appendSlice(allocator, "document:");
            try out.appendSlice(allocator, value);
        },
        .page => |value| {
            try out.appendSlice(allocator, "page:");
            try out.appendSlice(allocator, value);
        },
        .caller => try out.appendSlice(allocator, "caller"),
    }
}

fn appendOptionalNameOrAny(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: ?[]const u8) !void {
    try out.appendSlice(allocator, value orelse "*");
}

fn appendPropertyOwner(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    owner: PropertyOwner,
    options: AccessSummaryFormatOptions,
) !void {
    switch (owner) {
        .any => try out.appendSlice(allocator, "*"),
        .document => try out.appendSlice(allocator, "document"),
        .page => |id| if (id) |n| try appendScope(allocator, out, .{ .page = n }, options.variable_scope_displays) else try out.appendSlice(allocator, "page"),
    }
}

fn appendUnique(allocator: std.mem.Allocator, list: *std.ArrayList(Resource), resource: Resource) !void {
    for (list.items) |existing| {
        if (existing.eql(resource)) return;
    }
    try list.append(allocator, resource);
}
