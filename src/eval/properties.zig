//! Property writes: node fields, property paths and the object sources of
//! written values.
const std = @import("std");
const core = @import("core");
const ast = @import("ast");
const semantic_env = @import("../language/env.zig");
const SemanticEnv = semantic_env.SemanticEnv;
const toplevel = @import("toplevel.zig");
const eval_expressions = @import("expressions.zig");
const eval_records = @import("records.zig");
const EvalScope = toplevel.EvalScope;
const EvalContext = toplevel.EvalContext;
const reportDuplicatePropertyDefinition = toplevel.reportDuplicatePropertyDefinition;
const evalMemberValue = eval_expressions.evalMemberValue;
const updateRecordFieldPath = eval_records.updateRecordFieldPath;
const materializePropertyRecord = eval_records.materializePropertyRecord;

fn writeNodeFieldValue(
    state: *core.DocumentState,
    node_id: core.NodeId,
    field_name: []const u8,
    value: core.Value,
    origin: core.SourceOrigin,
    scope_depth: u32,
) !void {
    state.setNodeFieldValueWithOrigin(node_id, field_name, value, scope_depth, origin) catch |err| switch (err) {
        error.DuplicatePropertyDefinition => {
            try reportDuplicatePropertyDefinition(state, origin, node_id, field_name);
            return err;
        },
        else => return err,
    };
}

/// Writes `base.path = value`. The checker admits only Document and Page
/// settings as assignment targets; leading path segments may select such a
/// target from a record or placement member first.
pub fn writePropertyPath(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    base: core.Value,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    const state = evaluation.state;
    if (path.len == 0) return;
    var current = try base.clone(state.allocator);
    defer current.deinit(state.allocator);

    var path_index: usize = 0;
    while (current != .document and current != .page) : (path_index += 1) {
        if (path_index == path.len) return error.InvalidValueTag;
        const next = try evalMemberValue(state, current, path[path_index].name);
        current.deinit(state.allocator);
        current = next;
    }
    if (path_index == path.len) return error.InvalidValueTag;
    const node_id = switch (current) {
        .document, .page => |id| id,
        else => unreachable,
    };
    try writePropertyPathToNode(evaluation, page_id, scope, origin, node_id, path[path_index..], value);
}

fn writePropertyPathToNode(
    evaluation: *EvalContext,
    page_id: core.NodeId,
    scope: EvalScope,
    origin: core.SourceOrigin,
    node_id: core.NodeId,
    path: []const ast.RecordPathSegment,
    value: core.Value,
) !void {
    const state = evaluation.state;
    const functions = evaluation.functions;
    if (path.len == 0) return error.ExpectedObject;
    const property_name = path[0].name;
    if (path.len == 1) {
        try writeNodeFieldValue(state, node_id, property_name, value, origin, evaluation.frames.depth);
        return;
    }

    const path_text = try ast.formatRecordPath(state.allocator, path);
    defer state.allocator.free(path_text);
    const node = state.getNode(node_id) orelse return error.UnknownNode;
    const sema = SemanticEnv.init(state, evaluation.declarations, functions).forModule(evaluation.module_id);
    if (node.kind != .document and node.kind != .page) return error.InvalidType;
    const field_type = (sema.settingsField(property_name) orelse return error.InvalidType).value_type;
    if (field_type.kind != .record) return error.InvalidValueTag;
    var record = core.Value{ .record = try materializePropertyRecord(evaluation, page_id, scope, origin, node, property_name, field_type) };
    defer record.deinit(state.allocator);

    var value_copy = try value.clone(state.allocator);
    var value_moved = false;
    defer if (!value_moved) value_copy.deinit(state.allocator);
    // Checking admits only paths through record-typed settings fields.
    try updateRecordFieldPath(state.allocator, &record, path[1..], value_copy);
    value_moved = true;
    state.defineNodeFieldPath(node_id, property_name, path_text, record, evaluation.frames.depth, origin) catch |err| switch (err) {
        error.DuplicatePropertyDefinition => {
            try reportDuplicatePropertyDefinition(state, origin, node_id, path_text);
            return err;
        },
        else => return err,
    };
}

pub fn addValueObjectSources(
    state: *core.DocumentState,
    page_id: core.NodeId,
    module_id: core.SourceModuleId,
    path: []const u8,
    binding_base: ?[]const u8,
    span: ast.Span,
    value: core.Value,
) !void {
    switch (value) {
        .object => |node_id| try state.addObjectSource(node_id, page_id, module_id, path, binding_base, span),
        .record => |record| {
            for (record.fields.items) |field| {
                const field_path = if (path.len == 0)
                    try std.fmt.allocPrint(state.allocator, ".{s}", .{field.name})
                else
                    try std.fmt.allocPrint(state.allocator, "{s}.{s}", .{ path, field.name });
                defer state.allocator.free(field_path);
                try addValueObjectSources(state, page_id, module_id, field_path, binding_base, span, field.value);
            }
        },
        else => {},
    }
}
