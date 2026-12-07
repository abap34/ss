const std = @import("std");
const cli = @import("cli_arguments");
const testing = std.testing;

fn parse(args: []const []const u8) !cli.Parsed {
    var failure = cli.Failure{};
    return cli.parse(args, &failure);
}

fn reject(args: []const []const u8, kind: @FieldType(cli.Failure, "kind"), argument: []const u8) !void {
    var failure = cli.Failure{};
    try testing.expectError(error.CliUsage, cli.parse(args, &failure));
    try testing.expectEqual(kind, failure.kind);
    try testing.expectEqualStrings(argument, failure.argument);
}

test "CLI commands accept only options that affect their execution" {
    const cases = [_]struct { args: []const []const u8, option: []const u8 }{
        .{ .args = &.{ "debug", "dump", "--format", "html" }, .option = "--format" },
        .{ .args = &.{ "debug", "dump", "--diagnostics-json", "report.json" }, .option = "--diagnostics-json" },
        .{ .args = &.{ "debug", "schedule", "--jobs", "4" }, .option = "--jobs" },
        .{ .args = &.{ "debug", "expand", "--jobs", "4" }, .option = "--jobs" },
        .{ .args = &.{ "lsp", "--not-an-option" }, .option = "--not-an-option" },
        .{ .args = &.{ "--version", "--jobs", "1" }, .option = "--jobs" },
        .{ .args = &.{ "debug", "dump", "-q" }, .option = "-q" },
    };
    for (cases) |case| try reject(case.args, .unknown_option, case.option);
    try testing.expectEqual(cli.Command.cache_clear, (try parse(&.{ "cache", "clear", "--force" })).command);
}

test "CLI values and literal operands preserve spaces and option-shaped filenames" {
    const parsed = try parse(&.{ "debug", "dump", "--jobs=2", "--project", "project dir", "--output=--quiet", "--", "--input.ss" });
    try testing.expectEqual(cli.Command.debug_dump, parsed.command);
    try testing.expectEqualStrings("project dir", parsed.value(.project).?);
    try testing.expectEqualStrings("--quiet", parsed.value(.output).?);
    try testing.expectEqualStrings("--input.ss", parsed.operands[0].?);
    try testing.expectEqual(@as(u64, 2), parsed.number(.jobs, 0));
    try testing.expect(!parsed.flag(.quiet));
    const literal = try parse(&.{ "debug", "dump", "--", "help", "--profile" });
    try testing.expect(!literal.help);
    try testing.expectEqualStrings("help", literal.operands[0].?);
    try testing.expectEqualStrings("--profile", literal.value(.output).?);
    try testing.expect(!literal.flag(.profile));
}

test "CLI rejects missing duplicate and invalid values before execution" {
    try reject(&.{ "debug", "dump", "--output", "--quiet", "slide.ss" }, .missing_value, "--output");
    try reject(&.{ "debug", "dump", "--output=" }, .missing_value, "--output");
    try reject(&.{ "debug", "dump", "--jobs", "1", "--jobs=2" }, .duplicate, "--jobs");
    try reject(&.{ "debug", "dump", "slide.ss", "result.json", "--output", "other.json" }, .duplicate, "--output");
    try reject(&.{ "debug", "dump", "--output", "other.json", "slide.ss", "result.json" }, .duplicate, "output path");
    try reject(&.{ "debug", "dump", "--quiet=false" }, .invalid_value, "--quiet");
    for ([_][]const u8{ "0", "-1", "1.5", "18446744073709551616" }) |value| {
        try reject(&.{ "debug", "dump", "--jobs", value }, if (value[0] == '-') .missing_value else .invalid_value, "--jobs");
    }
    try reject(&.{ "--version", "extra" }, .unexpected_operand, "extra");
    try reject(&.{ "help", "render", "extra" }, .unexpected_operand, "extra");
    // Diagnostics are only warnings or errors, so there is no lower level.
    try reject(&.{ "debug", "dump", "--diagnostic-level", "note" }, .invalid_value, "--diagnostic-level");
    try testing.expectEqualStrings("warning", (try parse(&.{ "debug", "dump", "--diagnostic-level", "warning" })).value(.diagnostic_level).?);
}

test "CLI help follows command paths and does not require execution inputs" {
    const cases = [_]struct { args: []const []const u8, command: cli.Command }{
        .{ .args = &.{}, .command = .root },
        .{ .args = &.{ "--", "help" }, .command = .help },
        .{ .args = &.{ "render", "slide.ss", "--help" }, .command = .render },
        .{ .args = &.{ "render", "help" }, .command = .render },
        .{ .args = &.{ "help", "debug", "layout", "trace" }, .command = .debug_layout_trace },
        .{ .args = &.{ "debug", "layout", "trace", "slide.ss", "-h" }, .command = .debug_layout_trace },
        .{ .args = &.{ "package", "add", "--help" }, .command = .package_add },
        .{ .args = &.{ "help", "package", "remove" }, .command = .package_remove },
        .{ .args = &.{ "completion", "--help" }, .command = .completion },
        .{ .args = &.{ "--color", "never", "help", "cache", "stats" }, .command = .cache_stats },
    };
    for (cases) |case| {
        const parsed = try parse(case.args);
        try testing.expect(parsed.help);
        try testing.expectEqual(case.command, parsed.command);
    }
    try reject(&.{ "debug", "layout", "unknown" }, .unknown_command, "unknown");
}

test "CLI dependencies and exclusive options are checked consistently" {
    try reject(&.{ "package", "add" }, .required, "package add");
    try reject(&.{ "package", "remove" }, .missing_operand, "NAME");
    try reject(&.{"add"}, .unknown_command, "add");
    try reject(&.{ "init", "--user", "author" }, .required, "--user");
    try reject(&.{ "init", "--package", "--user", "author", "--no-git" }, .conflict, "--user");
    try reject(&.{ "package", "add", "--git", "repo", "--tag", "v1", "--branch", "main" }, .conflict, "--tag");
    try reject(&.{ "debug", "dump", "--profile-buffer-kb", "64" }, .required, "--profile-buffer-kb");
    try reject(&.{ "completion", "fish", "--yes", "--print" }, .conflict, "--yes");
    try reject(&.{ "completion", "unknown" }, .invalid_value, "shell");
    try testing.expect((try parse(&.{ "init", "--package", "--no-git" })).flag(.no_git));
    try testing.expect((try parse(&.{ "doctor", "--strict" })).flag(.strict));
    try reject(&.{ "render", "--interval-ms", "100" }, .required, "--interval-ms");
    // The declared minimum is the shortest interval watching uses.
    try reject(&.{ "render", "--watch", "--interval-ms", "49" }, .invalid_value, "--interval-ms");
    try testing.expectEqual(@as(u64, 50), (try parse(&.{ "render", "--watch", "--interval-ms", "50" })).number(.interval_ms, 0));
    try reject(&.{ "cache", "clear", "--scope", "global", "--force" }, .conflict, "--force");
    try reject(&.{ "cache", "stats", "--scope", "unknown" }, .invalid_value, "--scope");
}

test "every debug command writes to stdout without --output" {
    const cases = [_][]const []const u8{
        &.{ "debug", "dump", "slide.ss" },
        &.{ "debug", "expand", "slide.ss" },
        &.{ "debug", "schedule", "slide.ss" },
        &.{ "debug", "layout", "trace", "slide.ss" },
        &.{ "debug", "layout", "conflicts", "slide.ss" },
    };
    for (cases) |args| {
        const parsed = try parse(args);
        try testing.expect(parsed.value(.output) == null);
        try testing.expectEqual(@as(usize, 0), cli.command(parsed.command).required_options.len);
    }
    // --jobs belongs to the commands that solve layouts.
    try testing.expect(cli.accepts(.debug_dump, .jobs));
    try testing.expect(cli.accepts(.debug_layout_trace, .jobs));
    try testing.expect(cli.accepts(.debug_layout_conflicts, .jobs));
    try testing.expect(!cli.accepts(.debug_schedule, .jobs));
}

test "--force describes what it overrides in each command" {
    try testing.expect(std.mem.indexOf(u8, cli.optionDescription(.init, .force), "generated files") != null);
    try testing.expect(std.mem.indexOf(u8, cli.optionDescription(.cache_clear, .force), "cache") != null);
    try testing.expect(std.mem.indexOf(u8, cli.optionDescription(.init, .force), "cache") == null);
    try testing.expect(std.mem.indexOf(u8, cli.optionDescription(.cache_clear, .force), "generated") == null);
}

test "CLI command metadata is complete and unambiguous" {
    for (std.enums.values(cli.Command)) |id| try testing.expectEqual(id, cli.command(id).id);
    for (std.enums.values(cli.Option)) |id| try testing.expectEqual(id, cli.option(id).id);
    for (cli.commands, 0..) |command, index| {
        try testing.expect(command.operands.len <= 2);
        for (cli.commands[index + 1 ..]) |other| {
            try testing.expect(command.id != other.id);
            try testing.expect(!std.mem.eql(u8, command.path, other.path));
        }
        for (command.required_options) |id| try testing.expect(cli.accepts(command.id, id));
    }
}

test "short argument sequences either fail or select a complete command" {
    const words = [_][]const u8{ "help", "--", "-h", "--version", "debug", "lsp", "render", "cache", "--scope", "stats", "--color", "never", "--help", "--output", "file", "--jobs", "1", "" };
    for (words) |first| for (words) |second| for (words) |third| {
        var failure = cli.Failure{};
        const parsed = cli.parse(&.{ first, second, third }, &failure) catch continue;
        if (!parsed.help) {
            try testing.expect(!cli.hasChildren(parsed.command));
            try testing.expect(parsed.command != .help);
        }
        for (cli.options) |option| if (parsed.flag(option.id)) try testing.expect(cli.accepts(parsed.command, option.id));
        try testing.expect(parsed.operand_count <= cli.command(parsed.command).operands.len);
    };
}

test "CLI inspection, watching and cache scopes select their execution modes" {
    const watched = try parse(&.{ "render", "--watch", "--format", "html", "--interval-ms=50", "--diagnostics-json", "report.json" });
    try testing.expectEqual(cli.Command.render, watched.command);
    try testing.expect(watched.flag(.watch));
    try testing.expectEqual(@as(u64, 50), watched.number(.interval_ms, 0));
    try testing.expectEqualStrings("report.json", watched.value(.diagnostics_json).?);
    try testing.expectEqual(cli.Command.debug_expand, (try parse(&.{ "debug", "expand", "slide.ss" })).command);
    for ([_][]const u8{ "--version", "-V" }) |flag| {
        const parsed = try parse(&.{flag});
        try testing.expectEqual(cli.Command.version, parsed.command);
        try testing.expect(parsed.flag(.version));
    }
    for ([_][]const u8{ "stats", "clear", "prune" }) |action| {
        const parsed = try parse(&.{ "cache", action, "--scope=global" });
        try testing.expectEqualStrings("global", parsed.value(.scope).?);
    }
}

test "CLI usage messages name the command and point package commands to ss package" {
    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{"add"}, .message = "unknown command: add; did you mean 'ss package add'?" },
        .{ .args = &.{"fetch"}, .message = "unknown command: fetch; did you mean 'ss package fetch'?" },
        .{ .args = &.{"update"}, .message = "unknown command: update; did you mean 'ss package update'?" },
        .{ .args = &.{"status"}, .message = "unknown command: status; did you mean 'ss package status'?" },
        .{ .args = &.{"nope"}, .message = "unknown command: nope" },
        .{ .args = &.{ "debug", "layout", "unknown" }, .message = "unknown command after 'ss debug layout': unknown" },
        .{ .args = &.{"--unknown"}, .message = "unknown flag for 'ss': --unknown" },
        .{ .args = &.{ "package", "--unknown" }, .message = "unknown flag for 'ss package': --unknown" },
    };
    for (cases) |case| {
        var failure = cli.Failure{};
        try testing.expectError(error.CliUsage, cli.parse(case.args, &failure));
        var buffer: [256]u8 = undefined;
        try testing.expectEqualStrings(case.message, failure.message(&buffer));
    }
}
