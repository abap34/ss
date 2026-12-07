const std = @import("std");

pub const Command = enum {
    root,
    init,
    doctor,
    package,
    package_add,
    package_remove,
    package_fetch,
    package_update,
    package_status,
    render,
    present,
    debug,
    debug_dump,
    debug_expand,
    debug_schedule,
    debug_layout,
    debug_layout_conflicts,
    debug_layout_trace,
    cache,
    cache_clear,
    cache_prune,
    cache_stats,
    lsp,
    version,
    completion,
    help,
};

pub const Option = enum {
    help,
    version,
    color,
    project,
    asset_base_dir,
    output,
    format,
    jobs,
    diagnostics_json,
    diagnostic_level,
    quiet,
    measure_profile,
    watch,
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
    scope,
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
    /// Exists only in builds made with -Dprofiling=true; help and completion
    /// leave it out of other builds, and the CLI rejects it there.
    profiling: bool = false,
};

pub const options = [_]OptionSpec{
    .{ .id = .help, .name = "--help", .short = 'h', .description = "Show command help" },
    .{ .id = .version, .name = "--version", .short = 'V', .description = "Show the ss version" },
    .{ .id = .color, .name = "--color", .kind = .choice, .metavar = "MODE", .choices = &.{ "auto", "always", "never" }, .description = "Color mode (default: auto; honors NO_COLOR)" },
    .{ .id = .project, .name = "--project", .kind = .file, .metavar = "FILE_OR_DIR", .description = "Load project configuration from ss.toml or a directory" },
    .{ .id = .asset_base_dir, .name = "--asset-base-dir", .kind = .directory, .metavar = "DIR", .description = "Resolve relative assets from this directory" },
    .{ .id = .output, .name = "--output", .kind = .file, .metavar = "FILE", .description = "Write to this output path" },
    .{ .id = .format, .name = "--format", .kind = .choice, .metavar = "FORMAT", .choices = &.{ "pdf", "html" }, .description = "Output format (default: pdf)" },
    .{ .id = .jobs, .name = "--jobs", .kind = .integer, .minimum = 1, .metavar = "N", .description = "Parallel page-processing jobs (overrides project configuration)" },
    .{ .id = .diagnostics_json, .name = "--diagnostics-json", .kind = .file, .metavar = "FILE", .description = "Write rendering diagnostics as JSON" },
    .{ .id = .diagnostic_level, .name = "--diagnostic-level", .kind = .choice, .metavar = "LEVEL", .choices = &.{ "warning", "error", "off" }, .description = "Minimum diagnostic level (default: project setting or warning)" },
    .{ .id = .quiet, .name = "--quiet", .description = "Hide progress and warning diagnostics; errors remain visible" },
    .{ .id = .measure_profile, .name = "--measure-profile", .description = "Print detailed timing counters on stderr" },
    .{ .id = .watch, .name = "--watch", .description = "Re-render when inputs change" },
    .{ .id = .interval_ms, .name = "--interval-ms", .kind = .integer, .minimum = 50, .metavar = "N", .description = "Watch polling interval in milliseconds, at least 50 (default: 500)", .requires = .watch },
    .{ .id = .no_open, .name = "--no-open", .description = "Print the presentation URL without opening a browser" },
    .{ .id = .profile, .name = "--profile", .kind = .directory, .metavar = "DIR", .description = "Save a Perfetto recording in a new directory", .profiling = true },
    .{ .id = .profile_buffer_kb, .name = "--profile-buffer-kb", .kind = .integer, .minimum = 64, .maximum = 1048576, .metavar = "N", .description = "Recording buffer in KiB (default: 32768)", .requires = .profile, .profiling = true },
    .{ .id = .package, .name = "--package", .description = "Create a reusable package" },
    .{ .id = .entry, .name = "--entry", .kind = .file, .metavar = "FILE", .description = "Entry file (deck: slide.ss; package: lib.ss)" },
    .{ .id = .force, .name = "--force", .description = "Proceed where the command would stop; see its help" },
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
    .{ .id = .scope, .name = "--scope", .kind = .choice, .metavar = "SCOPE", .choices = &.{ "project", "global" }, .description = "Cache scope (default: project; global: shared syntax parsers)" },
};

const analysis_options = [_]Option{ .project, .asset_base_dir, .diagnostic_level, .quiet, .measure_profile, .profile, .profile_buffer_kb };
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
    .{ .id = .package, .name = "package", .path = "package", .description = "Manage the project's Git package dependencies" },
    .{ .id = .package_add, .parent = .package, .name = "add", .path = "package add", .description = "Add a Git package to ss.toml and fetch it", .options = &.{ .git, .tag, .branch, .rev, .project }, .required_options = &.{.git} },
    .{ .id = .package_remove, .parent = .package, .name = "remove", .path = "package remove", .description = "Remove a dependency from ss.toml and ss.lock", .operands = &.{"NAME"}, .required_operands = 1, .options = &.{.project} },
    .{ .id = .package_fetch, .parent = .package, .name = "fetch", .path = "package fetch", .description = "Resolve and fetch packages", .options = &.{ .locked, .project } },
    .{ .id = .package_update, .parent = .package, .name = "update", .path = "package update", .description = "Update Git packages", .operands = &.{"NAME"}, .options = &.{.project} },
    .{ .id = .package_status, .parent = .package, .name = "status", .path = "package status", .description = "Show local package status", .options = &.{.project} },
    .{ .id = .render, .name = "render", .path = "render", .description = "Write PDF or HTML, optionally watching for changes", .operands = &.{ "input.ss", "output" }, .options = &(render_options ++ [_]Option{ .watch, .interval_ms }) },
    .{ .id = .present, .name = "present", .path = "present", .description = "Open the browser presenter", .operands = &.{ "input.ss", "output.html" }, .options = &(output_options ++ [_]Option{ .diagnostics_json, .no_open }) },
    .{ .id = .debug, .name = "debug", .path = "debug", .description = "Inspect expansion, evaluation, scheduling and layout" },
    .{ .id = .debug_dump, .parent = .debug, .name = "dump", .path = "debug dump", .description = "Write the evaluated document as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options },
    .{ .id = .debug_expand, .parent = .debug, .name = "expand", .path = "debug expand", .description = "Print expanded AST as source text", .operands = &.{ "input.ss", "output.ss" }, .options = &.{ .project, .output } },
    .{ .id = .debug_schedule, .parent = .debug, .name = "schedule", .path = "debug schedule", .description = "Write the execution graph as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &(analysis_options ++ [_]Option{.output}) },
    .{ .id = .debug_layout, .parent = .debug, .name = "layout", .path = "debug layout", .description = "Inspect layout constraints and solving" },
    .{ .id = .debug_layout_conflicts, .parent = .debug_layout, .name = "conflicts", .path = "debug layout conflicts", .description = "Write layout conflicts as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options },
    .{ .id = .debug_layout_trace, .parent = .debug_layout, .name = "trace", .path = "debug layout trace", .description = "Write the layout solver trace as JSON", .operands = &.{ "input.ss", "output.json" }, .options = &output_options },
    .{ .id = .cache, .name = "cache", .path = "cache", .description = "Manage caches" },
    .{ .id = .cache_clear, .parent = .cache, .name = "clear", .path = "cache clear", .description = "Clear the selected cache", .options = &.{ .scope, .project, .force } },
    .{ .id = .cache_prune, .parent = .cache, .name = "prune", .path = "cache prune", .description = "Remove old cache entries", .options = &.{ .scope, .project } },
    .{ .id = .cache_stats, .parent = .cache, .name = "stats", .path = "cache stats", .description = "Show cache usage", .options = &.{ .scope, .project } },
    .{ .id = .lsp, .name = "lsp", .path = "lsp", .description = "Run the language server over stdio", .options = &.{ .measure_profile, .profile, .profile_buffer_kb } },
    .{ .id = .version, .parent = null, .name = "--version", .path = "--version", .description = "Show the ss version" },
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

/// Whether the operands of a command name dependencies in ss.toml, which
/// shell completion offers instead of files.
pub fn operandsNameDependencies(id: Command) bool {
    return id == .package_remove or id == .package_update;
}

pub fn hasChildren(id: Command) bool {
    for (commands) |spec| if (spec.parent == id) return true;
    return false;
}

/// What an option does for a command: the option's description, unless its
/// meaning depends on the command.
pub fn optionDescription(id: Command, opt: Option) []const u8 {
    return switch (opt) {
        .force => switch (id) {
            .init => "Overwrite existing generated files",
            .cache_clear => "Wait for WYSIWYG previews to release the project cache, then clear it",
            else => option(opt).description,
        },
        .project => switch (id) {
            .cache_clear, .cache_prune, .cache_stats => "Select the project of an ss.toml, a directory or a deck file, as rendering a deck there does (default: the current directory)",
            else => option(opt).description,
        },
        else => option(opt).description,
    };
}

pub fn accepts(id: Command, opt: Option) bool {
    if (opt == .help or opt == .color) return true;
    if (opt == .version) return id == .root or id == .version;
    for (command(id).options) |allowed| if (allowed == opt) return true;
    return false;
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
        // `ss` itself has an empty path.
        const path = command(self.command).path;
        const space: []const u8 = if (path.len == 0) "" else " ";
        return switch (self.kind) {
            // The package commands are subcommands of `ss package`.
            .unknown_command => if (self.command == .root and child(.package, self.argument) != null)
                std.fmt.bufPrint(buffer, "unknown command: {s}; did you mean 'ss package {s}'?", .{ self.argument, self.argument })
            else if (self.command == .root)
                std.fmt.bufPrint(buffer, "unknown command: {s}", .{self.argument})
            else
                std.fmt.bufPrint(buffer, "unknown command after 'ss {s}': {s}", .{ path, self.argument }),
            .missing_command => std.fmt.bufPrint(buffer, "missing subcommand for 'ss{s}{s}'", .{ space, path }),
            .unknown_option => std.fmt.bufPrint(buffer, "unknown flag for 'ss{s}{s}': {s}", .{ space, path, self.argument }),
            .missing_value => std.fmt.bufPrint(buffer, "missing value for {s}", .{self.argument}),
            .invalid_value => std.fmt.bufPrint(buffer, "invalid {s} value: {s}", .{ self.argument, self.related }),
            .duplicate => std.fmt.bufPrint(buffer, "{s} specified more than once", .{self.argument}),
            .unexpected_operand => std.fmt.bufPrint(buffer, "unexpected argument for 'ss{s}{s}': {s}", .{ space, path, self.argument }),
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
                    const valid = for (spec.choices) |candidate| {
                        if (std.mem.eql(u8, value, candidate)) break true;
                    } else false;
                    if (!valid) return failure.fail(parsed.command, .invalid_value, spec.name, value);
                } else if (spec.kind == .integer) {
                    const number = std.fmt.parseUnsigned(u64, value, 10) catch return failure.fail(parsed.command, .invalid_value, spec.name, value);
                    if (number < spec.minimum or number > spec.maximum) return failure.fail(parsed.command, .invalid_value, spec.name, value);
                }
            }
            parsed.values[@backingInt(spec.id)] = value;
            if (spec.id == .version) parsed.command = .version;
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
    if (parsed.command == .cache_clear and parsed.flag(.force) and std.mem.eql(u8, parsed.value(.scope) orelse "project", "global"))
        return failure.fail(parsed.command, .conflict, "--force", "--scope=global");
    if ((parsed.command == .cache_clear or parsed.command == .cache_prune or parsed.command == .cache_stats) and
        parsed.flag(.project) and std.mem.eql(u8, parsed.value(.scope) orelse "project", "global"))
        return failure.fail(parsed.command, .conflict, "--project", "--scope=global");
    for (spec.required_options) |id| if (!parsed.flag(id)) return failure.fail(parsed.command, .required, spec.path, option(id).name);
    for (options) |opt| {
        if (!parsed.flag(opt.id)) continue;
        if (opt.requires) |required| if (!parsed.flag(required)) return failure.fail(parsed.command, .required, opt.name, option(required).name);
        for (opt.excludes) |excluded| if (parsed.flag(excluded)) return failure.fail(parsed.command, .conflict, opt.name, option(excluded).name);
    }
    return parsed;
}
