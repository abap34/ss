//! Static semantics of the built-in operators as one overload table.
//!
//! Parsing lowers each operator use to an intrinsic call named after its
//! `Operator` tag. The checker resolves the use against this table once and
//! records the selected `Implementation`; evaluation, the abstract
//! interpretation of execution and editor queries read that record instead
//! of inspecting operand values or types again.
//!
//! `and` and `or` are short-circuiting: evaluation and the abstract
//! interpretation evaluate the right operand only when the left operand
//! does not decide the result, like the arms of a conditional.
const std = @import("std");
const Type = @import("type.zig").Type;

pub const Operator = enum {
    add,
    sub,
    mul,
    div,
    neg,
    concat,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    not,
    @"and",
    @"or",
    selection_union,
    selection_intersection,

    /// The operator as written in source, for diagnostics.
    pub fn symbol(self: Operator) []const u8 {
        return switch (self) {
            .add => "+",
            .sub, .neg => "-",
            .mul => "*",
            .div => "/",
            .concat => "++",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .not => "not",
            .@"and" => "and",
            .@"or" => "or",
            .selection_union => "|",
            .selection_intersection => "&",
        };
    }
};

/// The operation that implements one overload. Each tag fixes the operand
/// representation and result, so evaluation never re-decides it.
pub const Implementation = enum {
    number_add,
    number_sub,
    number_mul,
    number_div,
    number_neg,
    /// `==` and `!=` on equatable values: numbers, strings, booleans, cases
    /// of one enum, and the identities of pages, documents and placements.
    /// `none` equals only `none`.
    equal,
    not_equal,
    /// Colors are equal when they denote the same color, whatever their spelling.
    color_equal,
    color_not_equal,
    number_lt,
    number_le,
    number_gt,
    number_ge,
    boolean_not,
    /// Short-circuiting conjunction and disjunction.
    boolean_and,
    boolean_or,
    string_concat,
    /// `Anchor + Number`, `Number + Anchor` and `Anchor - Number` move a position.
    anchor_add_number,
    number_add_anchor,
    anchor_sub_number,
    /// Extents shift and scale by numbers.
    dimension_add_number,
    number_add_dimension,
    dimension_sub_number,
    dimension_mul_number,
    number_mul_dimension,
    dimension_div_number,
    /// `Anchor == Anchor` relates two positions on one axis.
    position_relation,
    /// `Dimension == Dimension | Number` relates an extent.
    extent_relation,
    selection_union,
    selection_intersection,
    selection_difference,
};

/// A pattern over one operand type.
pub const Operand = enum {
    number,
    string,
    boolean,
    anchor,
    dimension,
    /// A Selection of pages or placements; both operands of a selection
    /// overload must select the same element type.
    selection,
    /// A color, an optional color or `none`. Both operands of an equality
    /// overload must be compared at one type; see `comparedType`.
    color,
    /// Any other equatable value, an optional of one or `none`.
    equatable,

    fn matches(self: Operand, ty: Type) bool {
        return switch (self) {
            .number => ty.kind == .number,
            .string => ty.kind == .string,
            .boolean => ty.kind == .boolean,
            .anchor => ty.kind == .anchor,
            .dimension => ty.kind == .dimension,
            .selection => ty.kind == .selection,
            .color, .equatable => if (presentType(ty)) |present| equatable(present) else true,
        };
    }

    /// The type an operand must have, for diagnostics.
    pub fn expected(self: Operand) Type {
        return switch (self) {
            .number => Type.number,
            .string => Type.string,
            .boolean => Type.boolean,
            .anchor => Type.anchor,
            .dimension => Type.dimension,
            .selection => Type.selection(.any),
            .color => Type.color,
            .equatable => Type.any,
        };
    }
};

/// The type a value of `ty` has when it is present: the child of an
/// optional, or null for `none`.
fn presentType(ty: Type) ?Type {
    return switch (ty.kind) {
        .none => null,
        .optional => if (ty.optional_child) |child| child.* else null,
        else => ty,
    };
}

/// Types whose values `==` and `!=` compare. Records, groups, selections,
/// functions, paths and constraints are not comparable.
fn equatable(ty: Type) bool {
    return switch (ty.kind) {
        .number, .string, .color, .boolean, .enum_type, .page, .document, .placed => true,
        else => false,
    };
}

/// The type two operands of `==` or `!=` are compared at: their common
/// type once optionality is removed. `none` compares with every equatable
/// type, and with itself at the type None.
pub fn comparedType(left: Type, right: Type) ?Type {
    const left_present = presentType(left);
    const right_present = presentType(right);
    const present = left_present orelse right_present orelse return Type.none;
    if (!equatable(present)) return null;
    if (left_present != null and right_present != null and !Type.eql(left_present.?, right_present.?)) return null;
    return present;
}

/// Why two operand types cannot be compared with `==` or `!=`.
pub fn incomparableReason(left: Type, right: Type) []const u8 {
    for ([_]Type{ left, right }) |ty| {
        const present = presentType(ty) orelse continue;
        if (equatable(present)) continue;
        return switch (present.kind) {
            .record, .group => "records are not comparable; compare their fields instead",
            .selection => "selections are not comparable; compare their members or counts instead",
            .function => "functions are not comparable",
            .path => "paths are not comparable",
            .anchor, .dimension => "an optional anchor or dimension does not form a constraint; relate present anchors and dimensions with '=='",
            else => "values of this type are not comparable",
        };
    }
    return "both operands must have the same type, apart from optionality";
}

pub const Result = union(enum) {
    type: Type,
    /// The result has the type of the left operand.
    left_operand,
};

pub const Overload = struct {
    operator: Operator,
    operands: []const Operand,
    result: Result,
    implementation: Implementation,
};

/// Operand combinations that are rejected with a specific explanation.
pub const Rejection = struct {
    operator: Operator,
    operands: []const Operand,
    message: []const u8,
};

fn arith(operator: Operator, left: Operand, right: Operand, result: Type, implementation: Implementation) Overload {
    return .{ .operator = operator, .operands = &.{ left, right }, .result = .{ .type = result }, .implementation = implementation };
}

fn compare(operator: Operator, implementation: Implementation) Overload {
    return arith(operator, .number, .number, Type.boolean, implementation);
}

fn equality(operator: Operator, operand: Operand, implementation: Implementation) Overload {
    return arith(operator, operand, operand, Type.boolean, implementation);
}

fn selectionOp(operator: Operator, implementation: Implementation) Overload {
    return .{ .operator = operator, .operands = &.{ .selection, .selection }, .result = .left_operand, .implementation = implementation };
}

/// The first overload of each operator is its primary overload: an operand
/// that matches no overload is reported against it.
const overloads = [_]Overload{
    arith(.add, .number, .number, Type.number, .number_add),
    arith(.add, .anchor, .number, Type.anchor, .anchor_add_number),
    arith(.add, .number, .anchor, Type.anchor, .number_add_anchor),
    arith(.add, .dimension, .number, Type.dimension, .dimension_add_number),
    arith(.add, .number, .dimension, Type.dimension, .number_add_dimension),
    arith(.sub, .number, .number, Type.number, .number_sub),
    arith(.sub, .anchor, .number, Type.anchor, .anchor_sub_number),
    arith(.sub, .dimension, .number, Type.dimension, .dimension_sub_number),
    selectionOp(.sub, .selection_difference),
    arith(.mul, .number, .number, Type.number, .number_mul),
    arith(.mul, .dimension, .number, Type.dimension, .dimension_mul_number),
    arith(.mul, .number, .dimension, Type.dimension, .number_mul_dimension),
    arith(.div, .number, .number, Type.number, .number_div),
    arith(.div, .dimension, .number, Type.dimension, .dimension_div_number),
    .{ .operator = .neg, .operands = &.{.number}, .result = .{ .type = Type.number }, .implementation = .number_neg },
    arith(.concat, .string, .string, Type.string, .string_concat),
    equality(.eq, .equatable, .equal),
    equality(.eq, .color, .color_equal),
    arith(.eq, .anchor, .anchor, Type.constraints, .position_relation),
    arith(.eq, .dimension, .dimension, Type.constraints, .extent_relation),
    arith(.eq, .dimension, .number, Type.constraints, .extent_relation),
    equality(.ne, .equatable, .not_equal),
    equality(.ne, .color, .color_not_equal),
    compare(.lt, .number_lt),
    compare(.le, .number_le),
    compare(.gt, .number_gt),
    compare(.ge, .number_ge),
    .{ .operator = .not, .operands = &.{.boolean}, .result = .{ .type = Type.boolean }, .implementation = .boolean_not },
    arith(.@"and", .boolean, .boolean, Type.boolean, .boolean_and),
    arith(.@"or", .boolean, .boolean, Type.boolean, .boolean_or),
    selectionOp(.selection_union, .selection_union),
    selectionOp(.selection_intersection, .selection_intersection),
};

const position_dimension = "a position cannot equal a dimension; relate anchors to anchors and dimensions to dimensions or numbers";
const constrained_left = "the constrained anchor or dimension must be the left operand of '=='";

const not_a_constraint = "'!=' does not form a constraint; relate positions and extents with '=='";

const rejections = [_]Rejection{
    .{ .operator = .ne, .operands = &.{ .anchor, .anchor }, .message = not_a_constraint },
    .{ .operator = .ne, .operands = &.{ .dimension, .dimension }, .message = not_a_constraint },
    .{ .operator = .ne, .operands = &.{ .dimension, .number }, .message = not_a_constraint },
    .{ .operator = .eq, .operands = &.{ .anchor, .dimension }, .message = position_dimension },
    .{ .operator = .eq, .operands = &.{ .dimension, .anchor }, .message = "a dimension cannot equal a position; relate anchors to anchors and dimensions to dimensions or numbers" },
    .{ .operator = .eq, .operands = &.{ .anchor, .number }, .message = "an anchor is a position, not a number; relate it to another anchor, for example 'b.left + 10'" },
    .{ .operator = .eq, .operands = &.{ .number, .anchor }, .message = constrained_left },
    .{ .operator = .eq, .operands = &.{ .number, .dimension }, .message = constrained_left },
};

comptime {
    @setEvalBranchQuota(20000);
    for (std.meta.tags(Operator)) |operator| {
        const first = for (overloads) |overload| {
            if (overload.operator == operator) break overload;
        } else @compileError("operator without overloads: " ++ @tagName(operator));
        for (overloads) |overload| {
            if (overload.operator == operator and overload.operands.len != first.operands.len)
                @compileError("overloads of one operator must share an arity: " ++ @tagName(operator));
        }
    }
}

pub fn lookup(name: []const u8) ?Operator {
    return std.meta.stringToEnum(Operator, name);
}

pub fn arity(operator: Operator) usize {
    return primary(operator).operands.len;
}

/// The overload against which operands are explained when none matches.
pub fn primary(operator: Operator) Overload {
    for (overloads) |overload| if (overload.operator == operator) return overload;
    unreachable;
}

pub fn overloadsOf(operator: Operator, buffer: []Overload) []const Overload {
    var count: usize = 0;
    for (overloads) |overload| {
        if (overload.operator != operator) continue;
        buffer[count] = overload;
        count += 1;
    }
    return buffer[0..count];
}

/// The result type shared by every overload of an operator, if any.
pub fn uniformResult(operator: Operator) ?Type {
    var result: ?Type = null;
    for (overloads) |overload| {
        if (overload.operator != operator) continue;
        const ty = switch (overload.result) {
            .type => |ty| ty,
            .left_operand => return null,
        };
        if (result) |known| {
            if (!Type.eql(known, ty)) return null;
        } else result = ty;
    }
    return result;
}

pub const Resolution = union(enum) {
    overload: Overload,
    rejected: []const u8,
    /// Selection operands whose element types differ or are not pages or placements.
    mismatched_elements,
    none,
};

/// Selects the overload for fully typed operands.
pub fn resolve(operator: Operator, operands: []const Type) Resolution {
    for (rejections) |rejection| {
        if (rejection.operator == operator and matchesAll(rejection.operands, operands)) return .{ .rejected = rejection.message };
    }
    for (overloads) |overload| {
        if (overload.operator != operator or !matchesAll(overload.operands, operands)) continue;
        if (overload.operands[0] == .selection and selectionElement(operands[0], operands[1]) == null) return .mismatched_elements;
        if (overload.operands[0] == .color or overload.operands[0] == .equatable) {
            const compared = comparedType(operands[0], operands[1]) orelse continue;
            if ((compared.kind == .color) != (overload.operands[0] == .color)) continue;
        }
        return .{ .overload = overload };
    }
    return .none;
}

fn matchesAll(patterns: []const Operand, operands: []const Type) bool {
    if (patterns.len != operands.len) return false;
    for (patterns, operands) |pattern, ty| if (!pattern.matches(ty)) return false;
    return true;
}

/// The common element type of two selection operands: pages or equal
/// placement types.
pub fn selectionElement(left: Type, right: Type) ?Type {
    const left_item = left.selectionItem();
    const right_item = right.selectionItem();
    if ((left_item.kind != .placed and left_item.kind != .page) or !Type.eql(left_item, right_item)) return null;
    return left_item;
}

/// Whether the right operand is evaluated only when the left operand does
/// not decide the result.
pub fn shortCircuits(implementation: Implementation) bool {
    return implementation == .boolean_and or implementation == .boolean_or;
}

/// The result type of a resolved overload. The returned type borrows the
/// table or the left operand.
pub fn resultType(overload: Overload, operands: []const Type) Type {
    return switch (overload.result) {
        .type => |ty| ty,
        .left_operand => operands[0],
    };
}

/// The operand type every overload expects at `index`, if they agree.
pub fn operandExpectation(operator: Operator, index: usize) ?Type {
    var expected: ?Operand = null;
    for (overloads) |overload| {
        if (overload.operator != operator or index >= overload.operands.len) continue;
        if (expected) |known| {
            if (known != overload.operands[index]) return null;
        } else expected = overload.operands[index];
    }
    return (expected orelse return null).expected();
}
