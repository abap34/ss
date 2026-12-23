const document = @import("document.zig");
const Document = document.Document;
const std = @import("std");
const model = @import("model");
const utils = @import("utils");
const graph = @import("graph.zig");

const json = utils.json;

const Anchor = model.Anchor;
const Constraint = model.Constraint;
const ConstraintSource = model.ConstraintSource;
const NodeId = model.NodeId;
const NodeIndex = std.AutoHashMap(NodeId, usize);

pub const RelationKind = enum {
    explicit,
    fallback,
};

pub const Location = struct {
    path: []u8,
    start: usize,
    end: usize,
};

pub const ConstraintSyntax = model.ConstraintSyntax;

pub const Page = struct {
    id: NodeId,
    width: f32,
    height: f32,
};

pub const Object = struct {
    id: NodeId,
    page_id: NodeId,
    drawn: bool = true,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    /// See `ObjectFrame.width_follows_position`.
    width_follows_position: bool = false,
    /// What the object draws, from its top-left corner.
    ink_bounds: ?model.LayoutBounds = null,
};

pub const Relation = struct {
    kind: RelationKind,
    constraint_index: ?usize,
    page_id: ?NodeId,
    target_node: NodeId,
    target_anchor: Anchor,
    source: ConstraintSource,
    offset: f32,
    axis: model.Axis,
    role: model.ConstraintRole,
    scope_depth: u32,
    from_update: bool,
    origin: ?model.SourceOrigin,
    location: ?Location,
    syntax: ?ConstraintSyntax,
};

/// The ink of an object, or of the single object its display expands to.
fn inkBounds(state: anytype, frames: *const document.ObjectFrames, node_id: NodeId) ?model.LayoutBounds {
    var current = node_id;
    while (true) {
        if (frames.get(current)) |solved| if (solved.measurement) |measurement| if (measurement.ink_bounds) |ink| return ink;
        const node = state.getNode(current) orelse return null;
        const placed = node.placement orelse return null;
        const children = state.childrenOf(current) orelse return null;
        if (placed.display != .expanded or children.len != 1) return null;
        current = children[0];
    }
}

pub const Report = struct {
    allocator: std.mem.Allocator,
    pages: []Page,
    objects: []Object,
    relations: []Relation,
    failure_count: usize,
    page_index_by_id: NodeIndex,
    object_index_by_id: NodeIndex,

    pub fn init(allocator: std.mem.Allocator, state: anytype, layouts: *const Document) !Report {
        var pages = std.ArrayList(Page).empty;
        errdefer pages.deinit(allocator);
        for (state.graph.page_order.items) |page_id| {
            const solved = layouts.pageById(page_id) orelse continue;
            try pages.append(allocator, .{
                .id = page_id,
                .width = solved.frame.width,
                .height = solved.frame.height,
            });
        }

        var frames = try layouts.objectFrames(allocator);
        defer frames.deinit(allocator);
        var objects = std.ArrayList(Object).empty;
        errdefer objects.deinit(allocator);
        for (state.graph.nodes.items) |node| {
            if (node.kind != .object) continue;
            const page_id = state.parentPageOf(node.id) orelse continue;
            const solved = frames.get(node.id) orelse continue;
            try objects.append(allocator, .{
                .id = node.id,
                .page_id = page_id,
                .drawn = state.isDrawn(node.id),
                .x = solved.frame.x,
                .y = solved.frame.y,
                .width = solved.frame.width,
                .height = solved.frame.height,
                .width_follows_position = solved.width_follows_position,
                .ink_bounds = inkBounds(state, &frames, node.id),
            });
        }

        var relations = std.ArrayList(Relation).empty;
        errdefer relations.deinit(allocator);
        errdefer deinitRelationItems(allocator, relations.items);
        for (state.constraints.active.items, 0..) |constraint, constraint_index| {
            if (constraint.default_alignment) continue;
            try appendRelationModel(allocator, &relations, state, .explicit, constraint_index, constraint);
        }
        for (layouts.pages) |solved_page| {
            for (solved_page.fallback_constraints) |constraint| {
                try appendRelationModel(allocator, &relations, state, .fallback, null, constraint);
            }
        }

        const owned_pages = try pages.toOwnedSlice(allocator);
        errdefer allocator.free(owned_pages);
        const owned_objects = try objects.toOwnedSlice(allocator);
        errdefer allocator.free(owned_objects);
        const owned_relations = try relations.toOwnedSlice(allocator);
        errdefer {
            deinitRelationItems(allocator, owned_relations);
            allocator.free(owned_relations);
        }

        var page_index_by_id = NodeIndex.init(allocator);
        errdefer page_index_by_id.deinit();
        try page_index_by_id.ensureTotalCapacity(@intCast(owned_pages.len));
        for (owned_pages, 0..) |page, index| {
            const entry = page_index_by_id.getOrPutAssumeCapacity(page.id);
            if (!entry.found_existing) entry.value_ptr.* = index;
        }

        var object_index_by_id = NodeIndex.init(allocator);
        errdefer object_index_by_id.deinit();
        try object_index_by_id.ensureTotalCapacity(@intCast(owned_objects.len));
        for (owned_objects, 0..) |object, index| {
            const entry = object_index_by_id.getOrPutAssumeCapacity(object.id);
            if (!entry.found_existing) entry.value_ptr.* = index;
        }

        return .{
            .allocator = allocator,
            .pages = owned_pages,
            .objects = owned_objects,
            .relations = owned_relations,
            .failure_count = layouts.failureCount(),
            .page_index_by_id = page_index_by_id,
            .object_index_by_id = object_index_by_id,
        };
    }

    pub fn deinit(self: *Report) void {
        self.page_index_by_id.deinit();
        self.object_index_by_id.deinit();
        self.allocator.free(self.pages);
        self.allocator.free(self.objects);
        deinitRelationItems(self.allocator, self.relations);
        self.allocator.free(self.relations);
        self.* = .{
            .allocator = self.allocator,
            .pages = &.{},
            .objects = &.{},
            .relations = &.{},
            .failure_count = 0,
            .page_index_by_id = NodeIndex.init(self.allocator),
            .object_index_by_id = NodeIndex.init(self.allocator),
        };
    }

    pub fn objectById(self: *const Report, node_id: NodeId) ?Object {
        const index = self.object_index_by_id.get(node_id) orelse return null;
        return self.objects[index];
    }

    pub fn pageById(self: *const Report, page_id: NodeId) ?Page {
        const index = self.page_index_by_id.get(page_id) orelse return null;
        return self.pages[index];
    }
};

fn appendRelationModel(
    allocator: std.mem.Allocator,
    relations: *std.ArrayList(Relation),
    state: anytype,
    kind: RelationKind,
    constraint_index: ?usize,
    constraint: Constraint,
) !void {
    const relation = try initRelation(allocator, state, kind, constraint_index, constraint);
    errdefer deinitRelation(allocator, relation);
    try relations.append(allocator, relation);
}

fn initRelation(
    allocator: std.mem.Allocator,
    state: anytype,
    kind: RelationKind,
    constraint_index: ?usize,
    constraint: Constraint,
) !Relation {
    const origin = if (constraint.origin) |value| try value.clone(allocator) else null;
    errdefer if (origin) |value| value.deinit(allocator);
    const located = try cloneLocation(allocator, state, constraint.origin);
    errdefer if (located) |location| allocator.free(location.path);
    return .{
        .kind = kind,
        .constraint_index = constraint_index,
        .page_id = constraint.page_id,
        .target_node = constraint.target_node,
        .target_anchor = constraint.target_anchor,
        .source = constraint.source,
        .offset = constraint.offset,
        .axis = graph.anchorAxis(constraint.target_anchor),
        .role = constraint.role,
        .scope_depth = constraint.scope_depth,
        .from_update = constraint.from_update,
        .origin = origin,
        .location = located,
        .syntax = state.constraintSyntaxAt(constraint.origin),
    };
}

fn deinitRelationItems(allocator: std.mem.Allocator, relations: []Relation) void {
    for (relations) |relation| deinitRelation(allocator, relation);
}

fn deinitRelation(allocator: std.mem.Allocator, relation: Relation) void {
    if (relation.origin) |origin| origin.deinit(allocator);
    if (relation.location) |location| allocator.free(location.path);
}

fn cloneLocation(allocator: std.mem.Allocator, state: anytype, origin: ?model.SourceOrigin) !?Location {
    const origin_text = origin orelse return null;
    const located = origin_text.location() orelse return null;
    const module = if (located.path) |origin_path| state.moduleByPathOrSpec(origin_path) else state.projectModule();
    if (module) |value| {
        const physical = value.location(located.span);
        return .{ .path = try allocator.dupe(u8, physical.path), .start = physical.span.start, .end = physical.span.end };
    }
    const path = if (module) |value|
        value.originPath()
    else
        located.path orelse state.projectPath();
    return .{
        .path = try allocator.dupe(u8, path),
        .start = located.span.start,
        .end = located.span.end,
    };
}

/// Version 2 added `message` to failures and writes numbers with
/// `utils.json.decimals` decimal places. Version 3 renamed a page's
/// `notes` to `speaker_notes`. Version 4 added `problems`, the layout
/// diagnostics of placements other than constraint failures.
pub const schema_version = 4;

pub fn emptyJson(allocator: std.mem.Allocator) ![]u8 {
    return toJson(allocator, null, &.{});
}

pub fn toJson(allocator: std.mem.Allocator, state: anytype, layouts: *const Document) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);

    var root = try json.Object.beginBuffer(allocator, &buffer);
    try root.intField("schema", schema_version);
    try root.stringField("kind", "ss-layout-conflicts");
    const has_state = @TypeOf(state) != @TypeOf(null);
    try root.stringField("entry_path", if (has_state) state.projectPath() else "");

    var pages = try root.arrayField("pages");
    if (comptime has_state) {
        for (state.graph.page_order.items, 0..) |page_id, index| {
            const page = state.getNode(page_id) orelse continue;
            const solved = layouts.pageById(page_id) orelse continue;
            var item = try pages.objectItem();
            try item.intField("id", page.id);
            try item.intField("index", index + 1);
            try item.stringField("name", page.name);
            const notes = model.nodeField(page, "speaker_notes");
            try item.stringField("speaker_notes", if (notes != null and notes.? == .string) notes.?.string else "");
            try item.boolField("converged", solved.converged);
            const failure: ?[]const u8 = if (solved.validate()) |_| null else |err| @errorName(err);
            try item.optionalStringField("error", failure);
            try item.floatField("width", solved.frame.width);
            try item.floatField("height", solved.frame.height);
            try appendOriginObject(&item, "location", state, page.origin);
            try item.end();
        }
    }
    try pages.end();

    var objects = try root.arrayField("objects");
    if (comptime has_state) {
        var frames = try layouts.objectFrames(allocator);
        defer frames.deinit(allocator);
        for (state.graph.nodes.items) |*node| {
            if (node.kind != .object) continue;
            const page_id = state.parentPageOf(node.id) orelse continue;
            const frame = (frames.get(node.id) orelse continue).frame;
            var item = try objects.objectItem();
            try item.intField("id", node.id);
            try item.intField("page_id", page_id);
            try item.stringField("name", node.name);
            try item.boolField("drawn", state.isDrawn(node.id));
            try item.floatField("x", frame.x);
            try item.floatField("y", frame.y);
            try item.floatField("width", frame.width);
            try item.floatField("height", frame.height);
            try item.boolField("group", graph.isGroupNode(node));
            try appendOriginObject(&item, "location", state, node.origin);
            try item.end();
        }
    }
    try objects.end();

    var relations = try root.arrayField("relations");
    if (comptime has_state) {
        for (state.constraints.active.items, 0..) |constraint, index| {
            try appendRelation(&relations, state, index, "explicit", constraint);
        }
        var fallback_index = state.constraints.active.items.len;
        for (layouts.pages) |solved_page| for (solved_page.fallback_constraints) |constraint| {
            try appendRelation(&relations, state, fallback_index, "fallback", constraint);
            fallback_index += 1;
        };
    }
    try relations.end();

    var failures = try root.arrayField("failures");
    if (comptime has_state) {
        var failure_index: usize = 0;
        for (layouts.pages) |*solved_page| {
            var page_failures = solved_page.constraintFailures();
            while (page_failures.next()) |failure| {
                const index = failure_index;
                failure_index += 1;
                var item = try failures.objectItem();
                try item.intField("index", index);
                try item.stringField("code", model.catalog.name(failure.code()));
                const message = try failure.formatMessage(allocator, state);
                defer allocator.free(message);
                try item.stringField("message", message);
                try item.enumTagField("reason", failure.reason);
                try item.intField("page_id", failure.page_id);
                try item.optionalEnumTagField("axis", failure.axis);
                try item.optionalFloatField("actual", failure.actual);
                try item.optionalFloatField("expected", failure.expected);
                try item.optionalIntField("constraint_index", constraintIndex(state, failure.constraint));
                try item.optionalIntField("existing_constraint_index", if (failure.existing_constraint) |c| constraintIndex(state, c) else null);
                try appendConstraintObject(&item, "constraint", state, failure.constraint);
                if (failure.existing_constraint) |constraint| {
                    try appendConstraintObject(&item, "existing_constraint", state, constraint);
                } else {
                    try item.nullField("existing_constraint");
                }
                if (failure.propagation) |propagation| {
                    try appendPropagationObject(&item, "propagation", propagation);
                } else {
                    try item.nullField("propagation");
                }
                try item.end();
            }
        }
    }
    try failures.end();

    var problems = try root.arrayField("problems");
    if (comptime has_state) {
        for (layouts.pages) |*solved_page| for (solved_page.diagnostics) |diagnostic| {
            try appendProblem(&problems, solved_page.page_id, diagnostic);
        };
    }
    try problems.end();

    try root.end();
    try json.appendNewline(&buffer, allocator);
    return buffer.toOwnedSlice(allocator);
}

/// A layout diagnostic of one placement, with the measures it reports. A
/// constraint failure is in `failures` instead.
fn appendProblem(problems: *json.Array, page_id: model.NodeId, diagnostic: model.Diagnostic) !void {
    if (diagnostic.data == .constraint_failure) return;
    const node_id = diagnostic.node_id orelse return;
    var item = try problems.objectItem();
    try item.stringField("code", diagnostic.code());
    try item.enumTagField("severity", diagnostic.severity);
    try item.intField("page_id", diagnostic.page_id orelse page_id);
    try item.intField("node_id", node_id);
    switch (diagnostic.data) {
        .page_overflow => |data| {
            try item.floatField("overflow_left", data.overflow_left);
            try item.floatField("overflow_right", data.overflow_right);
            try item.floatField("overflow_top", data.overflow_top);
            try item.floatField("overflow_bottom", data.overflow_bottom);
        },
        .content_overflow => |data| {
            try item.floatField("frame_width", data.frame_width);
            try item.floatField("frame_height", data.frame_height);
            try item.floatField("required_width", data.required_width);
            try item.floatField("required_height", data.required_height);
        },
        .report => |data| try item.stringField("message", data.message),
        .user_report => |data| try item.stringField("message", data.message),
        else => {},
    }
    try item.end();
}

fn appendRelation(relations: *json.Array, state: anytype, index: usize, kind: []const u8, constraint: Constraint) !void {
    var item = try relations.objectItem();
    try item.intField("index", index);
    try item.stringField("kind", kind);
    try item.enumTagField("axis", graph.anchorAxis(constraint.target_anchor));
    try appendOriginObject(&item, "location", state, constraint.origin);
    try item.floatField("offset", constraint.offset);
    try appendConstraintExpression(&item, "expression", state, constraint);
    var target = try item.objectField("target");
    try appendNodeEndpoint(&target, state, constraint.target_node, constraint.target_anchor);
    try target.end();
    var source = try item.objectField("source");
    try appendSourceEndpoint(&source, state, constraint.source);
    try source.end();
    try item.end();
}

fn appendConstraintObject(object: *json.Object, field_name: []const u8, state: anytype, constraint: Constraint) !void {
    var child = try object.objectField(field_name);
    try child.optionalIntField("index", constraintIndex(state, constraint));
    try model.SourceOrigin.writeJsonField(&child, "origin", constraint.origin);
    try appendOriginObject(&child, "location", state, constraint.origin);
    try child.enumTagField("axis", graph.anchorAxis(constraint.target_anchor));
    try child.enumTagField("role", constraint.role);
    try child.boolField("from_update", constraint.from_update);
    try child.floatField("offset", constraint.offset);
    try appendConstraintExpression(&child, "expression", state, constraint);
    var target = try child.objectField("target");
    try appendNodeEndpoint(&target, state, constraint.target_node, constraint.target_anchor);
    try target.end();
    var source = try child.objectField("source");
    try appendSourceEndpoint(&source, state, constraint.source);
    try source.end();
    try child.end();
}

fn appendPropagationObject(object: *json.Object, field_name: []const u8, propagation: model.ConstraintPropagation) !void {
    var child = try object.objectField(field_name);
    try child.optionalStringField("target", propagation.target);
    var paths = try child.arrayField("paths");
    for (propagation.paths) |path| {
        var path_object = try paths.objectItem();
        try path_object.stringField("title", path.title);
        var lines = try path_object.arrayField("lines");
        for (path.lines) |line| try lines.stringItem(line);
        try lines.end();
        var sources = try path_object.arrayField("sources");
        for (path.lines, 0..) |_, index| {
            const source = if (index < path.line_sources.len) path.line_sources[index] else null;
            if (source) |text| {
                try sources.stringItem(text);
            } else {
                try sources.nullItem();
            }
        }
        try sources.end();
        try path_object.end();
    }
    try paths.end();
    var result = try child.arrayField("result");
    for (propagation.result) |line| try result.stringItem(line);
    try result.end();
    try child.end();
}

fn appendConstraintExpression(object: *json.Object, field_name: []const u8, state: anytype, constraint: Constraint) !void {
    const text = try constraint.formatExpression(object.allocator, state);
    defer object.allocator.free(text);
    try object.stringField(field_name, text);
}

fn appendNodeEndpoint(object: *json.Object, state: anytype, node_id: NodeId, anchor: Anchor) !void {
    try object.stringField("type", "node");
    try object.intField("node_id", node_id);
    try object.stringField("label", model.nodeLabel(state, node_id));
    try object.stringField("anchor", @tagName(anchor));
}

fn appendSourceEndpoint(object: *json.Object, state: anytype, source: ConstraintSource) !void {
    switch (source) {
        .page => |anchor| {
            try object.stringField("type", "page");
            try object.stringField("label", "page");
            try object.stringField("anchor", @tagName(anchor));
        },
        .node => |node_source| try appendNodeEndpoint(object, state, node_source.node_id, node_source.anchor),
    }
}

fn appendOriginObject(object: *json.Object, field_name: []const u8, state: anytype, origin: ?model.SourceOrigin) !void {
    const origin_text = origin orelse {
        try object.nullField(field_name);
        return;
    };
    const located = origin_text.location() orelse {
        try object.nullField(field_name);
        return;
    };
    var path = state.projectPath();
    var span = located.span;
    const module = if (located.path) |origin_path| state.moduleByPathOrSpec(origin_path) else state.projectModule();
    const loc = if (module) |value| blk: {
        const physical = value.location(located.span);
        path = physical.path;
        span = physical.span;
        break :blk value.lineAndColumn(located.span.start);
    } else blk: {
        path = located.path.?;
        break :blk utils.source.locationAt(state.projectSource(), span.start);
    };

    var child = try object.objectField(field_name);
    try child.stringField("path", path);
    try child.intField("line", loc.line);
    try child.intField("column", loc.column);
    try child.intField("start", span.start);
    try child.intField("end", span.end);
    try child.end();
}

fn constraintIndex(state: anytype, needle: Constraint) ?usize {
    for (state.constraints.active.items, 0..) |constraint, index| {
        if (constraint.identical(needle)) return index;
    }
    return null;
}
