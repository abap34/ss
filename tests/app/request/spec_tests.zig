const std = @import("std");
const app = @import("app");
const project = @import("project");

const testing = std.testing;

test "app request spec: a project's request carries its configuration, asset base and highlight languages" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = testing.allocator;
    const relative = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(relative);
    const root = try project.absolutePath(allocator, relative);
    defer allocator.free(root);
    const config_path = try std.fs.path.join(allocator, &.{ root, "ss.toml" });
    defer allocator.free(config_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = config_path,
        .data = "[project]\nentry = \"slide.ss\"\nasset_base_dir = \"assets\"\n[highlight.languages.snippet]\nparser = \"python\"\nquery = \"builtin:python\"\n",
        .flags = .{ .truncate = true },
    });

    var resolved = try project.resolve(allocator, testing.io, .{ .project_path = root }, null);
    defer resolved.deinit(allocator);
    const request = app.SourceRequest.forProject(&resolved, 3);
    try testing.expectEqualStrings(resolved.entry_path, request.input_path);
    try testing.expectEqualStrings(resolved.asset_base_dir, request.asset_base_dir);
    try testing.expectEqualStrings(config_path, request.project_file.?);
    try testing.expectEqual(@as(?usize, 3), request.layout_jobs);
    try testing.expectEqual(resolved.highlight.languages.len, request.highlight_languages.len);
    var found = false;
    for (request.highlight_languages) |language| found = found or std.mem.eql(u8, language.name, "snippet");
    try testing.expect(found);
}
