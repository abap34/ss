const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const shared = @import("diagnostic");
const ast = @import("ast");
const syntax = @import("../syntax.zig");
const source = utils.source;

pub const Severity = core.DiagnosticSeverity;
pub const Diagnostic = shared.Diagnostic;
pub const SourceId = shared.SourceId;
pub const DiagnosticBag = shared.Bag;

/// Reports a catalog code with the message of the judgment that failed.
pub fn addReport(state: ?*core.DocumentState, origin: core.SourceOrigin, code: core.catalog.Code, comptime fmt: []const u8, args: anytype) !void {
    const sink = state orelse return;
    const message = try std.fmt.allocPrint(sink.allocator, fmt, args);
    try sink.addValidationDiagnostic(.@"error", null, null, origin, .{
        .report = .{ .code = code, .message = message },
    });
}

/// Report an unqualified name that open imports provide with different
/// declarations, listing the modules that define them. Returns whether the
/// name is ambiguous.
pub fn reportAmbiguousName(
    state: ?*core.DocumentState,
    sema: *const @import("../language/env.zig").SemanticEnv,
    origin: core.SourceOrigin,
    namespace: @import("../language/env.zig").Namespace,
    name: []const u8,
) !bool {
    const ambiguity = sema.ambiguity(namespace, name) orelse return false;
    const sink = state orelse return true;
    var modules = std.ArrayList(u8).empty;
    defer modules.deinit(sink.allocator);
    for (ambiguity.slice(), 0..) |module_id, index| {
        if (index != 0) try modules.appendSlice(sink.allocator, ", ");
        const module = sink.moduleById(module_id);
        try modules.print(sink.allocator, "'{s}'", .{if (module) |value| value.spec else "?"});
    }
    try addReport(state, origin, .AmbiguousName, "'{s}' is provided by more than one open import ({s}); select one with 'import m using {{ {s} }}' or qualify it as 'm::{s}'", .{ name, modules.items, name, name });
    return true;
}

pub fn addSyntaxHoles(bag: *DiagnosticBag, path: []const u8, text: []const u8, files: []const ast.SourceFile, holes: syntax.HoleTable) !void {
    if (holes.diagnostics.len == 0) return;
    for (holes.diagnostics) |diagnostic| {
        const location = ast.SourceFile.locate(files, path, text, diagnostic.span);
        const source_id = try bag.registerSource(location.path, location.source);
        var message_buf: [256]u8 = undefined;
        const message = shared.report.formatParseDiagnostic(&message_buf, diagnostic);
        try bag.addAt(source_id, .@"error", @errorName(diagnostic.err), message, .{
            .start = location.span.start,
            .end = location.span.end,
        }, diagnostic.caused_by);
    }
}

pub fn addDocumentStateFrom(bag: *DiagnosticBag, state: *core.DocumentState, start_index: usize) !void {
    std.debug.assert(start_index <= state.diagnostics.entries.items.len);
    var source_ids = std.StringHashMap(shared.SourceId).init(bag.allocator);
    defer source_ids.deinit();
    for (state.diagnostics.entries.items[start_index..]) |diagnostic| try addDiagnostic(bag, &source_ids, state, diagnostic);
}

/// Adds each page's layout diagnostics, every constraint failure among them.
pub fn addLayoutResult(bag: *DiagnosticBag, state: *core.DocumentState, layouts: *const core.layout.Document) !void {
    var source_ids = std.StringHashMap(shared.SourceId).init(bag.allocator);
    defer source_ids.deinit();
    for (layouts.pages) |page| {
        for (page.diagnostics) |diagnostic| try addDiagnostic(bag, &source_ids, state, diagnostic);
        if (!page.converged and page.diagnostics.len == 0) {
            try bag.add(state.projectPath(), state.projectSource(), .@"error", core.catalog.name(.LayoutDidNotConverge), "the page layout did not settle", null, null);
        }
    }
}

/// Adds a document diagnostic with the message, related location and
/// details the CLI prints for it.
fn addDiagnostic(bag: *DiagnosticBag, source_ids: *std.StringHashMap(shared.SourceId), state: *core.DocumentState, diagnostic: core.Diagnostic) !void {
    const headline = try shared.report.formatContextDiagnostic(bag.allocator, diagnostic, state);
    defer bag.allocator.free(headline);
    const details = try shared.report.formatDiagnosticDetails(bag.allocator, diagnostic);
    defer if (details) |text| bag.allocator.free(text);
    const message = if (details) |text| try std.fmt.allocPrint(bag.allocator, "{s}\n\n{s}", .{ headline, text }) else try bag.allocator.dupe(u8, headline);
    defer bag.allocator.free(message);
    const location = diagnosticLocation(state, diagnostic.origin, diagnostic.node_id);
    var related: [1]shared.RelatedInput = undefined;
    var related_len: usize = 0;
    if (shared.report.diagnosticRelated(diagnostic)) |item| {
        const related_location = diagnosticLocation(state, item.origin, null);
        if (related_location.span) |span| {
            related[0] = .{ .path = related_location.path, .text = related_location.source, .span = span, .message = item.label };
            related_len = 1;
        }
    }
    const entry = try source_ids.getOrPut(location.path);
    if (!entry.found_existing) entry.value_ptr.* = try bag.registerSource(location.path, location.source);
    try bag.addRelatedAt(entry.value_ptr.*, diagnostic.severity, diagnostic.code(), message, location.span, null, related[0..related_len]);
}

const DiagnosticLocation = struct {
    path: []const u8,
    source: []const u8,
    span: ?source.ByteSpan,
};

fn diagnosticLocation(state: *core.DocumentState, origin: ?core.SourceOrigin, node_id: ?core.NodeId) DiagnosticLocation {
    var report_path = state.projectPath();
    const report_source = state.projectSource();
    const located = if (origin) |value|
        value.location()
    else if (node_id) |id| blk: {
        const node = state.getNode(id) orelse break :blk null;
        break :blk if (node.origin) |value| value.location() else null;
    } else null;
    const span = if (located) |value| blk: {
        if (value.path) |origin_path| {
            if (state.moduleByPathOrSpec(origin_path)) |module| {
                const location = module.location(value.span);
                return .{ .path = location.path, .source = location.source, .span = location.span };
            } else {
                report_path = origin_path;
            }
        }
        break :blk value.span;
    } else null;
    return .{ .path = report_path, .source = report_source, .span = span };
}
