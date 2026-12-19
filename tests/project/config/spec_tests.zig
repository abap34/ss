const std = @import("std");
const allocation_testing = @import("allocation_testing");
const project = @import("project");
const utils = @import("utils");

const testing = std.testing;

test "project spec: TOML strings, dotted keys, inline tables, and integer bases normalize equally" {
    const inputs = [_][]const u8{
        "project.entry = 'slides/main.ss'\ncache.max_size_mib = 0x19\ncli.jobs = 0b110\n",
        "[\"project\"]\n\"entry\" = \"slides/\\u006dain.ss\"\n[cache]\nmax_size_mib = +2_5\n[cli]\njobs = 0o6\n",
        "project = { entry = '''slides/main.ss''' }\ncache = { max_size_mib = 25 }\ncli = { jobs = 6 }\n",
        "[project]\nentry = \"\"\"\nslides/\\\n   main.ss\"\"\"\n[cache]\nmax_size_mib = 25\n[cli]\njobs = 6\n",
    };
    for (inputs) |input| {
        var config = try project.parseSource(testing.allocator, "/tmp/deck/ss.toml", input);
        defer config.deinit(testing.allocator);
        try testing.expectEqualStrings("/tmp/deck/slides/main.ss", config.entry);
        try testing.expectEqual(@as(u64, 25), config.cache.max_size_mib);
        try testing.expectEqual(@as(?usize, 6), config.cli.jobs);
    }
    var config = try project.parseSource(
        testing.allocator,
        "/tmp/deck/ss.toml",
        "project.entry = 'slides/#main.ss' # comment\nhighlight.languages.\"custom.python\" = { parser = 'python', query = 'queries/#highlight.scm' }\n",
    );
    defer config.deinit(testing.allocator);
    try testing.expectEqualStrings("/tmp/deck/slides/#main.ss", config.entry);
    const language = utils.highlight.findLanguage(config.highlight.languages, "custom.python").?;
    try testing.expectEqualStrings("/tmp/deck/queries/#highlight.scm", language.query);
}

test "project spec: malformed TOML is rejected before configuration interpretation" {
    const inputs = [_][]const u8{
        "project.entry = 'a.ss'\nproject.entry = 'b.ss'\n",
        "[project]\nentry = 'a.ss'\n[project]\nasset_base_dir = '.'\n",
        "project = { entry = 'a.ss', entry = 'b.ss' }\n",
        "project.entry = 'a.ss' trailing\n",
        "project.entry = \"bad\\q.ss\"\n",
        "project.entry = 'unterminated\n",
        "project.entry = 'a.ss'\ncli.jobs = 01\n",
        "project.entry = 'a.ss'\ncli.jobs = 9223372036854775808\n",
        "project.entry = 'a.ss'\neditor.lsp.enabled = True\n",
        "project.entry = 'a.ss'\nunused = [1,,2]\n",
        "project.entry = 'a.ss'\nunused = 2023-02-30\n",
        "project.entry = 'a.ss'\n# invalid UTF-8: \xff\n",
        "project.entry = 'a.ss'\x00\n",
        "project.entry = 'a.ss'\nμ = 'value'\n",
    };
    for (inputs) |input| try testing.expectError(error.InvalidToml, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", input));
    try expectConfigSpanText(inputs[0], error.InvalidToml, "project.entry = 'b.ss'");
}

test "project spec: settings reject incorrect TOML types and unsupported fields" {
    const cases = [_]struct { suffix: []const u8, err: anyerror }{
        .{ .suffix = "editor.lsp.enabled = 'false'", .err = error.InvalidEditorSetting },
        .{ .suffix = "editor.wysiwyg.refresh.automatic = 0", .err = error.InvalidEditorSetting },
        .{ .suffix = "editor.wysiwyg.problems.enabled = \"yes\"", .err = error.InvalidEditorSetting },
        .{ .suffix = "editor.wysiwyg.problems.color = true", .err = error.UnknownConfigKey },
        .{ .suffix = "editor.page_guide = false", .err = error.InvalidConfigTable },
        .{ .suffix = "editor.lsp.unknown = false", .err = error.UnknownConfigKey },
        .{ .suffix = "unknown.value = true", .err = error.UnknownConfigKey },
        .{ .suffix = "cli.diagnostic_level = false", .err = error.InvalidDiagnosticLevel },
        .{ .suffix = "cli.jobs = 1.0", .err = error.InvalidCliJobs },
        .{ .suffix = "cache.max_size_mib = 17592186044416", .err = error.InvalidCacheMaxSize },
    };
    for (cases) |case| {
        const input = try std.fmt.allocPrint(testing.allocator, "project.entry = 'a.ss'\n{s}\n", .{case.suffix});
        defer testing.allocator.free(input);
        try testing.expectError(case.err, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", input));
        try expectConfigSpanText(input, case.err, case.suffix);
    }
    try testing.expectError(error.InvalidProjectPath, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", "project.entry = 3\n"));
    try testing.expectError(error.InvalidProjectPath, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", "project.entry = ''\n"));
    try testing.expectError(error.InvalidProjectPath, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", "project.entry = \"a\\u0000.ss\"\n"));
}

test "project spec: parsed configuration owns decoded strings across allocation failures" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, parseOwnedConfiguration, .{});
}

fn parseOwnedConfiguration(allocator: std.mem.Allocator) !void {
    const text = try allocator.dupe(
        u8,
        "project.entry = \"slides/\\u006dain.ss\"\nhighlight.languages.example = { parser = 'python', query = 'queries/highlights.scm' }\n",
    );
    var text_owned = true;
    defer if (text_owned) allocator.free(text);
    var config = try project.parseSource(allocator, "/tmp/deck/ss.toml", text);
    defer config.deinit(allocator);
    allocator.free(text);
    text_owned = false;
    try testing.expectEqualStrings("/tmp/deck/slides/main.ss", config.entry);
    var cloned_highlight = try config.highlight.clone(allocator);
    defer cloned_highlight.deinit(allocator);
    const language = utils.highlight.findLanguage(config.highlight.languages, "example").?;
    try testing.expectEqualStrings("/tmp/deck/queries/highlights.scm", language.query);
}

test "project spec: configuration discovery paths include missing nearer candidates" {
    const paths = try project.configurationPaths(testing.allocator, "/tmp/ss-watch/deck/slide.ss", null);
    defer {
        for (paths) |path| testing.allocator.free(path);
        testing.allocator.free(paths);
    }
    try testing.expectEqual(@as(usize, 4), paths.len);
    try testing.expectEqualStrings("/tmp/ss-watch/deck/ss.toml", paths[0]);
    try testing.expectEqualStrings("/tmp/ss-watch/ss.toml", paths[1]);
    try testing.expectEqualStrings("/tmp/ss.toml", paths[2]);
    try testing.expectEqualStrings("/ss.toml", paths[3]);
}

test "project spec: configuration path ownership survives allocation failures" {
    try allocation_testing.checkAllAllocationFailures(testing.allocator, collectConfigurationPaths, .{@as(?[]const u8, null)});
    try allocation_testing.checkAllAllocationFailures(testing.allocator, collectConfigurationPaths, .{@as(?[]const u8, "/tmp/project")});
    try allocation_testing.checkAllAllocationFailures(testing.allocator, collectConfigurationPaths, .{@as(?[]const u8, "/tmp/project.toml")});
}

fn collectConfigurationPaths(allocator: std.mem.Allocator, project_arg: ?[]const u8) !void {
    const paths = try project.configurationPaths(allocator, "/tmp/project/deck/slide.ss", project_arg);
    defer {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }
    if (project_arg) |arg| {
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings(if (std.mem.endsWith(u8, arg, ".toml")) arg else "/tmp/project/ss.toml", paths[0]);
    }
}

test "project spec: entry is required in the project table" {
    try testing.expectError(error.MissingProjectEntry, project.parseSource(testing.allocator, "/tmp/ss-project-spec/ss.toml",
        \\[project]
        \\asset_base_dir = "."
        \\
    ));
}

test "project spec: entry resolves relative to ss.toml and asset base defaults to entry parent" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/ss.toml", cfg.path);
    try testing.expectEqualStrings("/tmp/ss-project-spec/deck", cfg.dir);
    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/slides/main.ss", cfg.entry);
    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/slides", cfg.asset_base_dir);
}

test "project spec: explicit asset_base_dir resolves relative to ss.toml" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\asset_base_dir = "assets"
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/slides/main.ss", cfg.entry);
    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/assets", cfg.asset_base_dir);
}

test "project spec: editor settings parse from ss.toml" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[editor.lsp]
        \\enabled = false
        \\
        \\[editor.wysiwyg]
        \\enabled = false
        \\
        \\[editor.wysiwyg.refresh]
        \\automatic = false
        \\
        \\[editor.wysiwyg.problems]
        \\enabled = true
        \\
        \\[editor.page_guide]
        \\enabled = false
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expect(!cfg.lsp.enabled);
    try testing.expect(!cfg.wysiwyg.enabled);
    try testing.expect(!cfg.wysiwyg.refresh_automatically);
    try testing.expect(cfg.wysiwyg.show_problems);
    try testing.expect(!cfg.page_guide.enabled);
}

test "project spec: paste image path template parses and is validated" {
    var defaults = try project.parseSource(testing.allocator, "/tmp/deck/ss.toml", "project.entry = 'a.ss'\n");
    defer defaults.deinit(testing.allocator);
    try testing.expectEqualStrings(project.default_paste_image_path, defaults.paste_image.path);

    var cfg = try project.parseSource(testing.allocator, "/tmp/deck/ss.toml",
        \\[project]
        \\entry = "a.ss"
        \\
        \\[editor.paste_image]
        \\path = "assets/{datetime}/{stem}.{ext}"
        \\
    );
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("assets/{datetime}/{stem}.{ext}", cfg.paste_image.path);

    for ([_][]const u8{
        "editor.paste_image.path = ''",
        "editor.paste_image.path = '/abs/{stem}.{ext}'",
        "editor.paste_image.path = 'C:/img/{stem}.{ext}'",
        "editor.paste_image.path = 'images/'",
        "editor.paste_image.path = 'images/{name}.{ext}'",
        "editor.paste_image.path = 'images/{stem.{ext}'",
        "editor.paste_image.path = 'images/a}.png'",
        "editor.paste_image.path = 'images/a\"b.png'",
        "editor.paste_image.path = 1",
    }) |suffix| {
        const input = try std.fmt.allocPrint(testing.allocator, "project.entry = 'a.ss'\n{s}\n", .{suffix});
        defer testing.allocator.free(input);
        try testing.expectError(error.InvalidPasteImagePath, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", input));
    }
    try testing.expectError(error.UnknownConfigKey, project.parseSource(testing.allocator, "/tmp/deck/ss.toml", "project.entry = 'a.ss'\neditor.paste_image.name = 'x'\n"));
}

test "project spec: cli settings parse from ss.toml" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cli]
        \\diagnostic_level = "error"
        \\jobs = 6
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expectEqual(utils.err.DiagnosticLevel.@"error", cfg.cli.diagnostic_level.?);
    try testing.expectEqual(@as(usize, 6), cfg.cli.jobs.?);
}

test "project spec: cli diagnostic level rejects unknown values" {
    const source =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cli]
        \\diagnostic_level = "verbose"
        \\
    ;
    try testing.expectError(error.InvalidDiagnosticLevel, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", source));
    try expectConfigSpanText(source, error.InvalidDiagnosticLevel, "diagnostic_level = \"verbose\"");
    try testing.expectError(error.InvalidDiagnosticLevel, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cli]
        \\diagnostic_level = "note"
        \\
    ));
}

test "project spec: cli jobs rejects non-positive values" {
    const source =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cli]
        \\jobs = 0
        \\
    ;
    try testing.expectError(error.InvalidCliJobs, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", source));
    try expectConfigSpanText(source, error.InvalidCliJobs, "jobs = 0");
}

test "project spec: cache settings parse from ss.toml" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cache]
        \\automatic_pruning = false
        \\max_size_mib = 128
        \\prune_interval_seconds = 0
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expect(!cfg.cache.automatic_pruning);
    try testing.expectEqual(@as(u64, 128), cfg.cache.max_size_mib);
    try testing.expectEqual(@as(u64, 0), cfg.cache.prune_interval_seconds);
}

test "project spec: cache settings reject invalid values" {
    const invalid_automatic =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cache]
        \\automatic_pruning = "yes"
        \\
    ;
    try testing.expectError(error.InvalidCacheAutomaticPruning, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", invalid_automatic));
    try expectConfigSpanText(invalid_automatic, error.InvalidCacheAutomaticPruning, "automatic_pruning = \"yes\"");

    const invalid_size =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cache]
        \\max_size_mib = 0
        \\
    ;
    try testing.expectError(error.InvalidCacheMaxSize, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", invalid_size));
    try expectConfigSpanText(invalid_size, error.InvalidCacheMaxSize, "max_size_mib = 0");

    const invalid_interval =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[cache]
        \\prune_interval_seconds = -1
        \\
    ;
    try testing.expectError(error.InvalidCachePruneInterval, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", invalid_interval));
    try expectConfigSpanText(invalid_interval, error.InvalidCachePruneInterval, "prune_interval_seconds = -1");
}

test "project spec: highlight languages parse from ss.toml" {
    var cfg = try project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python-snippet]
        \\parser = "python"
        \\query = "queries/python/highlights.scm"
        \\
    );
    defer cfg.deinit(testing.allocator);

    try testing.expect(cfg.highlight.languages.len >= utils.highlight.builtin_languages.len);
    const ss = utils.highlight.findLanguage(cfg.highlight.languages, "ss").?;
    try testing.expectEqualStrings("ss", ss.parser);
    try testing.expectEqualStrings("builtin:ss", ss.query);
    const diff = utils.highlight.findLanguage(cfg.highlight.languages, "diff").?;
    try testing.expectEqualStrings("diff", diff.parser);
    try testing.expectEqualStrings("builtin:diff", diff.query);
    const python_snippet = utils.highlight.findLanguage(cfg.highlight.languages, "python-snippet").?;
    try testing.expectEqualStrings("python", python_snippet.parser);
    try testing.expectEqualStrings("/tmp/ss-project-spec/deck/queries/python/highlights.scm", python_snippet.query);
}

test "project spec: highlight config rejects bundled language redefinition" {
    try testing.expectError(error.BuiltinHighlightLanguageReserved, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml",
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python]
        \\parser = "python"
        \\query = "builtin:python"
        \\
    ));
}

test "project spec: highlight config rejects unknown language fields" {
    const source =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python-snippet]
        \\parser = "python"
        \\query = "builtin:python"
        \\library = "parsers/libtree-sitter-python.dylib"
        \\
    ;
    try testing.expectError(error.UnknownHighlightLanguageField, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", source));
    try expectConfigSpanText(source, error.UnknownHighlightLanguageField, "library = \"parsers/libtree-sitter-python.dylib\"");
}

test "project spec: config error spans locate highlight section failures" {
    const unknown_parser =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python-snippet]
        \\parser = "python3"
        \\query = "builtin:python"
        \\
    ;
    try testing.expectError(error.UnknownHighlightParser, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", unknown_parser));
    try expectConfigSpanText(unknown_parser, error.UnknownHighlightParser, "parser = \"python3\"");

    const missing_query =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python-snippet]
        \\parser = "python"
        \\
    ;
    try testing.expectError(error.MissingHighlightQuery, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", missing_query));
    try expectConfigSpanText(missing_query, error.MissingHighlightQuery, "[highlight.languages.python-snippet]");

    const duplicate =
        \\[project]
        \\entry = "slides/main.ss"
        \\
        \\[highlight.languages.python-snippet]
        \\parser = "python"
        \\query = "builtin:python"
        \\
        \\[highlight.languages.PYTHON-SNIPPET]
        \\parser = "python"
        \\query = "builtin:python"
        \\
    ;
    try testing.expectError(error.DuplicateHighlightLanguage, project.parseSource(testing.allocator, "/tmp/ss-project-spec/deck/ss.toml", duplicate));
    try expectConfigSpanText(duplicate, error.DuplicateHighlightLanguage, "[highlight.languages.PYTHON-SNIPPET]");
}

test "project spec: tree-sitter capture names map to code paint roles" {
    const cases = [_]struct {
        capture: []const u8,
        role: utils.highlight.CaptureRole,
    }{
        .{ .capture = "keyword", .role = .keyword },
        .{ .capture = "keyword.operator", .role = .keyword },
        .{ .capture = "keyword.import", .role = .keyword },
        .{ .capture = "cImport", .role = .function },
        .{ .capture = "function.call", .role = .function },
        .{ .capture = "function.method", .role = .function },
        .{ .capture = "function.macro", .role = .function },
        .{ .capture = "constructor", .role = .type },
        .{ .capture = "type.builtin", .role = .type },
        .{ .capture = "namespace", .role = .type },
        .{ .capture = "module", .role = .type },
        .{ .capture = "tag", .role = .type },
        .{ .capture = "constant.builtin", .role = .constant },
        .{ .capture = "boolean", .role = .constant },
        .{ .capture = "attribute", .role = .constant },
        .{ .capture = "label", .role = .constant },
        .{ .capture = "number.float", .role = .number },
        .{ .capture = "variable.parameter", .role = .variable },
        .{ .capture = "variable.member", .role = .variable },
        .{ .capture = "property", .role = .variable },
        .{ .capture = "punctuation.bracket", .role = .operator },
        .{ .capture = "punctuation.delimiter", .role = .operator },
        .{ .capture = "delimiter", .role = .operator },
        .{ .capture = "_pipe", .role = .operator },
        .{ .capture = "comment.documentation", .role = .comment },
        .{ .capture = "string.special", .role = .string },
        .{ .capture = "string.escape", .role = .string },
        .{ .capture = "escape", .role = .string },
        .{ .capture = "character", .role = .string },
        .{ .capture = "diff.plus", .role = .addition },
        .{ .capture = "diff.minus", .role = .deletion },
        .{ .capture = "diff.delta", .role = .change },
    };
    for (cases) |case| {
        try testing.expectEqual(case.role, utils.highlight.roleForCapture(case.capture).?);
    }
}

test "project spec: bundled highlight queries use mapped capture names" {
    const query_paths = [_][]const u8{
        "editor/tree-sitter-ss/queries/highlights.scm",
        "third_party/tree-sitter-languages/bash/queries/highlights.scm",
        "third_party/tree-sitter-languages/c/queries/highlights.scm",
        "third_party/tree-sitter-languages/cpp/queries/highlights.scm",
        "third_party/tree-sitter-languages/css/queries/highlights.scm",
        "third_party/tree-sitter-languages/diff/queries/highlights.scm",
        "third_party/tree-sitter-languages/go/queries/highlights.scm",
        "third_party/tree-sitter-languages/html/queries/highlights.scm",
        "third_party/tree-sitter-languages/java/queries/highlights.scm",
        "third_party/tree-sitter-languages/javascript/queries/highlights.scm",
        "third_party/tree-sitter-languages/json/queries/highlights.scm",
        "third_party/tree-sitter-languages/julia/queries/highlights.scm",
        "third_party/tree-sitter-languages/python/queries/highlights.scm",
        "third_party/tree-sitter-languages/rust/queries/highlights.scm",
        "third_party/tree-sitter-languages/scheme/queries/highlights.scm",
        "third_party/tree-sitter-languages/toml/queries/highlights.scm",
        "third_party/tree-sitter-languages/typescript/queries/highlights.scm",
        "third_party/tree-sitter-languages/yaml/queries/highlights.scm",
        "third_party/tree-sitter-languages/zig/queries/highlights.scm",
    };
    for (query_paths) |path| {
        try expectMappedHighlightCaptures(path);
    }
}

test "project spec: explicit input discovers ss.toml from input directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = testing.allocator;
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(root);
    const project_dir = try std.fs.path.join(allocator, &.{ root, "deck" });
    defer allocator.free(project_dir);
    const slide_dir = try std.fs.path.join(allocator, &.{ project_dir, "slides" });
    defer allocator.free(slide_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, slide_dir);

    const project_path = try std.fs.path.join(allocator, &.{ project_dir, "ss.toml" });
    defer allocator.free(project_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = project_path,
        .data =
        \\[project]
        \\entry = "ignored.ss"
        \\asset_base_dir = "assets"
        \\
        ,
        .flags = .{ .truncate = true },
    });

    const input_path = try std.fs.path.join(allocator, &.{ slide_dir, "main.ss" });
    defer allocator.free(input_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = input_path,
        .data = "page main\nend\n",
        .flags = .{ .truncate = true },
    });

    var resolved = try project.resolve(allocator, testing.io, .{ .input_path = input_path }, null);
    defer resolved.deinit(allocator);

    const expected_input = try project.absolutePath(allocator, input_path);
    defer allocator.free(expected_input);
    const expected_project = try project.absolutePath(allocator, project_path);
    defer allocator.free(expected_project);
    const asset_base_path = try std.fs.path.join(allocator, &.{ project_dir, "assets" });
    defer allocator.free(asset_base_path);
    const expected_asset_base = try project.absolutePath(allocator, asset_base_path);
    defer allocator.free(expected_asset_base);

    try testing.expectEqualStrings(expected_input, resolved.entry_path);
    try testing.expectEqualStrings(expected_project, resolved.project_file.?);
    try testing.expectEqualStrings(expected_asset_base, resolved.asset_base_dir);
    try testing.expect(resolved.highlight.languages.len >= utils.highlight.builtin_languages.len);
    const ss = utils.highlight.findLanguage(resolved.highlight.languages, "ss").?;
    try testing.expectEqualStrings("ss", ss.parser);
    try testing.expectEqualStrings("builtin:ss", ss.query);
    const julia = utils.highlight.findLanguage(resolved.highlight.languages, "julia").?;
    try testing.expectEqualStrings("julia", julia.parser);
    try testing.expectEqualStrings("builtin:julia", julia.query);
    const jl = utils.highlight.findLanguage(resolved.highlight.languages, "jl").?;
    try testing.expectEqualStrings("julia", jl.parser);
    try testing.expectEqualStrings("builtin:julia", jl.query);
}

fn expectConfigSpanText(source: []const u8, err: anyerror, expected: []const u8) !void {
    const span = project.configErrorSpan(source, err) orelse return error.MissingConfigErrorSpan;
    try testing.expectEqualStrings(expected, source[span.start..span.end]);
}

fn expectMappedHighlightCaptures(path: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(256 * 1024));
    defer testing.allocator.free(source);

    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, index, '@')) |at| {
        const start = at + 1;
        var end = start;
        while (end < source.len and isCaptureNameByte(source[end])) {
            end += 1;
        }
        index = end;
        if (start == end) continue;
        const capture = source[start..end];
        if (isIgnoredHighlightCapture(capture)) continue;
        if (utils.highlight.roleForCapture(capture) != null) continue;
        std.debug.print("unmapped tree-sitter highlight capture '{s}' in {s}\n", .{ capture, path });
        return error.UnmappedTreeSitterHighlightCapture;
    }
}

fn isCaptureNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

fn isIgnoredHighlightCapture(capture: []const u8) bool {
    return std.mem.eql(u8, capture, "embedded") or std.mem.eql(u8, capture, "spell");
}
