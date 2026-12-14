const std = @import("std");
const build_options = @import("build_options");
const utils = @import("utils");

const ffi = @import("syntax_highlight/ffi.zig");
const predicates = @import("syntax_highlight/predicates.zig");

const Allocator = std.mem.Allocator;
const query_read_limit = 1024 * 1024;

const TSLanguage = ffi.TSLanguage;
const TSQuery = ffi.TSQuery;
const TSQueryError = ffi.TSQueryError;

extern fn tree_sitter_ss() *const TSLanguage;
extern fn tree_sitter_bash() *const TSLanguage;
extern fn tree_sitter_c() *const TSLanguage;
extern fn tree_sitter_cpp() *const TSLanguage;
extern fn tree_sitter_css() *const TSLanguage;
extern fn tree_sitter_diff() *const TSLanguage;
extern fn tree_sitter_go() *const TSLanguage;
extern fn tree_sitter_html() *const TSLanguage;
extern fn tree_sitter_java() *const TSLanguage;
extern fn tree_sitter_javascript() *const TSLanguage;
extern fn tree_sitter_json() *const TSLanguage;
extern fn tree_sitter_julia() *const TSLanguage;
extern fn tree_sitter_python() *const TSLanguage;
extern fn tree_sitter_rust() *const TSLanguage;
extern fn tree_sitter_scheme() *const TSLanguage;
extern fn tree_sitter_toml() *const TSLanguage;
extern fn tree_sitter_typescript() *const TSLanguage;
extern fn tree_sitter_tsx() *const TSLanguage;
extern fn tree_sitter_yaml() *const TSLanguage;
extern fn tree_sitter_zig() *const TSLanguage;

const LanguageDefinition = struct {
    parser_name: []const u8,
    load: *const fn () callconv(.c) *const TSLanguage,
    query_name: []const u8,
    query_source: []const u8,
    health_sample: []const u8,
};

// tree-sitter-typescript's highlights only add TypeScript forms to the
// JavaScript query, so both grammars use the JavaScript patterns first.
const typescript_highlight_query = build_options.javascript_highlight_query ++ "\n" ++ build_options.typescript_highlight_query;

const language_definitions = [_]LanguageDefinition{
    .{
        .parser_name = "ss",
        .load = tree_sitter_ss,
        .query_name = "builtin:ss",
        .query_source = build_options.ss_highlight_query,
        .health_sample = "page sample\ntext!(\"hello\")\nend\n",
    },
    .{
        .parser_name = "bash",
        .load = tree_sitter_bash,
        .query_name = "builtin:bash",
        .query_source = build_options.bash_highlight_query,
        .health_sample = "echo \"$HOME\"\n",
    },
    .{
        .parser_name = "c",
        .load = tree_sitter_c,
        .query_name = "builtin:c",
        .query_source = build_options.c_highlight_query,
        .health_sample = "#include <stdio.h>\nint main(void) { return 0; }\n",
    },
    .{
        .parser_name = "cpp",
        .load = tree_sitter_cpp,
        .query_name = "builtin:cpp",
        .query_source = build_options.cpp_highlight_query,
        .health_sample = "class Sample { public: auto method() { return nullptr; } };\n",
    },
    .{
        .parser_name = "css",
        .load = tree_sitter_css,
        .query_name = "builtin:css",
        .query_source = build_options.css_highlight_query,
        .health_sample = "body { color: red; }\n",
    },
    .{
        .parser_name = "diff",
        .load = tree_sitter_diff,
        .query_name = "builtin:diff",
        .query_source = build_options.diff_highlight_query,
        .health_sample = "--- a/sample.txt\n+++ b/sample.txt\n@@ -1 +1 @@\n-before\n+after\n",
    },
    .{
        .parser_name = "go",
        .load = tree_sitter_go,
        .query_name = "builtin:go",
        .query_source = build_options.go_highlight_query,
        .health_sample = "package main\nfunc main() { println(\"hello\") }\n",
    },
    .{
        .parser_name = "html",
        .load = tree_sitter_html,
        .query_name = "builtin:html",
        .query_source = build_options.html_highlight_query,
        .health_sample = "<!doctype html><p class=\"sample\">hello</p>\n",
    },
    .{
        .parser_name = "java",
        .load = tree_sitter_java,
        .query_name = "builtin:java",
        .query_source = build_options.java_highlight_query,
        .health_sample = "class Main { public static void main(String[] args) { System.out.println(\"hello\"); } }\n",
    },
    .{
        .parser_name = "javascript",
        .load = tree_sitter_javascript,
        .query_name = "builtin:javascript",
        .query_source = build_options.javascript_highlight_query,
        .health_sample = "function main() { return 1; }\n",
    },
    .{
        .parser_name = "json",
        .load = tree_sitter_json,
        .query_name = "builtin:json",
        .query_source = build_options.json_highlight_query,
        .health_sample = "{\"name\": true, \"count\": 1}\n",
    },
    .{
        .parser_name = "julia",
        .load = tree_sitter_julia,
        .query_name = "builtin:julia",
        .query_source = build_options.julia_highlight_query,
        .health_sample = "function f(x)\n  x + 1\nend\n",
    },
    .{
        .parser_name = "python",
        .load = tree_sitter_python,
        .query_name = "builtin:python",
        .query_source = build_options.python_highlight_query,
        .health_sample = "def f(x):\n    return x + 1\n",
    },
    .{
        .parser_name = "rust",
        .load = tree_sitter_rust,
        .query_name = "builtin:rust",
        .query_source = build_options.rust_highlight_query,
        .health_sample = "fn main() { let value = 1; }\n",
    },
    .{
        .parser_name = "scheme",
        .load = tree_sitter_scheme,
        .query_name = "builtin:scheme",
        .query_source = build_options.scheme_highlight_query,
        .health_sample = "(define (square x) (* x x))\n(display (square 2))\n",
    },
    .{
        .parser_name = "toml",
        .load = tree_sitter_toml,
        .query_name = "builtin:toml",
        .query_source = build_options.toml_highlight_query,
        .health_sample = "name = \"ss\"\ncount = 1\n",
    },
    .{
        .parser_name = "typescript",
        .load = tree_sitter_typescript,
        .query_name = "builtin:typescript",
        .query_source = typescript_highlight_query,
        .health_sample = "const value: number = 1;\n",
    },
    .{
        .parser_name = "tsx",
        .load = tree_sitter_tsx,
        .query_name = "builtin:typescript",
        .query_source = typescript_highlight_query,
        .health_sample = "const value = <div>{1}</div>;\n",
    },
    .{
        .parser_name = "yaml",
        .load = tree_sitter_yaml,
        .query_name = "builtin:yaml",
        .query_source = build_options.yaml_highlight_query,
        .health_sample = "name: ss\nitems:\n  - one\n",
    },
    .{
        .parser_name = "zig",
        .load = tree_sitter_zig,
        .query_name = "builtin:zig",
        .query_source = build_options.zig_highlight_query,
        .health_sample = "pub fn main() void { const value = 1; }\n",
    },
};

pub const tree_sitter_language_version: u32 = @import("core").tree_sitter_abi.TREE_SITTER_LANGUAGE_VERSION;
pub const tree_sitter_min_compatible_language_version: u32 = @import("core").tree_sitter_abi.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION;

pub const Span = @import("highlight_spans.zig").Span;

pub const Failure = union(enum) {
    none,
    query_read: struct {
        path: []const u8,
        cause: anyerror,
    },
    query_invalid: struct {
        path: []const u8,
        offset: u32,
        error_type: TSQueryError,
    },

    pub fn messageAlloc(self: Failure, allocator: Allocator) !?[]u8 {
        return switch (self) {
            .none => null,
            .query_read => |failure| blk: {
                var reason_buf: [256]u8 = undefined;
                break :blk try std.fmt.allocPrint(
                    allocator,
                    "highlight query '{s}' could not be read: {s}",
                    .{ failure.path, utils.err.formatErrorReason(&reason_buf, failure.cause) },
                );
            },
            .query_invalid => |failure| try std.fmt.allocPrint(
                allocator,
                "highlight query '{s}' is invalid at byte {d} ({s})",
                .{ failure.path, failure.offset, @tagName(failure.error_type) },
            ),
        };
    }
};

pub const TreeSitterHealthStatus = enum {
    ok,
    warning,
    fail,
};

pub const TreeSitterHealthItem = struct {
    name: []u8,
    parser: []u8,
    query: []u8,
    status: TreeSitterHealthStatus,
    detail: []u8,
    capture_count: usize = 0,
    mapped_capture_count: usize = 0,

    pub fn deinit(self: *TreeSitterHealthItem, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.parser);
        allocator.free(self.query);
        allocator.free(self.detail);
    }
};

pub const TreeSitterHealthReport = struct {
    configured_languages: usize,
    failures: usize,
    warnings: usize,
    items: []TreeSitterHealthItem,

    pub fn deinit(self: *TreeSitterHealthReport, allocator: Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

pub const Cache = @import("syntax_highlight/cache.zig").Cache;
pub const Result = @import("syntax_highlight/cache.zig").Result;
pub fn languageForConfiguration(configured: *const utils.highlight.Language) !*const TSLanguage {
    return builtinTreeSitterLanguage(configured.parser) orelse error.UnknownTreeSitterLanguage;
}

pub const Query = struct {
    allocator: Allocator,
    language: *const TSLanguage,
    handle: *TSQuery,
    predicates: predicates.Table,

    pub fn init(allocator: Allocator, language: *const TSLanguage, source: []const u8, path: []const u8, failure: *Failure) !Query {
        var offset: u32 = 0;
        var error_type: TSQueryError = .none;
        const handle = ffi.ts_query_new(language, @ptrCast(source.ptr), @intCast(source.len), &offset, &error_type) orelse {
            failure.* = .{ .query_invalid = .{ .path = path, .offset = offset, .error_type = error_type } };
            return error.TreeSitterQueryFailed;
        };
        errdefer ffi.ts_query_delete(handle);
        const table = try predicates.Table.compile(allocator, handle);
        return .{ .allocator = allocator, .language = language, .handle = handle, .predicates = table };
    }

    pub fn deinit(self: *Query) void {
        self.predicates.deinit(self.allocator);
        ffi.ts_query_delete(self.handle);
    }

    pub fn collect(self: *const Query, allocator: Allocator, io: std.Io, content: []const u8) !std.ArrayList(Span) {
        try std.Io.checkCancel(io);
        var collector = SpanCollector{ .allocator = allocator, .content_len = content.len };
        errdefer collector.spans.deinit(allocator);
        if (content.len > std.math.maxInt(u32)) return collector.spans;
        const parser = ffi.ts_parser_new() orelse return error.TreeSitterParserCreateFailed;
        defer ffi.ts_parser_delete(parser);
        if (!ffi.ts_parser_set_language(parser, self.language)) return error.TreeSitterLanguageRejected;
        const tree = ffi.ts_parser_parse_string(parser, null, @ptrCast(content.ptr), @intCast(content.len)) orelse return error.TreeSitterParseFailed;
        defer ffi.ts_tree_delete(tree);
        try std.Io.checkCancel(io);
        try self.visitCaptures(allocator, io, ffi.ts_tree_root_node(tree), content, &collector);
        std.mem.sort(Span, collector.spans.items, {}, spanLessThan);
        return collector.spans;
    }

    // Reports each capture whose match satisfies its pattern's predicates.
    // Rejected matches are removed so that none of their captures appear.
    fn visitCaptures(self: *const Query, allocator: Allocator, io: std.Io, root: ffi.TSNode, content: []const u8, visitor: anytype) !void {
        const cursor = ffi.ts_query_cursor_new() orelse return error.TreeSitterQueryCursorCreateFailed;
        defer ffi.ts_query_cursor_delete(cursor);
        const scratch = try allocator.alloc(u32, self.predicates.scratch_length);
        defer allocator.free(scratch);
        @memset(scratch, 0);
        ffi.ts_query_cursor_exec(cursor, self.handle, root);
        var match = std.mem.zeroes(ffi.TSQueryMatch);
        var capture_index: u32 = 0;
        while (ffi.ts_query_cursor_next_capture(cursor, &match, &capture_index)) {
            try std.Io.checkCancel(io);
            if (capture_index >= match.capture_count) continue;
            if (!self.predicates.matches(&match, content, scratch)) {
                ffi.ts_query_cursor_remove_match(cursor, match.id);
                continue;
            }
            const capture = match.captures[capture_index];
            var name_length: u32 = 0;
            const name = ffi.ts_query_capture_name_for_id(self.handle, capture.index, &name_length) orelse continue;
            try visitor.visit(name[0..name_length], ffi.ts_node_start_byte(capture.node), ffi.ts_node_end_byte(capture.node));
        }
    }
};

const SpanCollector = struct {
    allocator: Allocator,
    content_len: usize,
    spans: std.ArrayList(Span) = .empty,

    fn visit(self: *SpanCollector, name: []const u8, start: usize, end: usize) !void {
        const role = utils.highlight.roleForCapture(name) orelse return;
        if (start >= end or end > self.content_len) return;
        try self.spans.append(self.allocator, .{ .start = start, .end = end, .role = role });
    }
};

const CaptureCounter = struct {
    captures: usize = 0,
    mapped: usize = 0,

    fn visit(self: *CaptureCounter, name: []const u8, _: usize, _: usize) !void {
        self.captures += 1;
        if (utils.highlight.roleForCapture(name) != null) self.mapped += 1;
    }
};

pub fn treeSitterHealthReport(
    allocator: Allocator,
    io: std.Io,
    languages: []const utils.highlight.Language,
) !TreeSitterHealthReport {
    var items = std.ArrayList(TreeSitterHealthItem).empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    var failures: usize = 0;
    var warnings: usize = 0;
    for (languages) |language| {
        var item = try checkTreeSitterLanguageHealth(allocator, io, language);
        const status = item.status;
        items.append(allocator, item) catch |err| {
            item.deinit(allocator);
            return err;
        };
        switch (status) {
            .ok => {},
            .warning => warnings += 1,
            .fail => failures += 1,
        }
    }

    return .{
        .configured_languages = languages.len,
        .failures = failures,
        .warnings = warnings,
        .items = try items.toOwnedSlice(allocator),
    };
}

fn checkTreeSitterLanguageHealth(
    allocator: Allocator,
    io: std.Io,
    language: utils.highlight.Language,
) !TreeSitterHealthItem {
    const parser_language = languageForConfiguration(&language) catch |err| {
        var reason_buf: [256]u8 = undefined;
        return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "language load failed: {s}", .{utils.err.formatErrorReason(&reason_buf, err)});
    };

    var query_source = loadHighlightQuerySource(allocator, io, &language) catch |err| {
        var reason_buf: [256]u8 = undefined;
        return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "query load failed: {s}", .{utils.err.formatErrorReason(&reason_buf, err)});
    };
    defer query_source.deinit(allocator);
    if (query_source.text.len == 0) {
        return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "query source is empty", .{});
    }

    const parser = ffi.ts_parser_new() orelse {
        return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "parser creation failed", .{});
    };
    defer ffi.ts_parser_delete(parser);
    if (!ffi.ts_parser_set_language(parser, parser_language)) {
        return makeTreeSitterLanguageRejectedHealthItem(allocator, language);
    }

    const sample = treeSitterHealthSample(language.parser);
    const tree = ffi.ts_parser_parse_string(parser, null, @ptrCast(sample.ptr), @intCast(sample.len)) orelse {
        return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "sample parse failed", .{});
    };
    defer ffi.ts_tree_delete(tree);

    var failure: Failure = .none;
    var query = Query.init(allocator, parser_language, query_source.text, language.query, &failure) catch |err| switch (err) {
        error.TreeSitterQueryFailed => return makeTreeSitterHealthItem(
            allocator,
            language,
            .fail,
            0,
            0,
            "query compile failed at byte {d}: {s}",
            .{ failure.query_invalid.offset, @tagName(failure.query_invalid.error_type) },
        ),
        else => return err,
    };
    defer query.deinit();

    var counter = CaptureCounter{};
    query.visitCaptures(allocator, io, ffi.ts_tree_root_node(tree), sample, &counter) catch |err| switch (err) {
        error.TreeSitterQueryCursorCreateFailed => {
            return makeTreeSitterHealthItem(allocator, language, .fail, 0, 0, "query cursor creation failed", .{});
        },
        else => return err,
    };
    const capture_count = counter.captures;
    const mapped_capture_count = counter.mapped;

    if (query.predicates.first_issue) |issue| {
        return makeTreeSitterHealthItem(
            allocator,
            language,
            .warning,
            capture_count,
            mapped_capture_count,
            "query disables {d} pattern(s); first at byte {d}: {s} #{s}",
            .{
                query.predicates.disabled_patterns,
                ffi.ts_query_start_byte_for_pattern(query.handle, issue.pattern_index),
                issue.reason.describe(),
                issue.predicate,
            },
        );
    }
    if (capture_count == 0) {
        return makeTreeSitterHealthItem(allocator, language, .warning, capture_count, mapped_capture_count, "query compiled but sample produced no captures", .{});
    }
    if (mapped_capture_count == 0) {
        return makeTreeSitterHealthItem(allocator, language, .warning, capture_count, mapped_capture_count, "query captures do not map to ss highlight roles", .{});
    }
    return makeTreeSitterHealthItem(
        allocator,
        language,
        .ok,
        capture_count,
        mapped_capture_count,
        "parser/query ok; captures={d}, mapped={d}",
        .{ capture_count, mapped_capture_count },
    );
}

fn makeTreeSitterLanguageRejectedHealthItem(
    allocator: Allocator,
    language: utils.highlight.Language,
) !TreeSitterHealthItem {
    if (builtinTreeSitterLanguage(language.parser) != null) {
        return makeTreeSitterHealthItem(
            allocator,
            language,
            .fail,
            0,
            0,
            "parser rejected language; tree-sitter runtime accepts ABI range {d}..{d}",
            .{ tree_sitter_min_compatible_language_version, tree_sitter_language_version },
        );
    }
    return makeTreeSitterHealthItem(
        allocator,
        language,
        .fail,
        0,
        0,
        "parser rejected language",
        .{},
    );
}

fn makeTreeSitterHealthItem(
    allocator: Allocator,
    language: utils.highlight.Language,
    status: TreeSitterHealthStatus,
    capture_count: usize,
    mapped_capture_count: usize,
    comptime fmt: []const u8,
    args: anytype,
) !TreeSitterHealthItem {
    const name = try allocator.dupe(u8, language.name);
    errdefer allocator.free(name);
    const parser = try allocator.dupe(u8, language.parser);
    errdefer allocator.free(parser);
    const query = try allocator.dupe(u8, language.query);
    errdefer allocator.free(query);
    const detail = try std.fmt.allocPrint(allocator, fmt, args);
    return .{
        .name = name,
        .parser = parser,
        .query = query,
        .status = status,
        .detail = detail,
        .capture_count = capture_count,
        .mapped_capture_count = mapped_capture_count,
    };
}

fn treeSitterHealthSample(parser: []const u8) []const u8 {
    const definition = findLanguageDefinition(parser) orelse return "value\n";
    return definition.health_sample;
}

pub const LoadedHighlightQuery = struct {
    text: []const u8,
    owned: bool = false,

    pub fn deinit(self: *LoadedHighlightQuery, allocator: Allocator) void {
        if (self.owned) allocator.free(self.text);
    }
};

pub fn loadHighlightQuerySource(allocator: Allocator, io: std.Io, configured: *const utils.highlight.Language) !LoadedHighlightQuery {
    if (builtinHighlightQuery(configured.query)) |query| return .{ .text = query };
    return .{
        .text = try utils.fs.readFileAllocLimited(io, allocator, configured.query, .limited(query_read_limit)),
        .owned = true,
    };
}

fn builtinHighlightQuery(query: []const u8) ?[]const u8 {
    for (language_definitions) |definition| {
        if (std.mem.eql(u8, query, definition.query_name)) return definition.query_source;
    }
    return null;
}

const builtin_query_digests = blk: {
    @setEvalBranchQuota(2_000_000);
    var digests: [language_definitions.len]u64 = undefined;
    for (language_definitions, 0..) |definition, index| {
        digests[index] = std.hash.Wyhash.hash(0, definition.query_source);
    }
    break :blk digests;
};

pub fn builtinHighlightQueryDigest(query: []const u8) ?u64 {
    for (language_definitions, builtin_query_digests) |definition, digest| {
        if (std.mem.eql(u8, query, definition.query_name)) return digest;
    }
    return null;
}

fn builtinTreeSitterLanguage(parser: []const u8) ?*const TSLanguage {
    const definition = findLanguageDefinition(parser) orelse return null;
    return definition.load();
}

fn findLanguageDefinition(parser: []const u8) ?*const LanguageDefinition {
    const canonical = utils.highlight.canonicalParserName(parser) orelse return null;
    for (&language_definitions) |*definition| {
        if (std.mem.eql(u8, canonical, definition.parser_name)) return definition;
    }
    return null;
}

fn spanLessThan(_: void, lhs: Span, rhs: Span) bool {
    if (lhs.start != rhs.start) return lhs.start < rhs.start;
    const lhs_len = lhs.end - lhs.start;
    const rhs_len = rhs.end - rhs.start;
    return lhs_len < rhs_len;
}
