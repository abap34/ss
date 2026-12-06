//! Module visibility. A module whose specification contains an `internal`
//! path segment belongs to its package: only modules of the same package
//! (the standard library, one `pkg:` package, or the project) may import
//! it. Public modules re-export what a package offers.

const std = @import("std");

/// The package a module belongs to.
pub const Package = union(enum) {
    project,
    standard,
    /// A `pkg:` package, by name.
    package: []const u8,

    pub fn eql(self: Package, other: Package) bool {
        return switch (self) {
            .project => other == .project,
            .standard => other == .standard,
            .package => |name| other == .package and std.mem.eql(u8, name, other.package),
        };
    }
};

/// The package an import specification names, or null for a path relative
/// to the importing module, which stays in the importer's package.
pub fn specPackage(spec: []const u8) ?Package {
    if (std.mem.startsWith(u8, spec, "std:")) return .standard;
    if (std.mem.startsWith(u8, spec, "pkg:")) {
        const rest = spec["pkg:".len..];
        return .{ .package = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len] };
    }
    return null;
}

/// Whether an import specification names an internal module of a package.
pub fn isInternal(spec: []const u8) bool {
    const package = specPackage(spec) orelse return false;
    var rest = switch (package) {
        .standard => spec["std:".len..],
        .package => |name| spec["pkg:".len + name.len ..],
        .project => unreachable,
    };
    if (std.mem.startsWith(u8, rest, "/")) rest = rest[1..];
    var segments = std.mem.splitScalar(u8, rest, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "internal")) return true;
    }
    return false;
}
