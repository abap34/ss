//! Where the standard library's sources live on disk. Execution always uses
//! the sources embedded in the binary; the files here let editors show them
//! and let a file opened from one of these roots load as its `std:` module.
const std = @import("std");
const stdlib_build = @import("stdlib_build");
const stdlib_assets = @import("stdlib_assets");
const utils = @import("utils");

const extension = ".ss";

/// The directories that hold standard-library sources.
pub const Roots = struct {
    /// The checkout this binary was built from (development builds).
    checkout: ?[]const u8 = null,
    /// `<prefix>/share/ss/stdlib` beside an installed binary.
    installed: ?[]const u8 = null,
    /// `<user cache>/stdlib/<version>-<hash>`: read-only copies of the
    /// embedded sources, written on demand.
    cache: ?[]const u8 = null,

    pub fn deinit(self: Roots, allocator: std.mem.Allocator) void {
        if (self.installed) |path| allocator.free(path);
        if (self.cache) |path| allocator.free(path);
    }

    fn list(self: Roots) [3]?[]const u8 {
        return .{ self.checkout, self.installed, self.cache };
    }
};

/// The roots this binary is configured with. A root that cannot be located
/// (no user cache directory, no executable path) is left out.
pub fn configuredRoots(allocator: std.mem.Allocator, io: std.Io) !Roots {
    var roots = Roots{ .checkout = if (stdlib_build.source_dir.len != 0) stdlib_build.source_dir else null };
    errdefer roots.deinit(allocator);
    roots.installed = try installedRoot(io, allocator);
    const cache_root = utils.user_cache.root(allocator) catch |err| switch (err) {
        error.UserCacheUnavailable => return roots,
        else => return err,
    };
    defer allocator.free(cache_root);
    roots.cache = try cacheDirIn(allocator, cache_root);
    return roots;
}

/// The directory of this binary's embedded sources under `cache_root`:
/// `stdlib/<version>-<hash>`, where the hash covers every embedded module,
/// so builds with different sources never share copies.
pub fn cacheDirIn(allocator: std.mem.Allocator, cache_root: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ stdlib_build.version, embeddedSourcesHash() });
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ cache_root, "stdlib", name });
}

/// The first eight bytes of the SHA-256 of every embedded module, in hex.
/// The sources are fixed in the binary, so the hash is computed once rather
/// than on every analysis or definition request.
fn embeddedSourcesHash() *const [16]u8 {
    const Once = struct {
        var mutex: std.atomic.Mutex = .unlocked;
        var hex: ?[16]u8 = null;
    };
    while (!Once.mutex.tryLock()) std.atomic.spinLoopHint();
    defer Once.mutex.unlock();
    if (Once.hex == null) {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        for (stdlib_assets.modules) |module| {
            hasher.update(module.spec);
            hasher.update(&.{0});
            hasher.update(module.source);
            hasher.update(&.{0});
        }
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        Once.hex = std.fmt.bytesToHex(digest[0..8], .lower);
    }
    return &Once.hex.?;
}

/// A file on disk with the source of the `std:` module `spec`, for editors
/// to navigate to. A checked-out or installed file counts only when it is
/// byte-identical to the embedded source; otherwise the embedded source is
/// written read-only under the cache root. Null when `spec` names no
/// embedded module or no file can be provided.
pub fn modulePath(io: std.Io, allocator: std.mem.Allocator, spec: []const u8) !?[]u8 {
    const roots = try configuredRoots(allocator, io);
    defer roots.deinit(allocator);
    return modulePathIn(io, allocator, spec, roots);
}

pub fn modulePathIn(io: std.Io, allocator: std.mem.Allocator, spec: []const u8, roots: Roots) !?[]u8 {
    const module = embeddedModule(spec) orelse return null;
    const relative = try relativePath(allocator, spec);
    defer allocator.free(relative);
    for ([_]?[]const u8{ roots.checkout, roots.installed }) |candidate| {
        const root = candidate orelse continue;
        const path = try std.fs.path.join(allocator, &.{ root, relative });
        if (try hasContents(io, allocator, path, module.source)) return path;
        allocator.free(path);
    }
    const root = roots.cache orelse return null;
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    errdefer allocator.free(path);
    if (!try hasContents(io, allocator, path, module.source)) {
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try utils.fs.writeFileWithPermissions(io, path, module.source, std.Io.File.Permissions.default_file.setReadOnly(true));
    }
    return path;
}

/// The `std:` specification of the file at `path` when it lies inside a
/// configured root: `<root>/internal/style.ss` is `std:internal/style`.
/// A file there that is not one of the embedded modules names no module
/// `std:` can import, and stays a project file.
pub fn moduleSpec(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const roots = try configuredRoots(allocator, io);
    defer roots.deinit(allocator);
    return moduleSpecIn(allocator, io, path, roots);
}

pub fn moduleSpecIn(allocator: std.mem.Allocator, io: std.Io, path: []const u8, roots: Roots) !?[]u8 {
    if (!std.mem.endsWith(u8, path, extension)) return null;
    const file = try utils.user_cache.canonicalPath(allocator, io, path);
    defer allocator.free(file);
    for (roots.list()) |candidate| {
        const root = try utils.user_cache.canonicalPath(allocator, io, candidate orelse continue);
        defer allocator.free(root);
        if (file.len <= root.len + extension.len + 1 or !std.mem.startsWith(u8, file, root) or !std.fs.path.isSep(file[root.len])) continue;
        const module = file[root.len + 1 .. file.len - extension.len];
        const spec = try std.fmt.allocPrint(allocator, "std:{s}", .{module});
        std.mem.replaceScalar(u8, spec, std.fs.path.sep, '/');
        if (embeddedModule(spec) != null) return spec;
        allocator.free(spec);
        return null;
    }
    return null;
}

fn embeddedModule(spec: []const u8) ?stdlib_assets.Module {
    for (stdlib_assets.modules) |module| {
        if (std.mem.eql(u8, module.spec, spec)) return module;
    }
    return null;
}

/// `internal/style.ss` for `std:internal/style`, with native separators.
fn relativePath(allocator: std.mem.Allocator, spec: []const u8) ![]u8 {
    const relative = try std.fmt.allocPrint(allocator, "{s}" ++ extension, .{spec["std:".len..]});
    std.mem.replaceScalar(u8, relative, '/', std.fs.path.sep);
    return relative;
}

fn hasContents(io: std.Io, allocator: std.mem.Allocator, path: []const u8, expected: []const u8) !bool {
    const bytes = utils.fs.readFileAllocLimited(io, allocator, path, .limited(expected.len + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.StreamTooLong, error.AccessDenied => return false,
        else => return err,
    };
    defer allocator.free(bytes);
    return std.mem.eql(u8, bytes, expected);
}

/// An installed binary lives in `<prefix>/bin`, with the standard library at
/// `<prefix>/<installed_subdir>`.
fn installedRoot(io: std.Io, allocator: std.mem.Allocator) !?[]u8 {
    const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch return null;
    defer allocator.free(exe_dir);
    const prefix = std.fs.path.dirname(exe_dir) orelse return null;
    return try std.fs.path.join(allocator, &.{ prefix, stdlib_build.installed_subdir });
}
