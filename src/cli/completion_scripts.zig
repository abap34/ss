const std = @import("std");
const arguments = @import("arguments.zig");

pub const Shell = enum { bash, zsh, fish };

/// The completion script for `shell`. Options that need a profiling build
/// are offered only when `profiling` says this build has it.
pub fn generate(allocator: std.mem.Allocator, shell: Shell, profiling: bool) ![]u8 {
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    if (shell == .zsh) try writer.writeAll("#compdef ss\n");
    try begin(writer, shell, "__ss_children", false);
    for (arguments.commands) |command| {
        try entry(writer, shell, command.path);
        for (arguments.commands) |child| if (child.parent == command.id) try writer.print("{s} ", .{child.name});
        try endEntry(writer, shell);
    }
    try end(writer, shell);

    try begin(writer, shell, "__ss_options", false);
    for (arguments.commands) |command| {
        try entry(writer, shell, command.path);
        for (arguments.options) |option| if (arguments.accepts(command.id, option.id) and (profiling or !option.profiling)) {
            try writer.print("{s} ", .{option.name});
            if (option.short) |short| try writer.print("-{c} ", .{short});
        };
        try endEntry(writer, shell);
    }
    try end(writer, shell);

    try begin(writer, shell, "__ss_canonical", false);
    for (arguments.options) |option| {
        try entry(writer, shell, option.name);
        try writer.writeAll(option.name);
        try endEntry(writer, shell);
        if (option.short) |short| {
            var name = [_]u8{ '-', short };
            try entry(writer, shell, &name);
            try writer.writeAll(option.name);
            try endEntry(writer, shell);
        }
    }
    try end(writer, shell);

    try begin(writer, shell, "__ss_kind", false);
    for (arguments.options) |option| {
        try entry(writer, shell, option.name);
        try writer.writeAll(@tagName(option.kind));
        try endEntry(writer, shell);
    }
    try end(writer, shell);

    try begin(writer, shell, "__ss_values", true);
    for (arguments.commands) |command| {
        for (arguments.options) |option| {
            if (!arguments.accepts(command.id, option.id) or option.kind != .choice) continue;
            var buffer: [128]u8 = undefined;
            const key = try std.fmt.bufPrint(&buffer, "{s}|{s}", .{ command.path, option.name });
            try entry(writer, shell, key);
            for (option.choices) |value| try writer.print("{s} ", .{value});
            try endEntry(writer, shell);
        }
    }
    try end(writer, shell);

    try begin(writer, shell, "__ss_conflicts", false);
    for (arguments.options) |option| {
        try entry(writer, shell, option.name);
        try writer.print("{s} ", .{option.name});
        for (option.excludes) |excluded| try writer.print("{s} ", .{arguments.option(excluded).name});
        try endEntry(writer, shell);
        if (option.short) |short| {
            var name = [_]u8{ '-', short };
            try entry(writer, shell, &name);
            try writer.print("{s} ", .{option.name});
            for (option.excludes) |excluded| try writer.print("{s} ", .{arguments.option(excluded).name});
            try endEntry(writer, shell);
        }
    }
    try end(writer, shell);

    // What an operand of a command names, when it is not a file.
    try begin(writer, shell, "__ss_operand", false);
    for (arguments.commands) |command| if (arguments.operandsNameDependencies(command.id)) {
        try entry(writer, shell, command.path);
        try writer.writeAll("dependency");
        try endEntry(writer, shell);
    };
    try end(writer, shell);

    try writer.writeAll(switch (shell) {
        .bash => @embedFile("completion/bash.sh"),
        .zsh => @embedFile("completion/zsh.sh"),
        .fish => @embedFile("completion/fish.sh"),
    });
    if (shell == .fish) try fishRules(writer, profiling);
    return output.toOwnedSlice();
}

fn begin(writer: *std.Io.Writer, shell: Shell, name: []const u8, pair: bool) !void {
    if (shell == .fish) {
        try writer.print("function {s}\n    switch \"$argv[1]{s}\"\n", .{ name, if (pair) "|$argv[2]" else "" });
    } else try writer.print("{s}() {{\n  case \"$1{s}\" in\n", .{ name, if (pair) "|$2" else "" });
}

fn entry(writer: *std.Io.Writer, shell: Shell, key: []const u8) !void {
    if (shell == .fish) {
        try writer.print("    case '{s}'\n      printf '%s\\n' '", .{key});
    } else try writer.print("    '{s}') printf '%s\\n' '", .{key});
}

fn endEntry(writer: *std.Io.Writer, shell: Shell) !void {
    try writer.writeAll(if (shell == .fish) "'\n" else "' ;;\n");
}

fn end(writer: *std.Io.Writer, shell: Shell) !void {
    try writer.writeAll(if (shell == .fish) "    end\nend\n" else "  esac\n}\n");
}

fn fishRules(writer: *std.Io.Writer, profiling: bool) !void {
    for (arguments.commands) |command| {
        for (arguments.commands) |child| if (child.parent == command.id) {
            try writer.print("complete -c ss -n '__ss_at \"{s}\"' -f -a '{s}' -d ", .{ command.path, child.name });
            try fishQuote(writer, child.description);
            try writer.writeByte('\n');
        };
        if (command.id == .completion) try writer.writeAll("complete -c ss -n '__ss_at \"completion\"' -f -a 'bash zsh fish'\n");
        if (arguments.operandsNameDependencies(command.id)) try writer.print("complete -c ss -n '__ss_at \"{s}\"' -f -a '(__ss_dependency_names)' -d 'Dependency in ss.toml'\n", .{command.path});
        for (arguments.options) |option| {
            if (!arguments.accepts(command.id, option.id) or (option.profiling and !profiling)) continue;
            try writer.print("complete -c ss -n '__ss_offer \"{s}\" \"{s}\"' -l {s}", .{ command.path, option.name, option.name[2..] });
            if (option.short) |short| try writer.print(" -s {c}", .{short});
            if (option.kind != .flag) try writer.writeAll(" -r");
            switch (option.kind) {
                .file => try writer.writeAll(" -F"),
                .directory => try writer.writeAll(" -f -a '(__fish_complete_directories)'"),
                .choice => {
                    try writer.writeAll(" -f -a '");
                    for (option.choices) |value| try writer.print("{s} ", .{value});
                    try writer.writeAll("'");
                },
                .text, .integer => try writer.writeAll(" -f"),
                .flag => {},
            }
            try writer.writeAll(" -d ");
            try fishQuote(writer, arguments.optionDescription(command.id, option.id));
            try writer.writeByte('\n');
        }
    }
}

fn fishQuote(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('\'');
    for (text) |byte| {
        if (byte == '\'' or byte == '\\') try writer.writeByte('\\');
        try writer.writeByte(byte);
    }
    try writer.writeByte('\'');
}
