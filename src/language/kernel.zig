//! The kernel namespace `std:internal/kernel`.
//!
//! Its exports are the primitive operations of the registry; it declares
//! nothing in ss source. Programs reach a primitive only through a module
//! that exports it: the public modules re-export each primitive under its
//! kernel name with `import std:internal/kernel using { … }`, and the prelude
//! selects the common ones. Elaborated syntax reaches primitives
//! intrinsically instead (see `registry.lookupSyntaxCall`).
//!
//! The module's source text is generated from the registry so that editors
//! can show and navigate to each primitive's contract.

const std = @import("std");
const registry = @import("registry.zig");
const signature = @import("signature.zig");

pub const module_spec = "std:internal/kernel";

/// Whether a loaded module is the kernel module. Only the embedded standard
/// library provides it.
pub fn isKernelModule(kind: anytype, spec: []const u8) bool {
    return kind == .library and std.mem.eql(u8, spec, module_spec);
}

/// The public module that re-exports a primitive, or null when the prelude
/// re-exports it directly. `place_on!` stays internal: std:layout wraps it
/// as `place!`.
pub fn facade(op: registry.PrimitiveCall) ?[]const u8 {
    return switch (op) {
        .current_page, .current_document, .current_scope, .new_page, .report_error, .report_warning => "std:document",
        .select, .selection, .previous_page, .pages, .foreach, .filter, .foreach_indexed, .fold, .join, .first, .page_index, .page_count, .is_empty, .count => "std:query",
        .to_string, .replace, .contains, .before, .after => "std:string",
        .read_text, .asset_path => "std:assets",
        .group, .enclose, .place_on, .constraints => "std:layout",
        .path => "std:graphics",
        .min, .max, .draw_when => null,
    };
}

/// Whether a primitive is public under its kernel name.
pub fn isPublic(op: registry.PrimitiveCall) bool {
    return op != .place_on;
}

/// The marker that precedes each primitive's signature in the generated
/// source; editors navigate to the name that follows it.
pub const declaration_marker = ";; fn ";

/// The generated source text of the kernel module.
pub fn writeSource(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator,
        \\;; std:internal/kernel: the primitive operations of the ss kernel.
        \\;;
        \\;; Generated from src/language/registry.zig by `zig build kernel-source`;
        \\;; do not edit. The module declares nothing in ss source: its exports are
        \\;; the primitives below. Programs use them through the prelude and the
        \\;; public modules named for each one; only the standard library imports
        \\;; this module.
        \\
    );
    for (registry.primitiveDescriptors()) |descriptor| {
        const text = try signature.formatPrimitiveSignature(allocator, descriptor);
        defer allocator.free(text);
        try out.print(allocator, "\n{s}{s}\n;;   {s}.\n", .{ declaration_marker, text, descriptor.summary });
        if (!isPublic(descriptor.op)) {
            try out.print(allocator, ";;   Internal: {s} wraps it as place!.\n", .{facade(descriptor.op).?});
        } else if (facade(descriptor.op)) |spec| {
            try out.print(allocator, ";;   Public in {s}.\n", .{spec});
        } else {
            try out.appendSlice(allocator, ";;   Public in the prelude.\n");
        }
    }
}

/// The span of a primitive's name in the generated source.
pub fn declarationSpan(source: []const u8, name: []const u8) ?struct { start: usize, end: usize } {
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, declaration_marker)) |marker| {
        const start = marker + declaration_marker.len;
        const end = start + name.len;
        if (end < source.len and std.mem.eql(u8, source[start..end], name) and (source[end] == '(' or source[end] == '<')) return .{ .start = start, .end = end };
        offset = start;
    }
    return null;
}
