//! The native text library (`native.h`): the process font environment and
//! text shaping and measurement. Layout measures text through it, and the
//! renderers shape text with it. It depends on no renderer.
pub const c = @import("text_abi");
