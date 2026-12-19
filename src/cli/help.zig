const std = @import("std");
const utils = @import("utils");
const arguments = @import("arguments.zig");
const terminal = @import("terminal.zig");

pub const Output = terminal.Output;

pub fn usage(io: std.Io, output: Output, id: arguments.Command) !void {
    const spec = arguments.command(id);
    try utils.io.print(io, output, "Usage: ss{s}{s}", .{ if (spec.path.len == 0) "" else " ", spec.path });
    if (arguments.hasChildren(id)) try utils.io.writeAll(io, output, " <command>");
    for (spec.operands, 0..) |name, i| try utils.io.print(io, output, " {s}{s}{s}", .{
        if (i < spec.required_operands) "<" else "[", name, if (i < spec.required_operands) ">" else "]",
    });
    for (spec.required_options) |opt| {
        const definition = arguments.option(opt);
        try utils.io.print(io, output, " {s} {s}", .{ definition.name, definition.metavar });
    }
    try utils.io.writeAll(io, output, " [options]\n");
}

pub fn brief(io: std.Io, output: Output, id: arguments.Command) !void {
    try usage(io, output, id);
    try utils.io.print(io, output, "Run 'ss{s}{s} --help' for details.\n", .{ if (id == .root) "" else " ", arguments.command(id).path });
}

pub fn show(io: std.Io, output: Output, id: arguments.Command) !void {
    const spec = arguments.command(id);
    const bold = if (terminal.useColor(output)) "\x1b[1m" else "";
    const reset = if (terminal.useColor(output)) "\x1b[0m" else "";
    try utils.io.print(io, output, "{s}{s}{s}\n\n", .{ bold, spec.description, reset });
    try usage(io, output, id);
    if (arguments.hasChildren(id)) {
        try utils.io.print(io, output, "\n{s}Commands:{s}\n", .{ bold, reset });
        for (arguments.commands) |entry| if (entry.parent == id) {
            try utils.io.print(io, output, "  ss {s:<24} {s}\n", .{ entry.path, entry.description });
        };
    }
    try utils.io.print(io, output, "\n{s}Options:{s}\n", .{ bold, reset });
    for (arguments.options) |opt| {
        if (!arguments.accepts(id, opt.id) or (opt.profiling and !utils.profile.available)) continue;
        try utils.io.print(io, output, "  {s}{s}{s}", .{ bold, opt.name, reset });
        if (opt.short) |short| try utils.io.print(io, output, ", -{c}", .{short});
        if (opt.kind != .flag) try utils.io.print(io, output, " {s}", .{opt.metavar});
        try utils.io.print(io, output, "\n      {s}", .{arguments.optionDescription(id, opt.id)});
        const values = opt.choices;
        if (values.len > 0) {
            try utils.io.writeAll(io, output, "; values: ");
            for (values, 0..) |value, i| try utils.io.print(io, output, "{s}{s}", .{ if (i == 0) "" else ", ", value });
        }
        if (opt.requires) |required| try utils.io.print(io, output, "; requires {s}", .{arguments.option(required).name});
        try utils.io.writeAll(io, output, "\n");
    }
    try utils.io.writeAll(io, output, "\nOptions accept --name VALUE or --name=VALUE. Use -- before literal filenames.\n");
    try utils.io.writeAll(io, output, description(id));
    try utils.io.writeAll(io, output, "\nExit status: 0 success, 1 processing failure, 2 invalid command arguments or output paths, 141 stdout closed by its reader.\nResults are written to stdout; diagnostics, failures and progress to stderr.\n");
}

fn description(id: arguments.Command) []const u8 {
    return switch (id) {
        .root, .help => "\nUse 'ss help COMMAND' or 'ss COMMAND --help', including nested commands.\nExamples:\n  ss init slides\n  ss render --project slides\n  ss help debug layout trace\n",
        .init => "\nWith --package, initialize Git and set origin to https://HOST/USER/NAME.ss.\nRead github.user for GitHub, or ask for the owner when it is not configured.\nNo commits, pushes, or remote repositories are created.\nExamples:\n  ss init slides --entry talk.ss\n  ss init --package arrows\n",
        .package, .package_add, .package_fetch, .package_update => "\nAdd records a dependency in ss.toml, downloads it and writes ss.lock.\nRemove deletes a dependency from ss.toml and ss.lock without network access.\nFetch restores locked commits, resolving new or changed declarations.\nFetch --locked requires an up-to-date ss.lock.\nUpdate refreshes the selected source throughout the dependency graph.\nImports use pkg:NAME or pkg:NAME/module; repositories declare [package].\nRendering and the language server use fetched packages without networking.\nUse asset_path(\"assets/logo.svg\") for assets relative to a library module.\nExamples:\n  ss package add --git https://github.com/abap34/arrows.ss --tag v1.0.0\n  ss package fetch --locked\n  ss package update arrows\n  ss package remove arrows\n",
        .package_remove => "\nRemove the dependency NAME from ss.toml, keeping the rest of the file and its\ncomments, and drop it and the packages only it needed from ss.lock.\nNo network access. Fails when NAME is not a dependency in ss.toml.\nExample: ss package remove arrows\n",
        .package_status => "\nShow declared dependencies, locked commits and local fetch status.\nNo network access or file changes. Does not check remote updates.\nExit successfully when status can be read, even if fetching is needed.\n",
        .render, .present => "\nAn explicit input selects the entry file; --project selects ss.toml.\nWithout either, discover ss.toml from the current directory upwards.\nCLI options override project configuration; --quiet keeps errors visible.\nRender defaults to a sibling .pdf file; --format html writes self-contained HTML.\nPresent always writes HTML and prints its URL. Render --watch rebuilds after edits.\nExamples:\n  ss render --project slides --output deck.pdf\n  ss render slide.ss --format html --output deck.html\n  ss present slide.ss --no-open\n  ss render slide.ss --watch\n",
        .debug_dump => "\nWrite JSON to stdout, or to --output FILE. Diagnostics and progress go to stderr.\nInput and project discovery match render.\nExample: ss debug dump --project slides --output deck.json\n",
        .debug_expand => "\nPrint the entry file's expanded AST before type checking or evaluation.\nImports are retained without loading their modules. Generated identifiers and\nprimitive calls make this inspection output; it is not surface-language input.\nComposition metadata is shown in comments. Source spans are omitted.\n",
        .debug => "\nExamples:\n  ss debug schedule slide.ss --output execution.json\n  ss debug layout trace slide.ss --output layout-trace.json\n",
        .debug_layout => "\nExamples:\n  ss debug layout conflicts slide.ss --output conflicts.json\n  ss debug layout trace slide.ss --output layout-trace.json\n",
        .debug_schedule => "\nWrite JSON to stdout, or to --output FILE. Diagnostics and progress go to stderr.\nInput and project discovery match render. Takes no --jobs: it solves no layouts.\n",
        .debug_layout_trace, .debug_layout_conflicts => "\nWrite JSON to stdout, or to --output FILE. Diagnostics and progress go to stderr.\nInput and project discovery match render.\n",
        .cache_clear => "\nThe default scope is project: the render cache and the pages of 'ss present'\nin the project's cache directory. Fetched packages are kept. --scope global\nselects shared syntax parsers. --force is available only for project caches.\nWithout it, fail while the cache is in use. With --force, wait for active\nrendering before clearing resources held by WYSIWYG. In-memory caches stay\nintact. WYSIWYG may need rebuilding or reopening.\n",
        .cache, .cache_stats, .cache_prune => "\nCaches live in $XDG_CACHE_HOME/ss, or ~/.cache/ss: each project directory's\nunder projects/NAME-HASH, and the shared syntax parsers under tree-sitter. The\ndefault scope is the project of --project or of ss.toml discovered from the\ncurrent directory, or the current directory without one; --scope global\nselects the shared syntax parsers.\nProject pruning applies cache.max_size_mib from ss.toml, or 512 MiB,\nimmediately even when automatic pruning is disabled. Global pruning removes\nolder parser bundles and temporary build files. Active resources remain\nprotected.\nExamples:\n  ss cache stats\n  ss cache clear --project slides\n  ss cache prune --scope global\n",
        .doctor => "\nShow build metadata, native dependency versions, project discovery, optional\nrender tools and syntax parser health. --strict fails if issues are found.\n",
        // --profile exists only in builds with profiling.
        .lsp => if (utils.profile.available)
            "\nStandard input and output carry LSP messages only. Diagnostics and optional\ntiming counters go to stderr. --profile records operations; ss/profile\nexports a checkpoint.\n"
        else
            "\nStandard input and output carry LSP messages only. Diagnostics and optional\ntiming counters go to stderr.\n",
        .completion => "\nSHELL is bash, zsh or fish. --print does not write files.\nInstallation asks for confirmation unless --yes is supplied.\nExamples:\n  ss completion zsh\n  ss completion bash --print\n",
        else => "",
    };
}
