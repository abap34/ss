const std = @import("std");
const project = @import("project");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const relative = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(relative);
        return .{ .tmp = tmp, .root = try project.absolutePath(testing.allocator, relative) };
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn path(self: *const Fixture, relative: []const u8) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.root, relative });
    }

    fn write(self: *const Fixture, relative: []const u8, data: []const u8) !void {
        const absolute = try self.path(relative);
        defer testing.allocator.free(absolute);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(absolute).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = absolute, .data = data, .flags = .{ .truncate = true } });
    }
};

test "project resolve: a search directory finds the nearest ss.toml above it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("deck/ss.toml", "[project]\nentry = \"slides/main.ss\"\n[editor.lsp]\nenabled = false\n");
    try fixture.write("deck/slides/main.ss", "page one\nend\n");
    const search_dir = try fixture.path("deck/slides/nested");
    defer testing.allocator.free(search_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, search_dir);

    var resolved = try project.resolve(testing.allocator, testing.io, .{ .search_dir = search_dir }, null);
    defer resolved.deinit(testing.allocator);
    const config_path = try fixture.path("deck/ss.toml");
    defer testing.allocator.free(config_path);
    const entry_path = try fixture.path("deck/slides/main.ss");
    defer testing.allocator.free(entry_path);
    const asset_base = try fixture.path("deck/slides");
    defer testing.allocator.free(asset_base);
    try testing.expectEqualStrings(config_path, resolved.project_file.?);
    try testing.expectEqualStrings(entry_path, resolved.entry_path);
    try testing.expectEqualStrings(asset_base, resolved.asset_base_dir);
    try testing.expect(!resolved.lsp.enabled);
}

test "project resolve: an explicit input is the entry and selects the configuration above it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("deck/ss.toml", "[project]\nentry = \"main.ss\"\nasset_base_dir = \"assets\"\n");
    try fixture.write("deck/talks/other.ss", "page one\nend\n");
    const input = try fixture.path("deck/talks/other.ss");
    defer testing.allocator.free(input);

    var resolved = try project.resolve(testing.allocator, testing.io, .{ .input_path = input }, null);
    defer resolved.deinit(testing.allocator);
    const asset_base = try fixture.path("deck/assets");
    defer testing.allocator.free(asset_base);
    try testing.expectEqualStrings(input, resolved.entry_path);
    try testing.expectEqualStrings(asset_base, resolved.asset_base_dir);
    try testing.expect(resolved.project_file != null);
}

test "project resolve: without a configuration only an explicit input selects an entry" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("loose/main.ss", "page one\nend\n");
    const directory = try fixture.path("loose");
    defer testing.allocator.free(directory);
    const input = try fixture.path("loose/main.ss");
    defer testing.allocator.free(input);

    // An ss.toml above the checkout would be found instead.
    const outer = try project.discoverPathWithInputs(testing.allocator, directory, null);
    defer if (outer) |path| testing.allocator.free(path);
    if (outer == null) try testing.expectError(error.MissingInputPath, project.resolve(testing.allocator, testing.io, .{ .search_dir = directory }, null));
    var resolved = try project.resolve(testing.allocator, testing.io, .{ .input_path = input }, null);
    defer resolved.deinit(testing.allocator);
    try testing.expectEqualStrings(input, resolved.entry_path);
    if (outer == null) {
        try testing.expect(resolved.project_file == null);
        try testing.expectEqualStrings(directory, resolved.asset_base_dir);
    }
}

test "project resolve: a configuration that fails to load is named in the failure" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("broken/ss.toml", "[project]\nentry = 3\n");
    const search_dir = try fixture.path("broken");
    defer testing.allocator.free(search_dir);
    const config_path = try fixture.path("broken/ss.toml");
    defer testing.allocator.free(config_path);

    var failure = project.Failure{};
    defer failure.deinit(testing.allocator);
    try testing.expectError(error.InvalidProjectPath, project.resolve(testing.allocator, testing.io, .{ .search_dir = search_dir }, &failure));
    try testing.expectEqualStrings(config_path, failure.config_path.?);

    const missing = try fixture.path("missing");
    defer testing.allocator.free(missing);
    try testing.expectError(error.FileNotFound, project.resolve(testing.allocator, testing.io, .{ .project_path = missing }, &failure));
    const missing_config = try fixture.path("missing/ss.toml");
    defer testing.allocator.free(missing_config);
    try testing.expectEqualStrings(missing_config, failure.config_path.?);
}

test "project resolve: package resolution finds the same project root" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("deck/ss.toml", "[project]\nentry = \"main.ss\"\n");
    const nested = try fixture.path("deck/a/b");
    defer testing.allocator.free(nested);
    try std.Io.Dir.cwd().createDirPath(testing.io, nested);
    const deck = try fixture.path("deck");
    defer testing.allocator.free(deck);

    const root = try project.packages.resolve.findRoot(testing.allocator, testing.io, nested, null);
    defer testing.allocator.free(root);
    try testing.expectEqualStrings(deck, root);
}
