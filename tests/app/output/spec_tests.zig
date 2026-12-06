const std = @import("std");
const app = @import("app");
const utils = @import("utils");

const testing = std.testing;

test "app output spec: render APIs reject colliding output paths before writing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = testing.allocator;
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(root);
    const input = try std.fs.path.join(allocator, &.{ root, "slide.ss" });
    defer allocator.free(input);
    const output = try std.fs.path.join(allocator, &.{ root, "protected-output" });
    defer allocator.free(output);
    const cache = try std.fs.path.join(allocator, &.{ root, "render-cache" });
    defer allocator.free(cache);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = input,
        .data = "page main\nend\n",
        .flags = .{ .truncate = true },
    });

    const previous_level = utils.err.diagnosticLevel();
    defer utils.err.setDiagnosticLevel(previous_level);
    utils.err.setDiagnosticLevel(.off);
    const source = app.SourceRequest{
        .input_path = input,
        .asset_base_dir = root,
    };

    try writeSentinel(output);
    var pdf_progress = utils.progress.Progress.disabled(app.render_progress_steps);
    try testing.expectError(error.InvalidOutputPath, app.writePdf(testing.io, allocator, .{
        .source = source,
        .output_path = output,
        .options = .{
            .render = .{ .cache_dir = cache },
            .diagnostics_json_path = output,
        },
    }, &pdf_progress));
    try expectSentinel(output);

    try writeSentinel(output);
    var html_progress = utils.progress.Progress.disabled(app.render_progress_steps);
    try testing.expectError(error.InvalidOutputPath, app.writeHtml(testing.io, allocator, .{
        .source = source,
        .output_path = output,
        .options = .{
            .render = .{ .cache_dir = cache },
            .diagnostics_json_path = output,
        },
    }, &html_progress));
    try expectSentinel(output);

    try writeSentinel(output);
    var combined_progress = utils.progress.Progress.disabled(app.pdf_and_html_progress_steps);
    try testing.expectError(error.InvalidOutputPath, app.writePdfAndHtml(testing.io, allocator, .{
        .source = source,
        .pdf_output_path = output,
        .html_output_path = output,
        .options = .{ .render = .{ .cache_dir = cache } },
    }, &combined_progress));
    try expectSentinel(output);
}

test "app output spec: one validation rejects every output that cannot be written safely" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = testing.allocator;
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(root);
    const input = try std.fs.path.join(allocator, &.{ root, "slide.ss" });
    defer allocator.free(input);
    const config = try std.fs.path.join(allocator, &.{ root, "ss.toml" });
    defer allocator.free(config);
    const missing_parent = try std.fs.path.join(allocator, &.{ root, "missing", "out.pdf" });
    defer allocator.free(missing_parent);
    const file_parent = try std.fs.path.join(allocator, &.{ root, "slide.ss", "out.pdf" });
    defer allocator.free(file_parent);
    const output = try std.fs.path.join(allocator, &.{ root, "out.pdf" });
    defer allocator.free(output);
    const diagnostics = try std.fs.path.join(allocator, &.{ root, "diagnostics.json" });
    defer allocator.free(diagnostics);
    try writeSentinel(input);
    try writeSentinel(config);

    const previous_level = utils.err.diagnosticLevel();
    defer utils.err.setDiagnosticLevel(previous_level);
    utils.err.setDiagnosticLevel(.off);
    const sources = app.OutputSources{ .input_path = input, .project_file = config };

    const rejected = [_][]const app.OutputTarget{
        &.{.{ .path = input, .kind = .pdf, .option = "--output" }},
        &.{.{ .path = config, .kind = .dump_json }},
        &.{.{ .path = root, .kind = .html }},
        &.{.{ .path = missing_parent, .kind = .pdf }},
        &.{.{ .path = file_parent, .kind = .pdf }},
        &.{ .{ .path = output, .kind = .pdf }, .{ .path = output, .kind = .diagnostics_json } },
    };
    for (rejected) |targets| {
        try testing.expectError(error.InvalidOutputPath, app.validateOutputTargets(testing.io, allocator, sources, targets));
    }
    try app.validateOutputTargets(testing.io, allocator, sources, &.{
        .{ .path = output, .kind = .pdf },
        .{ .path = diagnostics, .kind = .diagnostics_json },
    });
    try expectSentinel(input);
}

fn writeSentinel(path: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "sentinel\n",
        .flags = .{ .truncate = true },
    });
}

fn expectSentinel(path: []const u8) !void {
    const contents = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("sentinel\n", contents);
}
