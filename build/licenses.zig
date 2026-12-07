//! The license files installed with ss under `share/licenses/ss`: ss's own
//! LICENSE and NOTICE, and the license of each third-party component that
//! NOTICE lists, at its repository path without `third_party/`.
//! tests/build/licenses/spec.mjs checks this tree against NOTICE.
const std = @import("std");
const TreeSitterManifest = @import("tree_sitter_manifest.zig").TreeSitterManifest;

pub const install_subdir = "share/licenses/ss";

const files = [_][]const u8{
    "LICENSE",
    "NOTICE",
    "third_party/fontawesome-free/LICENSE.txt",
    "third_party/md4c/LICENSE.md",
    "third_party/pdfjs/LICENSE",
    "third_party/tomlc17/LICENSE",
    "third_party/tree-sitter-languages/runtime/LICENSE",
};

/// The directory to install as `install_subdir`.
pub fn tree(b: *std.Build, languages: []const TreeSitterManifest.Language) std.Build.LazyPath {
    const write = b.addWriteFiles();
    for (files) |path| add(b, write, path);
    for (languages) |language| add(b, write, b.fmt("third_party/tree-sitter-languages/{s}/LICENSE", .{language.name}));
    return write.getDirectory();
}

fn add(b: *std.Build, write: *std.Build.Step.WriteFile, path: []const u8) void {
    const installed = if (std.mem.startsWith(u8, path, "third_party/")) path["third_party/".len..] else path;
    _ = write.addCopyFile(b.path(path), installed);
}
