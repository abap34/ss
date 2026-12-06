const std = @import("std");
const layout_testing = @import("layout_testing");
const compiler = @import("compiler");
const utils = @import("utils");
const diagnostic_report = @import("diagnostic").report;

const syntax = compiler.syntax;
const lowering = compiler.lowering;
const analysis = compiler.analysis;
const module_loader = compiler.module_loader;
const core = compiler.core;

pub const BodyTextDefaults = struct {
    math_scale: f32,
    inline_math_spacing: f32,
    markdown_table_line_width: f32,
};

pub const ObjectStateExpectation = struct {
    content: ?[]const u8 = null,
    attached: ?bool = null,
    count: usize = 1,
};

pub const OverlaySource = struct {
    path: []const u8,
    source: []const u8,
};

pub const VariableTypeExpectation = struct {
    name: []const u8,
    scope_kind: []const u8,
    scope_name: ?[]const u8 = null,
    type_label: []const u8,
};

fn analyzeAndFinalizeDocumentState(io: std.Io, allocator: std.mem.Allocator, state: *core.DocumentState) !void {
    var execution_graph = (analysis.analyzeDocumentStateWithMode(allocator, state, .evaluation) catch |err| {
        for (state.diagnostics.entries.items) |diagnostic| {
            const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, state);
            defer allocator.free(message);
            std.debug.print("{s}\n", .{message});
        }
        return err;
    }).?;
    defer execution_graph.deinit();
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
    try lowering.evaluateDocument(state, &execution_graph, .{ .io = io });
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
    try solveDocumentAndDiscard(state);
    if (diagnostic_report.hasDocumentStateErrors(state)) return error.DiagnosticsFailed;
}

fn solveDocumentAndDiscard(state: *core.DocumentState) !void {
    var document = try lowering.solveDocument(state, null, .{ .measurement_provider = .{ .context = state, .measure = layout_testing.fixedContentMeasurement } });
    defer document.deinit(state.allocator);
    try document.validate();
}

pub fn buildSource(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{});
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();

    try analyzeAndFinalizeDocumentState(io, allocator, &state);
}

pub fn buildSourceWithOverlay(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlay_path: []const u8,
    overlay_source: []const u8,
) !void {
    const overlays = [_]OverlaySource{
        .{ .path = overlay_path, .source = overlay_source },
    };
    try buildSourceWithOverlays(io, allocator, path, source, &overlays);
}

pub fn buildSourceWithOverlays(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlays: []const OverlaySource,
) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var overlay = module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    for (overlays) |item| try overlay.put(item.path, item.source);

    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{ .overlay = &overlay });
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();

    try analyzeAndFinalizeDocumentState(io, allocator, &state);
}

pub fn expectObjectContent(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source: []const u8, expected: []const u8) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind == .object) {
            if (std.mem.eql(u8, core.nodeDisplayContent(&node), expected)) return;
        }
    }
    return error.ExpectedObjectContentMissing;
}

pub fn expectObjectContentWithOverlays(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlays: []const OverlaySource,
    expected: []const u8,
) !void {
    var state = try buildFinalizedDocumentStateWithOverlays(io, allocator, path, source, overlays);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind == .object) {
            if (std.mem.eql(u8, core.nodeDisplayContent(&node), expected)) return;
        }
    }
    return error.ExpectedObjectContentMissing;
}

pub fn expectObjectProperty(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source: []const u8, key: []const u8, expected: []const u8) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const field = core.nodeField(&node, key) orelse continue;
        const value = core.value_text.propertyString(allocator, field) catch |err| switch (err) {
            error.ExpectedStringArgument => continue,
            else => return err,
        };
        defer if (core.value_text.propertyStringNeedsFree(field)) allocator.free(value);
        if (std.mem.eql(u8, value, expected)) return;
    }
    return error.ExpectedObjectPropertyMissing;
}

/// Reads a field path through records and the patches stored in them, such
/// as the heading patches of a text style.
fn fieldPathValue(root: core.Value, path: []const []const u8) ?core.Value {
    var value = root;
    for (path, 0..) |name, index| {
        if (value == .patch) return core.fields.patchPathValue(value, path[index..]);
        value = core.fields.pathValue(value, &.{name}) orelse return null;
    }
    return value;
}

pub fn expectObjectFieldPath(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    root_key: []const u8,
    field_path: []const []const u8,
    expected: []const u8,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const root = core.nodeField(&node, root_key) orelse continue;
        const value_at_path = fieldPathValue(root, field_path) orelse continue;
        const actual = core.value_text.propertyString(allocator, value_at_path) catch |err| switch (err) {
            error.ExpectedStringArgument => continue,
            else => return err,
        };
        defer if (core.value_text.propertyStringNeedsFree(value_at_path)) allocator.free(actual);
        if (std.mem.eql(u8, actual, expected)) return;
    }
    return error.ExpectedObjectPropertyMissing;
}

pub fn expectObjectFieldPathNone(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    root_key: []const u8,
    field_path: []const []const u8,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const root = core.nodeField(&node, root_key) orelse continue;
        const value_at_path = fieldPathValue(root, field_path) orelse continue;
        if (value_at_path == .none) return;
    }
    return error.ExpectedObjectPropertyMissing;
}

pub fn expectObjectFieldPathWithOverlays(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlays: []const OverlaySource,
    root_key: []const u8,
    field_path: []const []const u8,
    expected: []const u8,
) !void {
    var state = try buildFinalizedDocumentStateWithOverlays(io, allocator, path, source, overlays);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const root = core.nodeField(&node, root_key) orelse continue;
        const value_at_path = fieldPathValue(root, field_path) orelse continue;
        const actual = try core.value_text.propertyString(allocator, value_at_path);
        defer if (core.value_text.propertyStringNeedsFree(value_at_path)) allocator.free(actual);
        if (std.mem.eql(u8, actual, expected)) return;
    }
    return error.ExpectedObjectPropertyMissing;
}

pub fn expectBodyTextDefaults(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected: BodyTextDefaults,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const placement = node.placement orelse continue;
        if (placement.display != .native or placement.display.native != .text) continue;
        const render = core.render_policy.resolve(&state, &node);
        if (render.content != .text) continue;
        const text = &render.content.text;
        try std.testing.expectApproxEqAbs(expected.math_scale, text.math.scale, 0.0001);
        try std.testing.expectApproxEqAbs(expected.inline_math_spacing, text.math.inline_spacing, 0.0001);
        try std.testing.expectApproxEqAbs(expected.markdown_table_line_width, text.markdown.table.gridWidth(), 0.0001);
        return;
    }
    return error.ExpectedObjectContentMissing;
}

pub fn expectResolvedCodePaintIsColorful(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        const render = core.render_policy.resolve(&state, &node);
        if (render.content != .code) continue;
        const colors = render.content.code.style.colors;
        try expectColorDiffers(colors.get(.keyword), colors.get(.plain));
        try expectColorDiffers(colors.get(.function), colors.get(.plain));
        try expectColorDiffers(colors.get(.type), colors.get(.plain));
        try expectColorDiffers(colors.get(.constant), colors.get(.plain));
        try expectColorDiffers(colors.get(.number), colors.get(.plain));
        try expectColorDiffers(colors.get(.operator), colors.get(.plain));
        try expectColorDiffers(colors.get(.comment), colors.get(.plain));
        try expectColorDiffers(colors.get(.string), colors.get(.plain));
        return;
    }
    return error.ExpectedObjectContentMissing;
}

pub fn expectDumpContains(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected: []const []const u8,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    var layouts = try lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(state.allocator);
    const text = try compiler.dump.toOwnedString(allocator, &state, &layouts);
    defer allocator.free(text);
    for (expected) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) return error.ExpectedDumpTextMissing;
    }
}

pub fn expectVariableTypes(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected: []const VariableTypeExpectation,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    var layouts = try lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(state.allocator);
    const text = try compiler.dump.toOwnedString(allocator, &state, &layouts);
    defer allocator.free(text);
    var parsed = try utils.json.parseValue(allocator, text, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.ExpectedDumpTextMissing;
    const root = &parsed.value.object;
    const variables = utils.json.arrayFieldObject(root, "variables") orelse return error.ExpectedDumpTextMissing;

    for (variables.items) |value| {
        if (value != .object) return error.ExpectedDumpTextMissing;
    }
    for (expected) |item| {
        if (!dumpVariableTypeMatches(variables, item)) return error.ExpectedDumpTextMissing;
    }
}

pub fn expectRecordStringDefaultNotEvaluated(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    record_name: []const u8,
    field_name: []const u8,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    for (state.projectSyntax().types.items) |record| {
        if (!std.mem.eql(u8, record.name, record_name)) continue;
        for (record.fields.items) |field| {
            if (!std.mem.eql(u8, field.name, field_name)) continue;
            const default_value = field.default_value orelse return error.ExpectedRecordStringDefaultMissing;
            const literal = switch (default_value.*) {
                .string => |value| value,
                else => return error.ExpectedRecordStringDefaultMissing,
            };
            if (state.stringProvenance(literal.text).len != 0) return error.RecordStringDefaultWasEvaluated;
            return;
        }
    }
    return error.ExpectedRecordStringDefaultMissing;
}

fn dumpVariableTypeMatches(variables: *const utils.json.ValueArray, expected: VariableTypeExpectation) bool {
    for (variables.items) |value| {
        if (value != .object) continue;
        const object = &value.object;
        if (!std.mem.eql(u8, utils.json.stringField(object, "name") orelse "", expected.name)) continue;
        if (!std.mem.eql(u8, utils.json.stringField(object, "scope_kind") orelse "", expected.scope_kind)) continue;
        if (!optionalStringEql(utils.json.stringField(object, "scope_name"), expected.scope_name)) continue;
        if (!std.mem.eql(u8, utils.json.stringField(object, "type") orelse "", expected.type_label)) continue;
        return true;
    }
    return false;
}

fn optionalStringEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null and right == null) return true;
    if (left == null or right == null) return false;
    return std.mem.eql(u8, left.?, right.?);
}

fn expectColorDiffers(left: core.render_paint.Color, right: core.render_paint.Color) !void {
    try std.testing.expect(!colorsEqual(left, right));
}

fn colorsEqual(left: core.render_paint.Color, right: core.render_paint.Color) bool {
    const epsilon = 0.0001;
    return @abs(left.r - right.r) <= epsilon and
        @abs(left.g - right.g) <= epsilon and
        @abs(left.b - right.b) <= epsilon;
}

pub fn expectOverlayDiagnostic(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlay_path: []const u8,
    overlay_source: []const u8,
    expected_origin: []const u8,
    expected_message: []const u8,
) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var overlay = module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    try overlay.put(overlay_path, overlay_source);

    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{ .overlay = &overlay });
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();

    analysis.analyzeDocumentState(allocator, &state) catch {};

    for (state.diagnostics.entries.items) |diagnostic| {
        const origin = diagnostic.origin orelse continue;
        const origin_text = try std.fmt.allocPrint(allocator, "{f}", .{origin});
        defer allocator.free(origin_text);
        if (std.mem.indexOf(u8, origin_text, expected_origin) == null) continue;
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        if (std.mem.indexOf(u8, message, expected_message) != null) return;
    }
    return error.ExpectedDiagnosticMissing;
}

pub fn buildFinalizedDocumentState(io: std.Io, allocator: std.mem.Allocator, path: []const u8, source: []const u8) !core.DocumentState {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{});
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    errdefer state.deinit();

    try analyzeAndFinalizeDocumentState(io, allocator, &state);
    return state;
}

fn buildFinalizedDocumentStateWithOverlays(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    overlays: []const OverlaySource,
) !core.DocumentState {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var overlay = module_loader.SourceOverlay.init(allocator);
    defer overlay.deinit();
    for (overlays) |item| {
        try overlay.put(item.path, item.source);
    }

    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{ .overlay = &overlay });
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    errdefer state.deinit();

    try analyzeAndFinalizeDocumentState(io, allocator, &state);
    return state;
}

/// Answer the source's `^dep?` markers from its execution graph, as the
/// language server does, and expect one answer to contain a message.
pub fn expectDependencyQuery(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected_message: []const u8,
) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{});
    defer index.deinit();
    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();
    var graph = (try analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation)).?;
    defer graph.deinit();
    try analysis.dependency_queries.report(allocator, &state, &graph);
    for (state.diagnostics.entries.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.code(), "DependencyQuery")) continue;
        if (std.mem.indexOf(u8, diagnostic.data.report.message, expected_message) != null) return;
    }
    std.debug.print("Expected dependency query containing '{s}'\n", .{expected_message});
    for (state.diagnostics.entries.items) |diagnostic| {
        if (diagnostic.data == .report) std.debug.print("{s}: {s}\n", .{ diagnostic.code(), diagnostic.data.report.message });
    }
    return error.ExpectedDiagnosticMissing;
}

pub fn expectDiagnostic(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected_origin: []const u8,
    expected_message: []const u8,
) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{});
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();

    analysis.analyzeDocumentState(allocator, &state) catch {};

    for (state.diagnostics.entries.items) |diagnostic| {
        const origin = diagnostic.origin orelse continue;
        const origin_text = try std.fmt.allocPrint(allocator, "{f}", .{origin});
        defer allocator.free(origin_text);
        if (std.mem.indexOf(u8, origin_text, expected_origin) == null) continue;
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        if (std.mem.indexOf(u8, message, expected_message) != null) return;
    }
    std.debug.print("Expected diagnostic containing '{s}' in {s}\n", .{ expected_message, path });
    for (state.diagnostics.entries.items) |diagnostic| {
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        std.debug.print("{s}\n", .{message});
    }
    return error.ExpectedDiagnosticMissing;
}

pub fn expectLoweringErrorDiagnostic(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected_message: []const u8,
) !void {
    const asset_base_dir = std.fs.path.dirname(path) orelse ".";
    var source_buf = try allocator.dupe(u8, source);
    var program = try syntax.parseWithSourceName(allocator, source_buf, path);
    var index = try analysis.loadModuleIndex(allocator, io, asset_base_dir, program, .{});
    defer index.deinit();

    var state = try analysis.buildDocumentStateWithOptions(allocator, path, asset_base_dir, &source_buf, &program, &index, .{});
    defer state.deinit();

    var execution_graph = analysis.analyzeDocumentStateWithMode(allocator, &state, .evaluation) catch null;
    defer if (execution_graph) |*graph| graph.deinit();
    if (!diagnostic_report.hasDocumentStateErrors(&state)) {
        if (execution_graph) |*graph| {
            lowering.evaluateDocument(&state, graph, .{ .io = io }) catch {};
            if (!diagnostic_report.hasDocumentStateErrors(&state)) {
                solveDocumentAndDiscard(&state) catch {};
            }
        }
    }

    for (state.diagnostics.entries.items) |diagnostic| {
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        if (std.mem.indexOf(u8, message, expected_message) != null) return;
    }
    std.debug.print("Expected diagnostic containing '{s}' in {s}\n", .{ expected_message, path });
    for (state.diagnostics.entries.items) |diagnostic| {
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        std.debug.print("{s}\n", .{message});
    }
    return error.ExpectedDiagnosticMissing;
}

pub fn expectLoweredDiagnosticWithOrigin(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected_origin: []const u8,
    expected_message: []const u8,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();
    var layouts = try lowering.solveDocument(&state, null, .{ .measurement_provider = .{ .context = &state, .measure = layout_testing.fixedContentMeasurement } });
    defer layouts.deinit(allocator);
    var diagnostics = std.ArrayList(core.Diagnostic).empty;
    defer diagnostics.deinit(allocator);
    try diagnostics.appendSlice(allocator, state.diagnostics.entries.items);
    for (layouts.pages) |page| try diagnostics.appendSlice(allocator, page.diagnostics);

    for (diagnostics.items) |diagnostic| {
        const origin = diagnostic.origin orelse continue;
        const origin_text = try std.fmt.allocPrint(allocator, "{f}", .{origin});
        defer allocator.free(origin_text);
        if (std.mem.indexOf(u8, origin_text, expected_origin) == null) continue;
        const message = try diagnostic_report.formatDiagnosticLine(allocator, diagnostic, &state);
        defer allocator.free(message);
        if (std.mem.indexOf(u8, message, expected_message) != null) return;
    }
    return error.ExpectedDiagnosticMissing;
}

pub fn expectObjectState(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    expected: ObjectStateExpectation,
) !void {
    var state = try buildFinalizedDocumentState(io, allocator, path, source);
    defer state.deinit();

    var count: usize = 0;
    for (state.graph.nodes.items) |node| {
        if (node.kind != .object) continue;
        if (expected.content) |content| {
            const node_content = core.nodeContent(&node) orelse continue;
            if (!std.mem.eql(u8, node_content, content)) continue;
        }
        if (expected.attached) |attached| {
            if (node.attached != attached) continue;
        }
        count += 1;
    }
    try std.testing.expectEqual(expected.count, count);
}
