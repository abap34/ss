const std = @import("std");

pub const Command = enum {
    root,
    init,
    doctor,
    add,
    fetch,
    update,
    status,
    render,
    present,
    dump,
    expand,
    watch,
    watch_render,
    debug,
    debug_schedule,
    debug_layout,
    debug_layout_conflicts,
    debug_layout_trace,
    cache,
    cache_project,
    cache_project_clear,
    cache_project_stats,
    cache_tree_sitter,
    cache_tree_sitter_clear,
    cache_tree_sitter_prune,
    cache_tree_sitter_stats,
    lsp,
    version,
    completion,
    help,
};

pub const Option = enum {
    help,
    color,
    project,
    asset_base_dir,
    output,
    format,
    jobs,
    diagnostics_json,
    diagnostic_level,
    warnings,
    quiet,
    measure_profile,
    interval_ms,
    no_open,
    profile,
    profile_buffer_kb,
    package,
    entry,
    force,
    user,
    host,
    no_git,
    git,
    tag,
    branch,
    rev,
    locked,
    yes,
    print,
    strict,
};

pub const ValueKind = enum { flag, text, file, directory, choice, integer };
pub const OptionSpec = struct {
    id: Option,
    name: []const u8,
    short: ?u8 = null,
    kind: ValueKind = .flag,
    metavar: []const u8 = "",
    description: []const u8,
    choices: []const []const u8 = &.{},
    minimum: u64 = 0,
    maximum: u64 = std.math.maxInt(usize),
    requires: ?Option = null,
    excludes: []const Option = &.{},
};

pub const options = [_]OptionSpec{
    .{ .id = .help, .name = "--help", .short = 'h', .description = "Show command help" },
    .{ .id = .color, .name = "--color", .kind = .choice, .metavar = "MODE", .choices = &.{ "auto", "always", "never" }, .description = "Color mode (default: auto; honors NO_COLOR)" },
    .{ .id = .project, .name = "--project", .kind = .file, .metavar = "FILE_OR_DIR", .description = "Load project configuration from ss.toml or a directory" },
    .{ .id = .asset_base_dir, .name = "--asset-base-dir", .kind = .directory, .metavar = "DIR", .description = "Resolve relative assets from this directory" },
    .{ .id = .output, .name = "--output", .kind = .file, .metavar = "FILE", .description = "Write to this output path" },
    .{ .id = .format, .name = "--format", .kind = .choice, .metavar = "FORMAT", .choices = &.{ "pdf", "html" }, .description = "Output format (render: pdf; present: html)" },
    .{ .id = .jobs, .name = "--jobs", .kind = .integer, .minimum = 1, .metavar = "N", .description = "Parallel page-processing jobs (overrides project configuration)" },
    .{ .id = .diagnostics_json, .name = "--diagnostics-json", .kind = .file, .metavar = "FILE", .description = "Write rendering diagnostics as JSON" },
    .{ .id = .diagnostic_level, .name = "--diagnostic-level", .kind = .choice, .metavar = "LEVEL", .choices = &.{ "note", "warning", "error", "off" }, .description = "Minimum diagnostic level (default: project setting or warning)", .excludes = &.{.warnings} },
    .{ .id = .warnings, .name = "--warnings", .kind = .choice, .metavar = "off", .choices = &.{"off"}, .description = "Show errors only", .excludes = &.{.diagnostic_level} },
    .{ .id = .quiet, .name = "--quiet", .description = "Hide progress and warning diagnostics; errors remain visible" },
    .{ .id = .measure_profile, .name = "--measure-profile", .description = "Print detailed timing counters on stderr" },
    .{ .id = .interval_ms, .name = "--interval-ms", .kind = .integer, .minimum = 1, .metavar = "N", .description = "Watch polling interval in milliseconds (default: 500)" },
    .{ .id = .no_open, .name = "--no-open", .description = "Print the presentation URL without opening a browser" },
    .{ .id = .profile, .name = "--profile", .kind = .directory, .metavar = "DIR", .description = "Save a Perfetto recording in a new directory" },
    .{ .id = .profile_buffer_kb, .name = "--profile-buffer-kb", .kind = .integer, .minimum = 64, .maximum = 1048576, .metavar = "N", .description = "Recording buffer in KiB (default: 32768)", .requires = .profile },
    .{ .id = .package, .name = "--package", .description = "Create a reusable package" },
    .{ .id = .entry, .name = "--entry", .kind = .file, .metavar = "FILE", .description = "Entry file (deck: slide.ss; package: lib.ss)" },
    .{ .id = .force, .name = "--force", .description = "Replace generated files, or clear a cache held by WYSIWYG" },
    .{ .id = .user, .name = "--user", .kind = .text, .metavar = "NAME", .description = "Repository owner", .requires = .package, .excludes = &.{.no_git} },
    .{ .id = .host, .name = "--host", .kind = .text, .metavar = "HOST", .description = "Git host (default: github.com)", .requires = .package, .excludes = &.{.no_git} },
    .{ .id = .no_git, .name = "--no-git", .description = "Skip Git initialization and origin setup", .requires = .package, .excludes = &.{ .user, .host } },
    .{ .id = .git, .name = "--git", .kind = .file, .metavar = "URL", .description = "Git repository URL or local path" },
    .{ .id = .tag, .name = "--tag", .kind = .text, .metavar = "TAG", .description = "Select a Git tag", .excludes = &.{ .branch, .rev } },
    .{ .id = .branch, .name = "--branch", .kind = .text, .metavar = "BRANCH", .description = "Select a Git branch", .excludes = &.{ .tag, .rev } },
    .{ .id = .rev, .name = "--rev", .kind = .text, .metavar = "COMMIT", .description = "Select a Git commit", .excludes = &.{ .tag, .branch } },
    .{ .id = .locked, .name = "--locked", .description = "Restore only; require an up-to-date ss.lock" },
    .{ .id = .yes, .name = "--yes", .short = 'y', .description = "Install completion without prompting", .excludes = &.{.print} },
    .{ .id = .print, .name = "--print", .description = "Print the completion script without installing", .excludes = &.{.yes} },
    .{ .id = .strict, .name = "--strict", .description = "Fail when doctor finds an issue" },
};

const analysis_options = [_]Option{ .project, .asset_base_dir, .diagnostic_level, .warnings, .quiet, .measure_profile, .profile, .profile_buffer_kb };
const output_options = analysis_options ++ [_]Option{ .jobs, .output };
const render_options = output_options ++ [_]Option{ .format, .diagnostics_json };

pub const CommandSpec = struct {
    id: Command,
    parent: ?Command = .root,
    name: []const u8,
    path: []const u8,
    description: []const u8,
    operands: []const []const u8 = &.{},
    required_operands: usize = 0,
    options: []const Option = &.{},
    required_options: []const Option = &.{},
};

pub const commands = [_]CommandSpec{
    .{ .id = .root, .parent = null, .name = "ss", .path = "", .description = "Create, render and present slides" },
    .{ .id = .init, .name = "init", .path = "init", .description = "Create a deck or package", .operands = &.{"dir"}, .options = &.{ .package, .entry, .force, .user, .host, .no_git } },
    .{ .id = .doctor, .name = "doctor", .path = "doctor", .description = "Check local setup", .operands = &.{"input.ss"}, .options = &.{ .project, .asset_base_dir, .strict } },
    .{ .id = .add, .name = "add", .path = "add", .description = "Add a Git package", .options = &.{ .git, .tag, .branch, .rev, .project }, .required_options = &.{.git} },
    .{ .id = .fetch, .name = "fetch", .path = "fetch", .description = "Resolve and fetch packages", .options = &.{ .locked, .project } },
    .{ .id = .update, .name = "update", .path = "update", .description = "Update Git packages", .operands = &.{"NAME"}, .options = &.{.project} },
    .{ .id = .status, .name = "status", .path = "status", .description = "Show local package status", .options = &.{.project} },
    .{ .id = .render, .name = "render", .path = "render", .description = "Write PDF or HTML", .operands = &.{ "input.ss", "output" }, .options = &render_options },
    .{ .id = .present, .name = "present", .path = "present", .description = "Open the browser presenter", .operands = &.{ "input.ss", "output.html" }, .options = &(render_options ++ [_]Option{.no_open}) },
    .{ .id = .dump, .name = "dump", .path = "dump", .description = "Write the evaluated document as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options },
    .{ .id = .expand, .name = "expand", .path = "expand", .description = "Print expanded AST as source text", .operands = &.{ "input.ss", "output.ss" }, .options = &.{ .project, .output } },
    .{ .id = .watch, .name = "watch", .path = "watch", .description = "Re-render when inputs change" },
    .{ .id = .watch_render, .parent = .watch, .name = "render", .path = "watch render", .description = "Re-render PDF or HTML", .operands = &.{ "input.ss", "output" }, .options = &(output_options ++ [_]Option{ .format, .interval_ms }) },
    .{ .id = .debug, .name = "debug", .path = "debug", .description = "Inspect scheduling and layout" },
    .{ .id = .debug_schedule, .parent = .debug, .name = "schedule", .path = "debug schedule", .description = "Write the execution graph as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &(analysis_options ++ [_]Option{.output}), .required_options = &.{.output} },
    .{ .id = .debug_layout, .parent = .debug, .name = "layout", .path = "debug layout", .description = "Inspect layout constraints and solving" },
    .{ .id = .debug_layout_conflicts, .parent = .debug_layout, .name = "conflicts", .path = "debug layout conflicts", .description = "Write layout conflicts as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options, .required_options = &.{.output} },
    .{ .id = .debug_layout_trace, .parent = .debug_layout, .name = "trace", .path = "debug layout trace", .description = "Write the layout solver trace as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options, .required_options = &.{.output} },
    .{ .id = .cache, .name = "cache", .path = "cache", .description = "Manage caches" },
    .{ .id = .cache_project, .parent = .cache, .name = "project", .path = "cache project", .description = "Manage the project render cache" },
    .{ .id = .cache_project_clear, .parent = .cache_project, .name = "clear", .path = "cache project clear", .description = "Clear the project render cache", .options = &.{.force} },
    .{ .id = .cache_project_stats, .parent = .cache_project, .name = "stats", .path = "cache project stats", .description = "Show project render cache usage" },
    .{ .id = .cache_tree_sitter, .parent = .cache, .name = "tree-sitter", .path = "cache tree-sitter", .description = "Manage the tree-sitter cache" },
    .{ .id = .cache_tree_sitter_clear, .parent = .cache_tree_sitter, .name = "clear", .path = "cache tree-sitter clear", .description = "Clear the tree-sitter cache" },
    .{ .id = .cache_tree_sitter_prune, .parent = .cache_tree_sitter, .name = "prune", .path = "cache tree-sitter prune", .description = "Remove unused tree-sitter bundles" },
    .{ .id = .cache_tree_sitter_stats, .parent = .cache_tree_sitter, .name = "stats", .path = "cache tree-sitter stats", .description = "Show tree-sitter cache usage" },
    .{ .id = .lsp, .name = "lsp", .path = "lsp", .description = "Run the language server over stdio", .options = &.{ .measure_profile, .profile, .profile_buffer_kb } },
    .{ .id = .version, .name = "version", .path = "version", .description = "Show build and native dependency versions" },
    .{ .id = .completion, .name = "completion", .path = "completion", .description = "Print or install shell completion", .operands = &.{"SHELL"}, .required_operands = 1, .options = &.{ .yes, .print } },
    .{ .id = .help, .name = "help", .path = "help", .description = "Show help for a command" },
};

pub fn command(id: Command) *const CommandSpec {
    for (&commands) |*spec| if (spec.id == id) return spec;
    unreachable;
}

pub fn option(id: Option) *const OptionSpec {
    for (&options) |*spec| if (spec.id == id) return spec;
    unreachable;
}

pub fn child(parent: Command, name: []const u8) ?Command {
    for (commands) |spec| if (spec.parent == parent and std.mem.eql(u8, spec.name, name)) return spec.id;
    return null;
}

pub fn hasChildren(id: Command) bool {
    for (commands) |spec| if (spec.parent == id) return true;
    return false;
}

pub fn accepts(id: Command, opt: Option) bool {
    if (opt == .help or opt == .color) return true;
    for (command(id).options) |allowed| if (allowed == opt) return true;
    return false;
}

pub fn choices(id: Command, opt: Option) []const []const u8 {
    if (id == .present and opt == .format) return &.{"html"};
    return option(opt).choices;
}

pub const Parsed = struct {
    command: Command = .root,
    help: bool = false,
    values: [options.len]?[]const u8 = @splat(null),
    operands: [2]?[]const u8 = @splat(null),
    operand_count: usize = 0,

    pub fn value(self: Parsed, id: Option) ?[]const u8 {
        return self.values[@backingInt(id)];
    }

    pub fn flag(self: Parsed, id: Option) bool {
        return self.value(id) != null;
    }

    pub fn number(self: Parsed, id: Option, default: u64) u64 {
        return if (self.value(id)) |text| std.fmt.parseUnsigned(u64, text, 10) catch unreachable else default;
    }
};

pub const Failure = struct {
    command: Command = .root,
    kind: enum { unknown_command, missing_command, unknown_option, missing_value, invalid_value, duplicate, unexpected_operand, missing_operand, required, conflict } = .unknown_command,
    argument: []const u8 = "",
    related: []const u8 = "",

    pub fn message(self: Failure, buffer: []u8) []const u8 {
        return switch (self.kind) {
            .unknown_command => std.fmt.bufPrint(buffer, "unknown command after 'ss {s}': {s}", .{ command(self.command).path, self.argument }),
            .missing_command => std.fmt.bufPrint(buffer, "missing subcommand for 'ss {s}'", .{command(self.command).path}),
            .unknown_option => std.fmt.bufPrint(buffer, "unknown flag for 'ss {s}': {s}", .{ command(self.command).path, self.argument }),
            .missing_value => std.fmt.bufPrint(buffer, "missing value for {s}", .{self.argument}),
            .invalid_value => std.fmt.bufPrint(buffer, "invalid {s} value: {s}", .{ self.argument, self.related }),
            .duplicate => std.fmt.bufPrint(buffer, "{s} specified more than once", .{self.argument}),
            .unexpected_operand => std.fmt.bufPrint(buffer, "unexpected argument for 'ss {s}': {s}", .{ command(self.command).path, self.argument }),
            .missing_operand => std.fmt.bufPrint(buffer, "missing {s}", .{self.argument}),
            .required => std.fmt.bufPrint(buffer, "{s} requires {s}", .{ self.argument, self.related }),
            .conflict => std.fmt.bufPrint(buffer, "{s} cannot be combined with {s}", .{ self.argument, self.related }),
        } catch "invalid command arguments";
    }

    fn fail(self: *Failure, id: Command, kind: @FieldType(Failure, "kind"), argument: []const u8, related: []const u8) error{CliUsage} {
        self.* = .{ .command = id, .kind = kind, .argument = argument, .related = related };
        return error.CliUsage;
    }
};

/// Parse and validate argv without I/O, allocation, or global state changes.
pub fn parse(args: []const []const u8, failure: *Failure) error{CliUsage}!Parsed {
    var parsed = Parsed{};
    var literal = false;
    var help_path = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!literal and std.mem.eql(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (!literal and parsed.command == .root and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V"))) {
            parsed.command = .version;
            continue;
        }
        if (!literal and arg.len > 1 and arg[0] == '-') {
            const equal = std.mem.indexOfScalar(u8, arg, '=');
            const name = arg[0 .. equal orelse arg.len];
            const spec = for (&options) |*candidate| {
                if (std.mem.eql(u8, name, candidate.name) or (name.len == 2 and name[0] == '-' and candidate.short != null and name[1] == candidate.short.?)) break candidate;
            } else return failure.fail(parsed.command, .unknown_option, name, "");
            if (!accepts(parsed.command, spec.id)) return failure.fail(parsed.command, .unknown_option, name, "");
            if (parsed.flag(spec.id)) return failure.fail(parsed.command, .duplicate, spec.name, "");
            var value: []const u8 = "";
            if (spec.kind == .flag) {
                if (equal != null) return failure.fail(parsed.command, .invalid_value, spec.name, arg[equal.? + 1 ..]);
            } else {
                if (equal) |index| {
                    value = arg[index + 1 ..];
                } else {
                    if (i + 1 == args.len or (args[i + 1].len > 1 and args[i + 1][0] == '-')) return failure.fail(parsed.command, .missing_value, spec.name, "");
                    i += 1;
                    value = args[i];
                }
                if (value.len == 0) return failure.fail(parsed.command, .missing_value, spec.name, "");
                if (spec.kind == .choice) {
                    const valid = for (choices(parsed.command, spec.id)) |candidate| {
                        if (std.mem.eql(u8, value, candidate)) break true;
                    } else false;
                    if (!valid) return failure.fail(parsed.command, .invalid_value, spec.name, value);
                } else if (spec.kind == .integer) {
                    const number = std.fmt.parseUnsigned(u64, value, 10) catch return failure.fail(parsed.command, .invalid_value, spec.name, value);
                    if (number < spec.minimum or number > spec.maximum) return failure.fail(parsed.command, .invalid_value, spec.name, value);
                }
            }
            parsed.values[@backingInt(spec.id)] = value;
            if (spec.id == .help) parsed.help = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "help")) {
            if (parsed.command == .root) {
                if (help_path) parsed.command = .help;
                help_path = true;
            }
            parsed.help = true;
            continue;
        }
        if (hasChildren(parsed.command)) {
            parsed.command = child(parsed.command, arg) orelse return failure.fail(parsed.command, .unknown_command, arg, "");
            continue;
        }
        const spec = command(parsed.command);
        if (help_path or parsed.operand_count == spec.operands.len) return failure.fail(parsed.command, .unexpected_operand, arg, "");
        if (parsed.operand_count == 1 and accepts(parsed.command, .output)) {
            if (parsed.flag(.output)) return failure.fail(parsed.command, .duplicate, "output path", "");
            parsed.values[@backingInt(Option.output)] = arg;
        }
        parsed.operands[parsed.operand_count] = arg;
        parsed.operand_count += 1;
    }
    if (parsed.command == .root or parsed.command == .help) parsed.help = true;
    if (parsed.help) return parsed;
    if (hasChildren(parsed.command)) return failure.fail(parsed.command, .missing_command, "", "");
    const spec = command(parsed.command);
    if (parsed.operand_count < spec.required_operands) return failure.fail(parsed.command, .missing_operand, spec.operands[parsed.operand_count], "");
    if (parsed.command == .completion) {
        const shell = parsed.operands[0].?;
        if (!std.mem.eql(u8, shell, "bash") and !std.mem.eql(u8, shell, "zsh") and !std.mem.eql(u8, shell, "fish")) return failure.fail(parsed.command, .invalid_value, "shell", shell);
    }
    for (spec.required_options) |id| if (!parsed.flag(id)) return failure.fail(parsed.command, .required, spec.path, option(id).name);
    for (options) |opt| {
        if (!parsed.flag(opt.id)) continue;
        if (opt.requires) |required| if (!parsed.flag(required)) return failure.fail(parsed.command, .required, opt.name, option(required).name);
        for (opt.excludes) |excluded| if (parsed.flag(excluded)) return failure.fail(parsed.command, .conflict, opt.name, option(excluded).name);
    }
    return parsed;
}
