const std = @import("std");
const core = @import("core");

const utils = @import("utils");
const json = utils.json;

pub fn writePageOrderField(root: *json.Object, page_order: []const core.NodeId) !void {
    var array = try root.arrayField("page_order");
    for (page_order) |page_id| try array.intItem(page_id);
    try array.end();
}

const NodeListMap = std.AutoHashMap(core.NodeId, std.ArrayList(core.NodeId));

/// The keys of a node map in ascending order, so the output does not depend
/// on the hash map's iteration order.
fn sortedKeys(allocator: std.mem.Allocator, map: *const NodeListMap) ![]core.NodeId {
    const keys = try allocator.alloc(core.NodeId, map.count());
    var iterator = map.keyIterator();
    var index: usize = 0;
    while (iterator.next()) |key| : (index += 1) keys[index] = key.*;
    std.mem.sort(core.NodeId, keys, {}, std.sort.asc(core.NodeId));
    return keys;
}

pub fn writeContainsField(allocator: std.mem.Allocator, root: *json.Object, contains_map: *const NodeListMap) !void {
    const parents = try sortedKeys(allocator, contains_map);
    defer allocator.free(parents);
    var contains = try root.arrayField("contains");
    for (parents) |parent| {
        var item = try contains.objectItem();
        try item.intField("parent", parent);
        var children = try item.arrayField("children");
        for (contains_map.get(parent).?.items) |child_id| try children.intItem(child_id);
        try children.end();
        try item.end();
    }
    try contains.end();
}

pub fn writePlacementRootsField(
    allocator: std.mem.Allocator,
    root: *json.Object,
    field_name: []const u8,
    roots_map: *const NodeListMap,
) !void {
    const pages = try sortedKeys(allocator, roots_map);
    defer allocator.free(pages);
    var placements = try root.arrayField(field_name);
    for (pages) |page| {
        var item = try placements.objectItem();
        try item.intField("page", page);
        var roots = try item.arrayField("roots");
        for (roots_map.get(page).?.items) |node_id| try roots.intItem(node_id);
        try roots.end();
        try item.end();
    }
    try placements.end();
}

pub fn writeConstraintsField(root: *json.Object, constraints: []const core.Constraint) !void {
    try writeNamedConstraintsField(root, "constraints", constraints);
}

pub fn writeOverriddenConstraintsField(root: *json.Object, constraints: []const core.Constraint) !void {
    try writeNamedConstraintsField(root, "overridden_constraints", constraints);
}

fn writeNamedConstraintsField(root: *json.Object, field_name: []const u8, constraints: []const core.Constraint) !void {
    var array = try root.arrayField(field_name);
    for (constraints) |constraint| {
        var item = try array.objectItem();
        try writeConstraintFields(&item, constraint, "target_node", "source_node", "node");
        try item.end();
    }
    try array.end();
}

pub fn writeConstraintUpdatesField(root: *json.Object, updates: []const core.ConstraintUpdate) !void {
    var array = try root.arrayField("constraint_updates");
    for (updates) |update| {
        var item = try array.objectItem();
        try item.intField("target_node", update.target_node);
        try item.enumTagField("target_anchor", update.target_anchor);
        try item.enumTagField("role", update.role);
        try item.intField("scope_depth", update.scope_depth);
        try item.boolField("active", update.active);
        try core.SourceOrigin.writeJsonField(&item, "origin", update.origin);
        if (update.replacement) |replacement| {
            var relation = try item.objectField("replacement");
            try writeConstraintFields(&relation, replacement, "target_node", "source_node", "node");
            try relation.end();
        } else {
            try item.nullField("replacement");
        }
        try item.end();
    }
    try array.end();
}

fn writeConstraintFields(
    item: *json.Object,
    constraint: core.Constraint,
    target_key: []const u8,
    source_key: []const u8,
    node_source_kind: []const u8,
) !void {
    try item.intField(target_key, constraint.target_node);
    try item.enumTagField("target_anchor", constraint.target_anchor);
    switch (constraint.source) {
        .page => |anchor| {
            try item.stringField("source_kind", "page");
            try item.enumTagField("source_anchor", anchor);
            try item.nullField(source_key);
        },
        .node => |source| {
            try item.stringField("source_kind", node_source_kind);
            try item.enumTagField("source_anchor", source.anchor);
            try item.intField(source_key, source.node_id);
        },
    }
    try item.floatField("offset", constraint.offset);
    try item.floatField("source_extent_factor", constraint.source_extent_factor);
    try item.optionalIntField("extent_node", constraint.extent_node);
    try core.SourceOrigin.writeJsonField(item, "origin", constraint.origin);
    try item.enumTagField("role", constraint.role);
    try item.intField("scope_depth", constraint.scope_depth);
    try item.boolField("from_update", constraint.from_update);
    try item.boolField("default_alignment", constraint.default_alignment);
    try item.boolField("group_split", constraint.group_split);
}
