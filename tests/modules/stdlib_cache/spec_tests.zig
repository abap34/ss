const std = @import("std");
const compiler = @import("compiler");

const testing = std.testing;

test "embedded syntax cache returns independent module trees" {
    var cache = compiler.module_loader.EmbeddedSyntaxCache.init(testing.allocator);
    defer cache.deinit();

    var first = try loadGraph(&cache);
    defer first.deinit();
    const parsed_after_first = cache.parsedModuleCount(testing.io);
    try testing.expect(parsed_after_first > 0);
    var second = try loadGraph(&cache);
    defer second.deinit();
    try testing.expectEqual(parsed_after_first, cache.parsedModuleCount(testing.io));

    const first_text = moduleBySpec(&first, "std:text") orelse return error.MissingText;
    const second_text = moduleBySpec(&second, "std:text") orelse return error.MissingText;
    try testing.expect(first_text.syntax.functions.items.len != 0);
    try testing.expectEqual(first_text.syntax.functions.items.len, second_text.syntax.functions.items.len);

    const first_name = @constCast(first_text.syntax.functions.items[0].name);
    const second_name = second_text.syntax.functions.items[0].name;
    try testing.expect(first_name.ptr != second_name.ptr);
    const expected_first_byte = second_name[0];
    first_name[0] = if (expected_first_byte == 'x') 'y' else 'x';
    try testing.expectEqual(expected_first_byte, second_name[0]);

    var third = try loadGraph(&cache);
    defer third.deinit();
    try testing.expectEqual(parsed_after_first, cache.parsedModuleCount(testing.io));
    const third_text = moduleBySpec(&third, "std:text") orelse return error.MissingText;
    try testing.expectEqualStrings(second_name, third_text.syntax.functions.items[0].name);
}

const ConcurrentLoads = struct {
    const thread_count = 4;

    cache: *compiler.module_loader.EmbeddedSyntaxCache,
    functions: [thread_count]usize = @splat(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConcurrentLoads, index: usize) void {
        var graph = loadGraph(self.cache) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer graph.deinit();
        const text = moduleBySpec(&graph, "std:text") orelse {
            self.failed.store(true, .seq_cst);
            return;
        };
        self.functions[index] = text.syntax.functions.items.len;
    }
};

test "embedded syntax cache parses each module once when graphs load concurrently" {
    var sequential = compiler.module_loader.EmbeddedSyntaxCache.init(testing.allocator);
    defer sequential.deinit();
    var reference = try loadGraph(&sequential);
    defer reference.deinit();
    const functions = (moduleBySpec(&reference, "std:text") orelse return error.MissingText).syntax.functions.items.len;

    var cache = compiler.module_loader.EmbeddedSyntaxCache.init(testing.allocator);
    defer cache.deinit();
    var work = ConcurrentLoads{ .cache = &cache };
    var threads: [ConcurrentLoads.thread_count]std.Thread = undefined;
    var started: usize = 0;
    errdefer for (threads[0..started]) |thread| thread.join();
    while (started < threads.len) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, ConcurrentLoads.run, .{ &work, started });
    }
    for (threads) |thread| thread.join();

    try testing.expect(!work.failed.load(.seq_cst));
    for (work.functions) |count| try testing.expectEqual(functions, count);
    try testing.expectEqual(sequential.parsedModuleCount(testing.io), cache.parsedModuleCount(testing.io));
}

fn loadGraph(cache: *compiler.module_loader.EmbeddedSyntaxCache) !compiler.module_loader.ModuleGraph {
    const source = "import std:theme using *\n";
    var program = try compiler.syntax.parseWithSourceName(testing.allocator, source, "cache-test.ss");
    defer program.deinit(testing.allocator);
    return try compiler.module_loader.loadGraphWithOptions(testing.allocator, testing.io, ".", program, .{
        .embedded_cache = cache,
    });
}

fn moduleBySpec(graph: *compiler.module_loader.ModuleGraph, spec: []const u8) ?*compiler.core.SourceModule {
    for (graph.modules.items) |*module| {
        if (std.mem.eql(u8, module.spec, spec)) return module;
    }
    return null;
}
