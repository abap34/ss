//! Resource limits shared by evaluation and the abstract interpreters.
//! They bound implementation resources; none is a termination proof.

/// Active function calls nested inside one execution unit. The evaluator's
/// call stack and the call and dependency analyses use the same bound, so
/// analysis covers every activation chain that evaluation can enter.
pub const max_call_depth: u32 = 128;

/// Rounds of an abstract fixpoint, such as a fold accumulator or binding
/// propagation, before analysis reports that it cannot converge.
pub const max_fixpoint_rounds: usize = 128;

/// Nesting of abstract values (records, captures, imported inputs).
pub const max_value_depth: usize = 128;
