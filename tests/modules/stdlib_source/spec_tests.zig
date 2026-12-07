const std = @import("std");
const compiler = @import("compiler");
const stdlib_assets = @import("stdlib_assets");
const stdlib_build = @import("stdlib_build");
const utils = @import("utils");
const stdlib_source = compiler.stdlib_source;
const testing = std.testing;

fn embedded(spec: []const u8) []const u8 {
    for (stdlib_assets.modules) |module| {
        if (std.mem.eql(u8, module.spec, spec)) return module.source;
    }
    unreachable;
}

const Fixture = struct {
    base: []u8,
    roots: stdlib_source.Roots,

    fn init(name: []const u8) !Fixture {
        const io = testing.io;
        try std.Io.Dir.cwd().deleteTree(io, name);
        try std.Io.Dir.cwd().createDirPath(io, name);
        const base = try utils.fs.absolutePath(io, testing.allocator, name);
        errdefer testing.allocator.free(base);
        return .{ .base = base, .roots = .{
            .checkout = try std.fs.path.join(testing.allocator, &.{ base, "checkout" }),
            .installed = try std.fs.path.join(testing.allocator, &.{ base, "installed" }),
            .cache = try std.fs.path.join(testing.allocator, &.{ base, "cache" }),
        } };
    }

    fn deinit(self: Fixture) void {
        std.Io.Dir.cwd().deleteTree(testing.io, self.base) catch {};
        testing.allocator.free(self.roots.checkout.?);
        self.roots.deinit(testing.allocator);
        testing.allocator.free(self.base);
    }

    fn path(self: Fixture, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(testing.allocator);
        try all.append(testing.allocator, self.base);
        try all.appendSlice(testing.allocator, parts);
        return std.fs.path.join(testing.allocator, all.items);
    }

    fn write(self: Fixture, parts: []const []const u8, bytes: []const u8) ![]u8 {
        const file = try self.path(parts);
        errdefer testing.allocator.free(file);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(file).?);
        try utils.fs.writeFile(testing.io, file, bytes);
        return file;
    }
};

fn expectPath(expected: []const u8, roots: stdlib_source.Roots, spec: []const u8) !void {
    const actual = (try stdlib_source.modulePathIn(testing.io, testing.allocator, spec, roots)).?;
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

fn expectContents(path: []const u8, expected: []const u8) !void {
    const bytes = try utils.fs.readFileAlloc(testing.io, testing.allocator, path);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

test "stdlib definitions: checked-out and installed files count only when they match the embedded source" {
    const fixture = try Fixture.init("definitions");
    defer fixture.deinit();
    const style = embedded("std:internal/style");

    const checkout = try fixture.write(&.{ "checkout", "internal", "style.ss" }, style);
    defer testing.allocator.free(checkout);
    try expectPath(checkout, fixture.roots, "std:internal/style");

    // An edited checkout falls back to a matching installation.
    testing.allocator.free(try fixture.write(&.{ "checkout", "internal", "style.ss" }, "fn edited() -> String = \"edited\"\n"));
    const installed = try fixture.write(&.{ "installed", "internal", "style.ss" }, style);
    defer testing.allocator.free(installed);
    try expectPath(installed, fixture.roots, "std:internal/style");

    // Without a matching file the embedded source is written read-only
    // under the cache root.
    testing.allocator.free(try fixture.write(&.{ "installed", "internal", "style.ss" }, style[0 .. style.len / 2]));
    const cached = try fixture.path(&.{ "cache", "internal", "style.ss" });
    defer testing.allocator.free(cached);
    try expectPath(cached, fixture.roots, "std:internal/style");
    try expectContents(cached, style);
    try testing.expect((try utils.fs.statFile(testing.io, cached)).permissions.readOnly());

    // A copy that no longer matches is replaced.
    try utils.fs.writeFileWithPermissions(testing.io, cached, "stale", .default_file);
    try expectPath(cached, fixture.roots, "std:internal/style");
    try expectContents(cached, style);
    try testing.expect((try utils.fs.statFile(testing.io, cached)).permissions.readOnly());

    try testing.expect(try stdlib_source.modulePathIn(testing.io, testing.allocator, "std:missing", fixture.roots) == null);
    try testing.expect(try stdlib_source.modulePathIn(testing.io, testing.allocator, "./internal/style", fixture.roots) == null);
    try testing.expect(try stdlib_source.modulePathIn(testing.io, testing.allocator, "std:internal/style", .{}) == null);
}

test "stdlib definitions: the configured roots use the checkout and the user cache" {
    const roots = try stdlib_source.configuredRoots(testing.allocator, testing.io);
    defer roots.deinit(testing.allocator);
    try testing.expectEqualStrings(stdlib_build.source_dir, roots.checkout.?);
    const cache_root = try utils.user_cache.root(testing.allocator);
    defer testing.allocator.free(cache_root);
    const expected_cache = try stdlib_source.cacheDirIn(testing.io, testing.allocator, cache_root);
    defer testing.allocator.free(expected_cache);
    try testing.expectEqualStrings(expected_cache, roots.cache.?);

    const prelude = (try stdlib_source.modulePath(testing.io, testing.allocator, "std:prelude")).?;
    defer testing.allocator.free(prelude);
    try expectContents(prelude, embedded("std:prelude"));
}

test "stdlib copies: one directory per version and embedded sources" {
    const dir = try stdlib_source.cacheDirIn(testing.io, testing.allocator, "/cache/ss");
    defer testing.allocator.free(dir);
    const prefix = "/cache/ss/stdlib/" ++ stdlib_build.version ++ "-";
    try testing.expect(std.mem.startsWith(u8, dir, prefix));
    const hash = dir[prefix.len..];
    try testing.expectEqual(@as(usize, 16), hash.len);
    for (hash) |byte| try testing.expect(std.ascii.isHex(byte));
    const again = try stdlib_source.cacheDirIn(testing.io, testing.allocator, "/cache/ss");
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(dir, again);
}

fn expectSpec(expected: ?[]const u8, path: []const u8, roots: stdlib_source.Roots) !void {
    const actual = try stdlib_source.moduleSpecIn(testing.allocator, testing.io, path, roots);
    defer if (actual) |spec| testing.allocator.free(spec);
    if (expected) |spec| {
        try testing.expectEqualStrings(spec, actual orelse return error.ExpectedSpec);
    } else {
        try testing.expect(actual == null);
    }
}

test "stdlib module specs: a module file inside a root is the std: module of its path" {
    const fixture = try Fixture.init("specs");
    defer fixture.deinit();
    const roots = fixture.roots;
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "std:prelude", &.{ "checkout", "prelude.ss" } },
        .{ "std:internal/style", &.{ "installed", "internal", "style.ss" } },
        .{ "std:text", &.{ "cache", "text.ss" } },
    }) |case| {
        const file = try fixture.path(case[1]);
        defer testing.allocator.free(file);
        try expectSpec(case[0], file, roots);
    }
    for ([_][]const []const u8{
        &.{ "elsewhere", "prelude.ss" },
        &.{ "checkout-copy", "prelude.ss" },
        &.{ "checkout", "notes.txt" },
        &.{ "checkout", ".ss" },
        // Not one of the embedded modules.
        &.{ "checkout", "internal", "unregistered.ss" },
    }) |parts| {
        const file = try fixture.path(parts);
        defer testing.allocator.free(file);
        try expectSpec(null, file, roots);
    }
    try expectSpec(null, "prelude.ss", .{});

    // Relative and linked spellings of a file name the same module.
    const text = try fixture.write(&.{ "checkout", "text.ss" }, "");
    defer testing.allocator.free(text);
    try expectSpec("std:text", "specs/checkout/text.ss", roots);
    const link = try fixture.path(&.{"link"});
    defer testing.allocator.free(link);
    try std.Io.Dir.cwd().symLink(testing.io, roots.checkout.?, link, .{ .is_directory = true });
    const linked = try fixture.path(&.{ "link", "text.ss" });
    defer testing.allocator.free(linked);
    try expectSpec("std:text", linked, roots);
}

const ConcurrentCacheDirs = struct {
    const thread_count = 4;

    names: [thread_count]?[]u8 = @splat(null),

    fn run(self: *ConcurrentCacheDirs, index: usize) void {
        self.names[index] = stdlib_source.cacheDirIn(testing.io, testing.allocator, "/cache") catch null;
    }
};

test "stdlib source: every thread names the same cache directory for the embedded sources" {
    var work = ConcurrentCacheDirs{};
    defer for (work.names) |name| if (name) |text| testing.allocator.free(text);
    var threads: [ConcurrentCacheDirs.thread_count]std.Thread = undefined;
    var started: usize = 0;
    errdefer for (threads[0..started]) |thread| thread.join();
    while (started < threads.len) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, ConcurrentCacheDirs.run, .{ &work, started });
    }
    for (threads) |thread| thread.join();

    const expected = try stdlib_source.cacheDirIn(testing.io, testing.allocator, "/cache");
    defer testing.allocator.free(expected);
    for (work.names) |name| try testing.expectEqualStrings(expected, name orelse return error.MissingCacheDir);
}
