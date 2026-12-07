const std = @import("std");
const core = @import("core");
const dump_calls = @import("dump/calls.zig");
const dump_core_graph = @import("dump/core_graph.zig");
const dump_declarations = @import("dump/declarations.zig");
const dump_editor = @import("dump/editor.zig");
const dump_layout = @import("dump/layout.zig");
const dump_source = @import("dump/source.zig");
const utils = @import("utils");
const json = utils.json;

/// The version of the dump format described in docs/json-output.md.
/// Version 5 replaced `context_version` and `stage` with this header.
/// Version 6 names the native display of shapes `shape`, keeps a render
/// failure's `cause_code` to catalog codes and names an internal error
/// without one in `cause`.
pub const schema_version = 6;

pub fn toOwnedString(allocator: std.mem.Allocator, state: *core.DocumentState, layouts: *const core.layout.Document) ![]u8 {
    try @import("analysis/index.zig").indexDefinitions(state);
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);

    var root = try json.Object.beginBuffer(allocator, &buffer);
    try root.intField("schema", schema_version);
    try root.stringField("kind", "ss-dump");
    try root.stringField("project_path", state.projectPath());
    try root.intField("project_module_id", state.modules.project_id);
    try root.stringField("asset_base_dir", state.asset_base_dir);

    try dump_source.writeModulesField(allocator, &root, state.modules.entries.items);

    try dump_calls.writeFunctionsField(allocator, &root, state);
    try dump_editor.writeVariablesField(allocator, &root, state);
    try dump_declarations.writeField(&root, allocator, state);
    try dump_editor.writeDefinitionsField(&root, state);

    try root.intField("document_id", state.graph.document_id);
    try dump_layout.writePageOrderField(&root, state.graph.page_order.items);
    try dump_core_graph.writeNodesField(allocator, &root, state, layouts);
    try dump_layout.writeContainsField(allocator, &root, &state.graph.contains);
    try dump_layout.writePlacementRootsField(allocator, &root, "placement_roots", &state.graph.page_placement_roots);
    try dump_layout.writeConstraintsField(&root, state.constraints.active.items);
    try dump_layout.writeConstraintUpdatesField(&root, state.constraints.updates.items);
    try dump_layout.writeOverriddenConstraintsField(&root, state.constraints.overridden.items);
    try writeDiagnosticsField(&root, state.diagnostics.entries.items, layouts);

    try root.end();
    try json.appendNewline(&buffer, allocator);
    return buffer.toOwnedSlice(allocator);
}

fn writeDiagnosticsField(root: *json.Object, diagnostics: []const core.Diagnostic, layouts: *const core.layout.Document) !void {
    var array = try root.arrayField("diagnostics");
    for (diagnostics) |diagnostic| try writeDiagnostic(&array, diagnostic);
    for (layouts.pages) |page| for (page.diagnostics) |diagnostic| try writeDiagnostic(&array, diagnostic);
    try array.end();
}

fn writeDiagnostic(diagnostics: *json.Array, diagnostic: core.Diagnostic) !void {
    var item = try diagnostics.objectItem();
    try item.stringField("code", diagnostic.code());
    try item.enumTagField("phase", diagnostic.phase);
    try item.enumTagField("severity", diagnostic.severity);
    try item.optionalIntField("page_id", diagnostic.page_id);
    try item.optionalIntField("node_id", diagnostic.node_id);
    try core.SourceOrigin.writeJsonField(&item, "origin", diagnostic.origin);
    switch (diagnostic.data) {
        .report => |data| try item.stringField("message", data.message),
        .syntax_error => |data| try item.stringField("message", data.message),
        .user_report => |data| try item.stringField("message", data.message),
        .asset_not_found => |data| {
            try item.stringField("requested_path", data.requested_path);
            try item.stringField("resolved_path", data.resolved_path);
        },
        .asset_invalid => |data| try item.stringField("reason", data.reason),
        .render_failed => |data| {
            try item.stringField("reason", data.reason);
            try item.optionalStringField("cause_code", if (data.cause_code) |code| core.catalog.name(code) else null);
            try item.optionalStringField("cause", data.cause);
        },
        .recursive_function => |data| {
            try item.stringField("function_name", data.function_name);
        },
        .page_overflow => |data| {
            try item.floatField("overflow_left", data.overflow_left);
            try item.floatField("overflow_right", data.overflow_right);
            try item.floatField("overflow_top", data.overflow_top);
            try item.floatField("overflow_bottom", data.overflow_bottom);
        },
        .content_overflow => |data| {
            try item.floatField("required_width", data.required_width);
            try item.floatField("frame_width", data.frame_width);
            try item.floatField("overflow_width", data.overflow_width);
            try item.floatField("required_height", data.required_height);
            try item.floatField("frame_height", data.frame_height);
            try item.floatField("overflow_height", data.overflow_height);
        },
        .layout_nonconvergence => |data| {
            try item.enumTagField("axis", data.axis);
            try item.enumTagField("stage", data.stage);
            try item.intField("iterations", data.iterations);
            try item.intField("limit", data.limit);
        },
        .constraint_failure => |failure| {
            try item.enumTagField("reason", failure.reason);
            try item.optionalEnumTagField("axis", failure.axis);
            if (failure.actual) |value| try item.floatField("actual", value) else try item.nullField("actual");
            if (failure.expected) |value| try item.floatField("expected", value) else try item.nullField("expected");
        },
    }
    try item.end();
}
