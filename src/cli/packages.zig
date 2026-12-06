const std = @import("std");
const project = @import("project");
const packages = project.packages;
const utils = @import("utils");

pub const Options = struct {
    name: ?[]const u8 = null,
    locked: bool = false,
    git: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    project: ?[]const u8 = null,
};

/// The `ss package` subcommands.
pub const Command = enum { add, remove, fetch, update, status };

pub fn run(a: std.mem.Allocator, io: std.Io, environ: std.process.Environ, command: Command, options: Options) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temporary = arena.allocator();
    if (options.name) |name| if (!packages.manifest.validName(name)) return error.InvalidDependencyName;
    const config_path = if (options.project) |arg| try project.projectArgumentPath(temporary, arg) else blk: {
        const directory = try packages.resolve.findRoot(temporary, io, ".", null);
        break :blk try std.fs.path.join(temporary, &.{ directory, "ss.toml" });
    };
    const root = std.fs.path.dirname(config_path).?;
    if (command == .status) {
        return @import("package_status.zig").run(temporary, io, root, config_path);
    }
    var environment = try environ.createMap(temporary);
    defer environment.deinit();
    try environment.put("GIT_TERMINAL_PROMPT", "0");
    const client = packages.git.Client{ .allocator = temporary, .io = io, .root = root, .environment = &environment };
    var guard = try client.acquire();
    defer guard.close(io);
    const original = try utils.fs.readFileAlloc(io, temporary, config_path);
    var manifest = try packages.manifest.Manifest.parse(temporary, original);
    defer manifest.deinit();
    var old_lock = packages.lock.read(temporary, io, root) catch |err| switch (err) {
        error.MissingPackageLock => if (options.locked) return err else null,
        else => return err,
    };
    defer if (old_lock) |*file| file.deinit();
    if (command == .remove) return remove(temporary, io, config_path, root, original, manifest.data, if (old_lock) |file| file.value else null, options.name.?);
    const previous: packages.lock.Data = if (old_lock) |file| file.value else .{};
    if (options.locked) {
        if (!packages.lock.matches(previous.dependencies, manifest.data.dependencies)) return error.StalePackageLock;
        try packages.fetch.restore(client, previous);
        const current = try utils.fs.readFileAlloc(io, temporary, config_path);
        if (!std.mem.eql(u8, current, original)) return error.PackageManifestChanged;
        try utils.io.print(io, .stdout, "{d} locked package(s) ready\n", .{previous.packages.len});
        return;
    }
    var fetcher = try packages.fetch.Fetcher.init(temporary, client, previous);
    defer fetcher.deinit();
    var next_source: ?[]const u8 = null;
    var next_manifest: ?packages.manifest.Manifest = null;
    defer if (next_manifest) |*edited| edited.deinit();
    if (command == .add) {
        const source = packages.manifest.Source{ .git = options.git.?, .tag = options.tag, .branch = options.branch, .rev = options.rev };
        try packages.manifest.validateSource(source);
        const name = try fetcher.discover(source);
        for (manifest.data.dependencies) |dependency| if (std.mem.eql(u8, dependency.name, name)) return error.DependencyAlreadyExists;
        next_source = try packages.edit.addDeclaration(temporary, original, name, source);
        next_manifest = try packages.manifest.Manifest.parse(temporary, next_source.?);
    }
    const update: packages.fetch.Update = if (command == .update)
        if (options.name) |name| .{ .named = name } else .all
    else
        .none;
    const resolved = try fetcher.fetch(if (next_manifest) |edited| edited.data else manifest.data, update);
    const current = try utils.fs.readFileAlloc(io, temporary, config_path);
    if (!std.mem.eql(u8, current, original)) return error.PackageManifestChanged;
    {
        // Finish or roll back the manifest/lock pair before honoring interruption.
        // Network access and package resolution above remain cancelable.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (next_source) |bytes| try utils.fs.writeFile(io, config_path, bytes);
        packages.lock.write(temporary, io, root, resolved) catch |err| {
            if (next_source != null) try utils.fs.writeFile(io, config_path, original);
            return err;
        };
    }
    for (resolved.packages) |package| {
        if (fetcher.previous_index.packages.contains(package.id)) continue;
        try utils.io.print(io, .stdout, "  {s}@{s} ({s})\n    used by ", .{ package.name, package.commit[0..12], package.git });
        var first = true;
        if (usesPackage(resolved.dependencies, package.id)) {
            try utils.io.writeStdoutAll(io, "project");
            first = false;
        }
        for (resolved.packages) |parent| {
            if (usesPackage(parent.dependencies, package.id)) {
                try utils.io.print(io, .stdout, "{s}{s}", .{ if (first) "" else ", ", parent.name });
                first = false;
            }
        }
        try utils.io.writeStdoutAll(io, "\n");
    }
    try utils.io.print(io, .stdout, "{d} package(s) ready\n", .{resolved.packages.len});
}

fn usesPackage(edges: []const packages.lock.Edge, id: []const u8) bool {
    for (edges) |edge| if (std.mem.eql(u8, edge.package, id)) return true;
    return false;
}

/// Removes the dependency `name` from ss.toml and its edge from ss.lock,
/// with the packages no other dependency needs. Nothing is fetched.
fn remove(
    a: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    root: []const u8,
    original: []const u8,
    declared: packages.manifest.Data,
    previous: ?packages.lock.Data,
    name: []const u8,
) !void {
    for (declared.dependencies) |dependency| {
        if (std.mem.eql(u8, dependency.name, name)) break;
    } else return error.UnknownDependency;
    const edited = try packages.edit.removeDeclaration(a, original, name);
    const next: ?packages.lock.Data = if (previous) |data| try packages.lock.withoutDependency(a, data, name) else null;
    {
        // Finish or roll back the manifest/lock pair before honoring interruption.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try utils.fs.writeFile(io, config_path, edited);
        if (next) |data| packages.lock.write(a, io, root, data) catch |err| {
            try utils.fs.writeFile(io, config_path, original);
            return err;
        };
    }
    try utils.io.print(io, .stdout, "removed {s} from ss.toml\n", .{name});
    const data = next orelse return;
    for (previous.?.packages) |package| {
        if (packages.lock.findPackage(data, package.id) != null) continue;
        try utils.io.print(io, .stdout, "  {s}@{s} ({s}) dropped from ss.lock\n", .{ package.name, package.commit[0..12], package.git });
    }
    try utils.io.print(io, .stdout, "{d} package(s) locked\n", .{data.packages.len});
}

pub fn errorMessage(err: anyerror) ?[]const u8 {
    if (packages.resolve.errorMessage(err)) |message| return message;
    return switch (err) {
        error.InvalidDependencyName => "InvalidDependencyName: use an identifier containing letters, digits and underscores",
        error.InvalidDependencySource => "InvalidDependencySource: specify a Git URL and at most one tag, branch or revision",
        error.DependencyAlreadyExists => "DependencyAlreadyExists: edit its source in ss.toml or use 'ss package update NAME'",
        error.PackageNameMismatch => "PackageNameMismatch: dependency keys must match the target package.name",
        error.TooManyPackages => "TooManyPackages: the dependency graph exceeds 1024 packages",
        error.GitNotFound => "GitNotFound: install Git to fetch packages",
        error.GitCommandFailed => "GitCommandFailed: verify the repository URL, revision and Git credentials",
        error.MissingPackageManifest => "MissingPackageManifest: the repository must contain ss.toml with [package] and an entry file",
        error.InvalidPackageEntry => "InvalidPackageEntry: package.entry must identify an existing .ss file inside the repository",
        error.PackageDependencyCycle => "PackageDependencyCycle: package dependencies must not form a cycle",
        error.PackageSubmodulesUnsupported => "PackageSubmodulesUnsupported: package assets and sources must be stored in the repository itself",
        error.PackageManifestChanged => "PackageManifestChanged: ss.toml changed during fetching; run the command again",
        error.UnknownDependency => "UnknownDependency: no dependency in ss.toml has this name; 'ss package status' lists them",
        error.DependencyNotRemovable => "DependencyNotRemovable: the declaration could not be removed without rewriting other parts of ss.toml; remove it by hand and run 'ss package fetch'",
        else => null,
    };
}
