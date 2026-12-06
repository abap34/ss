const std = @import("std");
const core = @import("core");
const analysis_diagnostics = @import("../analysis/diagnostics.zig");
const protocol = @import("protocol.zig");
const utils = @import("utils");

const source = utils.source;
const LspRange = protocol.Range;

pub const DiagnosticSet = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(LspDiagnostic),

    pub fn init(allocator: std.mem.Allocator) DiagnosticSet {
        return .{ .allocator = allocator, .items = .empty };
    }

    pub fn deinit(self: *DiagnosticSet) void {
        for (self.items.items) |*item| item.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }

    pub fn appendFrom(self: *DiagnosticSet, other: *const DiagnosticSet) !void {
        for (other.items.items) |item| {
            var duplicate = false;
            for (self.items.items) |existing| {
                if (std.mem.eql(u8, existing.uri, item.uri) and std.meta.eql(existing.range, item.range) and
                    existing.severity == item.severity and std.mem.eql(u8, existing.code, item.code) and std.mem.eql(u8, existing.message, item.message))
                {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            try self.items.ensureUnusedCapacity(self.allocator, 1);
            self.items.appendAssumeCapacity(try item.clone(self.allocator));
        }
    }

    pub fn add(
        self: *DiagnosticSet,
        path: []const u8,
        text: []const u8,
        severity: core.DiagnosticSeverity,
        code: []const u8,
        message: []const u8,
        span: ?source.ByteSpan,
    ) !void {
        const primary_span = span orelse source.ByteSpan{ .start = 0, .end = 0 };
        const uri = try protocol.uriFromPath(self.allocator, path);
        const range = protocol.rangeFromSpan(text, primary_span);
        const code_copy = self.allocator.dupe(u8, code) catch |err| {
            self.allocator.free(uri);
            return err;
        };
        const message_copy = self.allocator.dupe(u8, message) catch |err| {
            self.allocator.free(uri);
            self.allocator.free(code_copy);
            return err;
        };
        var diagnostic = LspDiagnostic{
            .uri = uri,
            .range = range,
            .severity = severity,
            .code = code_copy,
            .message = message_copy,
        };
        errdefer diagnostic.deinit(self.allocator);
        try self.items.append(self.allocator, diagnostic);
    }

    pub fn addAnalysisBag(self: *DiagnosticSet, bag: *const analysis_diagnostics.DiagnosticBag) !void {
        var indexes = std.AutoHashMap(analysis_diagnostics.SourceId, source.LineIndex).init(self.allocator);
        defer {
            var values = indexes.valueIterator();
            while (values.next()) |index| index.deinit(self.allocator);
            indexes.deinit();
        }
        for (bag.items.items) |item| {
            const entry = try indexes.getOrPut(item.source_id);
            if (!entry.found_existing) {
                entry.value_ptr.* = .empty;
                entry.value_ptr.* = try source.LineIndex.init(self.allocator, item.source);
            }
            try self.addAnalysisDiagnostic(item, entry.value_ptr.*);
        }
    }

    pub fn appendEditorErrorsJson(
        self: *const DiagnosticSet,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
    ) !void {
        try out.append(allocator, '[');
        var count: usize = 0;
        for (self.items.items) |*item| {
            if (item.severity != .@"error") continue;
            if (count != 0) try out.append(allocator, ',');
            try item.appendEditorJson(allocator, out);
            count += 1;
        }
        try out.append(allocator, ']');
    }

    fn addAnalysisDiagnostic(self: *DiagnosticSet, item: analysis_diagnostics.Diagnostic, source_index: source.LineIndex) !void {
        // The analysis snapshot collects layout diagnostics only when layout
        // runs. Preserve its measured warnings and object-level fit policy here.
        const span = item.span orelse source.ByteSpan{ .start = 0, .end = 0 };
        const uri = try protocol.uriFromPath(self.allocator, item.path);
        errdefer self.allocator.free(uri);
        const code = try self.allocator.dupe(u8, item.code);
        errdefer self.allocator.free(code);
        const message = try self.allocator.dupe(u8, item.message);
        var diagnostic = LspDiagnostic{
            .uri = uri,
            .range = protocol.rangeFromIndex(source_index, span),
            .severity = item.severity,
            .code = code,
            .message = message,
        };
        errdefer diagnostic.deinit(self.allocator);
        for (item.related) |related| {
            const related_uri = try protocol.uriFromPath(self.allocator, related.path);
            const related_message = self.allocator.dupe(u8, related.message) catch |err| {
                self.allocator.free(related_uri);
                return err;
            };
            diagnostic.related_information.append(self.allocator, .{
                .uri = related_uri,
                .range = protocol.rangeFromSpan(related.source, related.span),
                .message = related_message,
            }) catch |err| {
                self.allocator.free(related_uri);
                self.allocator.free(related_message);
                return err;
            };
        }
        try self.items.append(self.allocator, diagnostic);
    }
};

const LspDiagnostic = struct {
    uri: []u8,
    range: LspRange,
    severity: core.DiagnosticSeverity,
    code: []u8,
    message: []u8,
    related_information: std.ArrayList(LspRelatedInformation) = .empty,

    fn clone(self: LspDiagnostic, allocator: std.mem.Allocator) !LspDiagnostic {
        var result = LspDiagnostic{ .uri = &.{}, .range = self.range, .severity = self.severity, .code = &.{}, .message = &.{} };
        errdefer result.deinit(allocator);
        result.uri = try allocator.dupe(u8, self.uri);
        result.code = try allocator.dupe(u8, self.code);
        result.message = try allocator.dupe(u8, self.message);
        try result.related_information.ensureTotalCapacity(allocator, self.related_information.items.len);
        for (self.related_information.items) |item| {
            const uri = try allocator.dupe(u8, item.uri);
            errdefer allocator.free(uri);
            const message = try allocator.dupe(u8, item.message);
            result.related_information.appendAssumeCapacity(.{ .uri = uri, .range = item.range, .message = message });
        }
        return result;
    }

    fn deinit(self: *LspDiagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.uri);
        allocator.free(self.code);
        allocator.free(self.message);
        for (self.related_information.items) |*item| item.deinit(allocator);
        self.related_information.deinit(allocator);
    }

    pub fn appendJson(self: *const LspDiagnostic, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(allocator, "{\"range\":{\"start\":{\"line\":");
        try protocol.appendInt(allocator, out, self.range.start_line);
        try out.appendSlice(allocator, ",\"character\":");
        try protocol.appendInt(allocator, out, self.range.start_character);
        try out.appendSlice(allocator, "},\"end\":{\"line\":");
        try protocol.appendInt(allocator, out, self.range.end_line);
        try out.appendSlice(allocator, ",\"character\":");
        try protocol.appendInt(allocator, out, self.range.end_character);
        try out.appendSlice(allocator, "}},\"severity\":");
        const lsp_severity: i64 = if (self.severity == .@"error") 1 else 2;
        try protocol.appendInt(allocator, out, lsp_severity);
        try out.appendSlice(allocator, ",\"source\":\"ss\",\"code\":");
        try protocol.appendJsonString(allocator, out, self.code);
        try out.appendSlice(allocator, ",\"message\":");
        try protocol.appendJsonString(allocator, out, self.message);
        if (self.related_information.items.len != 0) {
            try out.appendSlice(allocator, ",\"relatedInformation\":[");
            for (self.related_information.items, 0..) |item, index| {
                if (index != 0) try out.append(allocator, ',');
                try item.appendJson(allocator, out);
            }
            try out.append(allocator, ']');
        }
        try out.append(allocator, '}');
    }

    fn appendEditorJson(self: *const LspDiagnostic, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(allocator, "{\"uri\":");
        try protocol.appendJsonString(allocator, out, self.uri);
        try out.appendSlice(allocator, ",\"range\":");
        try protocol.appendRange(allocator, out, self.range);
        try out.appendSlice(allocator, ",\"code\":");
        try protocol.appendJsonString(allocator, out, self.code);
        try out.appendSlice(allocator, ",\"message\":");
        try protocol.appendJsonString(allocator, out, self.message);
        try out.append(allocator, '}');
    }
};

const LspRelatedInformation = struct {
    uri: []u8,
    range: LspRange,
    message: []u8,

    fn deinit(self: *LspRelatedInformation, allocator: std.mem.Allocator) void {
        allocator.free(self.uri);
        allocator.free(self.message);
    }

    fn appendJson(self: *const LspRelatedInformation, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(allocator, "{\"location\":{\"uri\":");
        try protocol.appendJsonString(allocator, out, self.uri);
        try out.appendSlice(allocator, ",\"range\":");
        try protocol.appendRange(allocator, out, self.range);
        try out.appendSlice(allocator, "},\"message\":");
        try protocol.appendJsonString(allocator, out, self.message);
        try out.append(allocator, '}');
    }
};
