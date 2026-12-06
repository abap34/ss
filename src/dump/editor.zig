const std = @import("std");
const core = @import("core");

const json = @import("utils").json;

pub fn writeVariablesField(allocator: std.mem.Allocator, root: *json.Object, state: *const core.DocumentState) !void {
    var variables = try root.arrayField("variables");
    for (state.source_map.definitions.items) |definition| {
        if (definition.kind != .variable) continue;
        const info = state.bindingTypeAt(definition.module_id, definition.span_start) orelse continue;
        var item = try variables.objectItem();
        try item.stringField("name", definition.name);
        const type_label = try info.ty.formatAlloc(allocator);
        defer allocator.free(type_label);
        try item.stringField("type", type_label);
        try item.intField("module_id", definition.module_id);
        try item.enumTagField("scope_kind", definition.scope_kind);
        try item.optionalStringField("scope_name", definition.scope_name);
        try item.intField("span_start", definition.span_start);
        try item.intField("span_end", definition.span_end);
        try item.intField("visible_start", definition.visible_start);
        try item.intField("visible_end", definition.visible_end);
        try item.end();
    }
    try variables.end();
}

pub fn writeDefinitionsField(root: *json.Object, state: *core.DocumentState) !void {
    var definitions = try root.arrayField("definitions");
    for (state.source_map.definitions.items) |definition| {
        var item = try definitions.objectItem();
        try item.stringField("name", definition.name);
        try item.enumTagField("kind", definition.kind);
        try item.intField("line", definition.line);
        try item.intField("column", definition.column);
        try item.intField("length", definition.length);
        try item.intField("span_start", definition.span_start);
        try item.intField("span_end", definition.span_end);
        try item.intField("visible_start", definition.visible_start);
        try item.intField("visible_end", definition.visible_end);
        try item.intField("module_id", definition.module_id);
        if (state.moduleById(definition.module_id)) |module| {
            try item.stringField("module_spec", module.spec);
            try item.enumTagField("module_kind", module.kind);
        } else {
            try item.nullField("module_spec");
            try item.stringField("module_kind", "unknown");
        }
        try item.optionalStringField("file", definition.file);
        try item.enumTagField("scope_kind", definition.scope_kind);
        try item.optionalStringField("scope_name", definition.scope_name);
        try item.end();
    }
    try definitions.end();
}
