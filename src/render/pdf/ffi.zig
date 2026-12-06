pub const c = @import("pdf_abi");
/// The native text library, which the backend draws the glyph runs of.
pub const text = @import("text_native").c;
pub const native_runtime = @import("native_runtime.zig");
