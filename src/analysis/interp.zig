//! The abstract interpretation of execution: one value domain and one
//! fixed point over declarations, displays and the execution graph's roots.
//! It yields the call candidates termination checks need, each function's
//! placement effects, the current-page capability, and the resources each
//! execution unit reads and writes.
pub const domain = @import("interp/domain.zig");
pub const access = @import("interp/access.zig");
pub const interpreter = @import("interp/interpreter.zig");
pub const fixpoint = @import("interp/fixpoint.zig");

pub const AccessSummary = access.AccessSummary;
pub const Resource = access.Resource;
pub const Block = fixpoint.Block;
pub const checkDeclarations = fixpoint.checkDeclarations;
pub const analyzeRoots = fixpoint.analyzeRoots;
