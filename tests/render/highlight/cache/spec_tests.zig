const std = @import("std");
const allocation_testing = @import("allocation_testing");
const render_compile = @import("render_compile");
const utils = @import("utils");
const testing = std.testing;
const Cache = render_compile.HighlightCache;
const Failure = render_compile.HighlightFailure;

fn language(name: []const u8, parser: []const u8, query: []const u8) utils.highlight.Language {
    return .{ .name = @constCast(name), .parser = @constCast(parser), .query = @constCast(query) };
}

test "highlight cache: equal content and parser-query aliases reuse compiled work" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const languages = [_]utils.highlight.Language{
        language("python", "python", "builtin:python"),
        language("alias", "python", "builtin:python"),
    };
    var failure: Failure = .none;
    const content = "def hello(value):\n  return value + 1\n";
    var first = try cache.highlight(&languages, "python", content, &failure);
    defer first.deinit();
    try testing.expect(first.segments().len > 1);
    const copy = try testing.allocator.dupe(u8, content);
    defer testing.allocator.free(copy);
    var second = try cache.highlight(&languages, "alias", copy, &failure);
    defer second.deinit();
    try testing.expectEqual(first.segments().ptr, second.segments().ptr);
    var changed = try cache.highlight(&languages, "python", "def other():\n  return 2\n", &failure);
    defer changed.deinit();
    const stats = cache.stats();
    try testing.expectEqual(@as(usize, 1), stats.query_compilations);
    try testing.expectEqual(@as(usize, 2), stats.content_analyses);
}

test "highlight cache: bundled Scheme aliases highlight literals and comments" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    const content = "; Sample\n(define answer 42)\n(display \"hello\")\n#t\n#| block |#\n";
    const cases = .{
        .{ "; Sample", utils.highlight.CaptureRole.comment },
        .{ "42", utils.highlight.CaptureRole.number },
        .{ "hello", utils.highlight.CaptureRole.string },
        .{ "#t", utils.highlight.CaptureRole.constant },
        .{ "#| block |#", utils.highlight.CaptureRole.comment },
    };
    var failure: Failure = .none;
    for ([_][]const u8{ "scheme", "scm" }) |name| {
        var result = try cache.highlight(config.languages, name, content, &failure);
        defer result.deinit();
        inline for (cases) |case| {
            const start = std.mem.indexOf(u8, content, case[0]).?;
            for (start..start + case[0].len) |offset| {
                var role: ?utils.highlight.CaptureRole = null;
                for (result.segments()) |segment| {
                    if (segment.start <= offset and offset < segment.end) {
                        role = segment.role;
                        break;
                    }
                }
                try testing.expectEqual(case[1], role.?);
            }
        }
    }
}

test "highlight cache: bundled diff distinguishes changes headers and context" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    const content =
        \\diff --git a/sample.txt b/sample.txt
        \\index 1234567..abcdef0 100644
        \\--- a/sample.txt
        \\+++ b/sample.txt
        \\@@ -1,2 +1,2 @@
        \\-removed text
        \\+added text
        \\ unchanged context
        \\!changed text
        \\# Diff comment
    ;
    const cases = .{
        .{ "removed text", .deletion },
        .{ "added text", .addition },
        .{ "changed text", .change },
        .{ "@@ -1,2 +1,2 @@", .constant },
        .{ "a/sample.txt", .string },
        .{ "1234567", .constant },
        .{ "100644", .number },
        .{ "# Diff comment", .comment },
        .{ "unchanged context", null },
    };
    const crlf = try std.mem.replaceOwned(u8, testing.allocator, content, "\n", "\r\n");
    defer testing.allocator.free(crlf);
    var failure: Failure = .none;
    for ([_][]const u8{ content, crlf }) |source| {
        for ([_][]const u8{ "diff", "DIFF" }) |name| {
            var result = try cache.highlight(config.languages, name, source, &failure);
            defer result.deinit();
            inline for (cases) |case| {
                const start = std.mem.indexOf(u8, source, case[0]).?;
                for (start..start + case[0].len) |offset| {
                    var role: ?utils.highlight.CaptureRole = null;
                    for (result.segments()) |segment| {
                        if (segment.start <= offset and offset < segment.end) {
                            role = segment.role;
                            break;
                        }
                    }
                    try testing.expectEqual(@as(?utils.highlight.CaptureRole, case[1]), role);
                }
            }
        }
    }
}

test "highlight cache: paired function declaration is one complete keyword" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const languages = [_]utils.highlight.Language{language("ss", "ss", "builtin:ss")};
    const content = "fn/! make() -> Text\n  return text(\"fn/!\") ;; fn/!\nend\n";
    var failure: Failure = .none;
    var result = try cache.highlight(&languages, "ss", content, &failure);
    defer result.deinit();
    const first = result.segments()[0];
    try testing.expectEqual(@as(usize, 0), first.start);
    try testing.expectEqual(@as(usize, 4), first.end);
    try testing.expectEqual(utils.highlight.CaptureRole.keyword, first.role.?);
}

test "highlight cache: ss distinguishes functions variables and keywords" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const languages = [_]utils.highlight.Language{language("ss", "ss", "builtin:ss")};
    const content = "fn compute(value: Number) -> Number\n  if true\n    return value\n  else\n    return 0\n  end\nend\npage Names\n  let first = 1\n  let second = compute(first)\n  let third = second\nend\n";
    var failure: Failure = .none;
    var result = try cache.highlight(&languages, "ss", content, &failure);
    defer result.deinit();
    inline for (.{
        .{ "compute", utils.highlight.CaptureRole.function },
        .{ "first", utils.highlight.CaptureRole.variable },
        .{ "second", utils.highlight.CaptureRole.variable },
        .{ "third", utils.highlight.CaptureRole.variable },
        .{ "if", utils.highlight.CaptureRole.keyword },
        .{ "else", utils.highlight.CaptureRole.keyword },
    }) |case| {
        const start = std.mem.indexOf(u8, content, case[0]).?;
        for (start..start + case[0].len) |offset| {
            var role: ?utils.highlight.CaptureRole = null;
            for (result.segments()) |segment| {
                if (segment.start <= offset and offset < segment.end) {
                    role = segment.role;
                    break;
                }
            }
            try testing.expectEqual(@as(?utils.highlight.CaptureRole, case[1]), role);
        }
    }
}

const RoleCase = struct { []const u8, ?utils.highlight.CaptureRole };

fn expectRoles(result: anytype, content: []const u8, cases: []const RoleCase) !void {
    for (cases) |case| {
        const start = std.mem.indexOf(u8, content, case[0]) orelse return error.MissingTestText;
        for (start..start + case[0].len) |offset| {
            var role: ?utils.highlight.CaptureRole = null;
            for (result.segments()) |segment| {
                if (segment.start <= offset and offset < segment.end) {
                    role = segment.role;
                    break;
                }
            }
            if (!std.meta.eql(role, case[1])) {
                std.debug.print("text '{s}' at byte {d}: expected {?}, found {?}\n", .{ case[0], offset, case[1], role });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "highlight cache: bundled Julia query applies its text predicates" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    const content =
        \\io = IOBuffer()
        \\describe(io, collect(1:10))
        \\@test String(take!(io)) == "summary"
        \\values = Union{Float32,Missing}[1.0, missing]
        \\flag = values isa Vector
        \\related = Left <: Right
        \\
    ;
    var failure: Failure = .none;
    var result = try cache.highlight(config.languages, "julia", content, &failure);
    defer result.deinit();
    try expectRoles(result, content, &.{
        .{ "io", .variable },
        .{ "IOBuffer", .function },
        .{ "describe", .function },
        .{ "collect", .function },
        .{ "10", .number },
        .{ "@test", .function },
        .{ "String", .type },
        .{ "take!", .function },
        .{ "==", .operator },
        .{ "\"summary\"", .string },
        .{ "Union", .type },
        .{ "Float32", .type },
        .{ "Missing", .type },
        .{ "1.0", .number },
        .{ "missing", .constant },
        .{ "isa", .keyword },
        .{ "Left", .type },
        .{ "Right", .type },
    });
}

test "highlight cache: bundled Python query separates constants from variables" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    const content = "MAX_SIZE = 10\ntotal = len(items)\n";
    var failure: Failure = .none;
    var result = try cache.highlight(config.languages, "python", content, &failure);
    defer result.deinit();
    try expectRoles(result, content, &.{
        .{ "MAX_SIZE", .constant },
        .{ "total", .variable },
        .{ "len", .function },
        .{ "items", .variable },
    });
}

test "highlight cache: TypeScript and TSX extend the JavaScript query" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    const content = "const label: string = \"ready\";\nconst Limit = parse(label);\n";
    var failure: Failure = .none;
    for ([_][]const u8{ "typescript", "tsx" }) |name| {
        var result = try cache.highlight(config.languages, name, content, &failure);
        defer result.deinit();
        try expectRoles(result, content, &.{
            .{ "const", .keyword },
            .{ "label", .variable },
            .{ "string", .type },
            .{ "\"ready\"", .string },
            .{ "Limit", .type },
            .{ "parse", .function },
        });
    }
}

const predicate_query_root = ".test-tmp/highlight-query-predicates";
const predicate_query_path = predicate_query_root ++ "/query.scm";
const predicate_query =
    \\((identifier) @keyword (#eq? @keyword "alpha"))
    \\((identifier) @string (#any-of? @string "beta" "gamma"))
    \\((identifier) @number (#match? @number "^d[0-9]+$"))
    \\((identifier) @type (#lua-match? @type "^%u%w*$"))
    \\((identifier) @comment (#not-eq? @comment "alpha") (#contains? @comment "lta"))
    \\((identifier) @constant (#has-ancestor? @constant argument_list))
    \\((identifier) @function (#vim-match? @function "^f$"))
    \\((identifier) @operator (#set! priority 90) (#eq? @operator "omega"))
    \\
;

test "highlight cache: query predicates filter captures and unknown predicates disable patterns" {
    std.Io.Dir.cwd().deleteTree(testing.io, predicate_query_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, predicate_query_root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, predicate_query_root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = predicate_query_path, .data = predicate_query });
    const languages = [_]utils.highlight.Language{language("predicates", "python", predicate_query_path)};

    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const content = "alpha + beta + d42 + Upper + delta + f(inner) + omega + zeta\n";
    var failure: Failure = .none;
    var result = try cache.highlight(&languages, "predicates", content, &failure);
    defer result.deinit();
    try expectRoles(result, content, &.{
        .{ "alpha", .keyword },
        .{ "beta", .string },
        .{ "d42", .number },
        .{ "Upper", .type },
        .{ "delta", .comment },
        .{ "inner", .constant },
        .{ "f(", null },
        .{ "omega", .operator },
        .{ "zeta", null },
    });

    var report = try render_compile.treeSitterHealthReport(testing.allocator, testing.io, &languages);
    defer report.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), report.warnings);
    const detail = report.items[0].detail;
    try testing.expect(std.mem.indexOf(u8, detail, "disables 1 pattern(s)") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "unsupported predicate #vim-match?") != null);
}

test "highlight cache: every bundled query compiles all of its predicates" {
    var config = try utils.highlight.defaultConfig(testing.allocator);
    defer config.deinit(testing.allocator);
    var report = try render_compile.treeSitterHealthReport(testing.allocator, testing.io, config.languages);
    defer report.deinit(testing.allocator);
    for (report.items) |item| {
        if (item.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ item.name, item.detail });
            return error.TestUnexpectedResult;
        }
    }
}

const query_root = ".test-tmp/highlight-query-generations";
const query_path = query_root ++ "/query.scm";

test "highlight cache: changed query bytes and parser identities invalidate results" {
    std.Io.Dir.cwd().deleteTree(testing.io, query_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, query_root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, query_root);
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const languages = [_]utils.highlight.Language{
        language("python", "python", query_path),
        language("javascript", "javascript", query_path),
    };
    var failure: Failure = .none;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "(identifier) @number" });
    var first = try cache.highlight(&languages, "python", "hello", &failure);
    defer first.deinit();
    try testing.expectEqual(utils.highlight.CaptureRole.number, first.segments()[0].role.?);
    // The replacement has the same byte count as the original query.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "(identifier) @string" });
    var changed = try cache.highlight(&languages, "python", "hello", &failure);
    defer changed.deinit();
    try testing.expectEqual(utils.highlight.CaptureRole.string, changed.segments()[0].role.?);
    var different_parser = try cache.highlight(&languages, "javascript", "hello", &failure);
    defer different_parser.deinit();
    try testing.expectEqual(@as(usize, 3), cache.stats().query_compilations);
    try testing.expectEqual(@as(usize, 3), cache.stats().content_analyses);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "(" });
    try testing.expectError(error.TreeSitterQueryFailed, cache.highlight(&languages, "python", "hello", &failure));
    try testing.expect(failure == .query_invalid);
    try testing.expectEqualStrings(query_path, failure.query_invalid.path);
    try std.Io.Dir.cwd().deleteFile(testing.io, query_path);
    try testing.expectError(error.FileNotFound, cache.highlight(&languages, "python", "hello", &failure));
    try testing.expect(failure == .query_read);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "(identifier) @number" });
    var restored = try cache.highlight(&languages, "python", "hello", &failure);
    defer restored.deinit();
    try testing.expectEqual(first.segments().ptr, restored.segments().ptr);
    try testing.expectEqual(@as(usize, 3), cache.stats().query_compilations);
}

test "highlight cache: eviction and clearing preserve active results" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    cache.limits.queries = 1;
    cache.limits.contents = 1;
    const languages = [_]utils.highlight.Language{
        language("python", "python", "builtin:python"),
        language("javascript", "javascript", "builtin:javascript"),
    };
    var failure: Failure = .none;
    var retained = try cache.highlight(&languages, "python", "return 1", &failure);
    defer retained.deinit();
    const first_role = retained.segments()[0].role;
    const first_pointer = retained.segments().ptr;
    var replacement = try cache.highlight(&languages, "javascript", "return 2", &failure);
    defer replacement.deinit();
    try testing.expectEqual(@as(usize, 1), cache.stats().query_entries);
    try testing.expectEqual(@as(usize, 1), cache.stats().content_entries);
    cache.clear();
    const stats = cache.stats();
    try testing.expectEqual(@as(usize, 0), stats.query_entries);
    try testing.expectEqual(@as(usize, 0), stats.content_entries);
    try testing.expectEqual(@as(usize, 0), stats.query_bytes);
    try testing.expectEqual(@as(usize, 0), stats.content_bytes);
    try testing.expectEqual(first_pointer, retained.segments().ptr);
    try testing.expectEqual(first_role, retained.segments()[0].role);
}

test "highlight cache: results exceeding retention budgets remain usable" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    cache.limits.query_bytes = 1;
    cache.limits.content_bytes = 1;
    const languages = [_]utils.highlight.Language{language("python", "python", "builtin:python")};
    var failure: Failure = .none;
    var result = try cache.highlight(&languages, "python", "return 1", &failure);
    defer result.deinit();
    try testing.expect(result.segments().len > 1);
    try testing.expectEqual(@as(usize, 0), cache.stats().query_entries);
    try testing.expectEqual(@as(usize, 0), cache.stats().content_entries);
}

fn exerciseAllocationFailures(allocator: std.mem.Allocator) !void {
    var cache = Cache.init(allocator, testing.io);
    defer cache.deinit();
    const languages = [_]utils.highlight.Language{language("python", "python", "builtin:python")};
    var failure: Failure = .none;
    var first = try cache.highlight(&languages, "python", "return 1", &failure);
    defer first.deinit();
    var second = try cache.highlight(&languages, "python", "return 2", &failure);
    defer second.deinit();
    var reused = try cache.highlight(&languages, "python", "return 1", &failure);
    defer reused.deinit();
    cache.clear();
}

test "highlight cache: allocation failures release queries results and partial publication" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, exerciseAllocationFailures, .{});
}

const Worker = struct {
    cache: *Cache,
    failed: bool = false,

    fn run(self: *Worker) void {
        self.exercise() catch {
            self.failed = true;
        };
    }

    fn exercise(self: *Worker) !void {
        const languages = [_]utils.highlight.Language{language("python", "python", "builtin:python")};
        var failure: Failure = .none;
        for (0..32) |_| {
            var result = try self.cache.highlight(&languages, "python", "return 1", &failure);
            defer result.deinit();
            try testing.expect(result.segments().len > 1);
        }
    }
};

test "highlight cache: concurrent callers publish one retained result per key" {
    var cache = Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var first = Worker{ .cache = &cache };
    var second = Worker{ .cache = &cache };
    const first_thread = try std.Thread.spawn(.{}, Worker.run, .{&first});
    var first_joined = false;
    defer if (!first_joined) first_thread.join();
    const second_thread = try std.Thread.spawn(.{}, Worker.run, .{&second});
    second_thread.join();
    first_thread.join();
    first_joined = true;
    // Both joins must finish before inspecting worker state or deinitializing.
    try testing.expect(!first.failed and !second.failed);
    try testing.expectEqual(@as(usize, 1), cache.stats().query_entries);
    try testing.expectEqual(@as(usize, 1), cache.stats().content_entries);
}
