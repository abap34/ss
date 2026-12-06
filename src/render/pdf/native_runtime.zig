//! The native libraries ss links for text shaping, drawing, image decoding
//! and PDF assembly, with the versions loaded at run time. This is the one
//! list: every cache whose entries depend on native library behaviour hashes
//! it through `hash` or `digest`, and `ss --version` prints it.
const std = @import("std");
const c = @import("pdf_abi");
const text = @import("text_native").c;

pub const Library = enum {
    cairo,
    pango,
    harfbuzz,
    fontconfig,
    freetype,
    librsvg,
    gdk_pixbuf,
    qpdf,

    pub fn displayName(self: Library) []const u8 {
        return switch (self) {
            .cairo => "Cairo",
            .pango => "Pango",
            .harfbuzz => "HarfBuzz",
            .fontconfig => "Fontconfig",
            .freetype => "FreeType",
            .librsvg => "librsvg",
            .gdk_pixbuf => "GdkPixbuf",
            .qpdf => "qpdf",
        };
    }
};

pub const libraries = std.enums.values(Library);

/// The version string the loaded library reports; empty when it reports none.
pub fn version(library: Library) []const u8 {
    const pointer: [*c]const u8 = switch (library) {
        .cairo => c.ss_pdf_cairo_version_string(),
        .pango => text.ss_text_pango_version_string(),
        .harfbuzz => text.ss_text_harfbuzz_version_string(),
        .fontconfig => text.ss_text_fontconfig_version_string(),
        .freetype => text.ss_text_freetype_version_string(),
        .librsvg => c.ss_pdf_librsvg_version_string(),
        .gdk_pixbuf => c.ss_pdf_gdk_pixbuf_version_string(),
        .qpdf => c.ss_qpdf_version_string(),
    };
    if (pointer == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(pointer)));
}

/// Feeds every library name and version, length-prefixed, to `hasher`, which
/// needs an `update([]const u8)` method.
pub fn hash(hasher: anytype) void {
    hashString(hasher, "ss-native-runtime-v1");
    for (libraries) |library| {
        hashString(hasher, @tagName(library));
        hashString(hasher, version(library));
    }
}

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn digest() Digest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hash(&hasher);
    return hasher.finalResult();
}

fn hashString(hasher: anytype, value: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, value.len, .little);
    hasher.update(&length);
    hasher.update(value);
}
