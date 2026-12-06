const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const analysis_env = @import("env.zig");
const syntax_hole = @import("../syntax/hole.zig");

const Type = ast.Type;
pub const HoleType = syntax_hole.HoleType;

// Optional facts use null only for unknown. An unreached return uses ?TypeInfo.
pub const TypeInfo = struct {
    binding_id: ?u32 = null,
    ty: Type = Type.any,
    hole: ?HoleType = null,
    failed: bool = false,

    // Failed inference has already emitted its diagnostic; its fallback type
    // must not participate in subsequent checks or user-facing type labels.
    pub fn requireValid(self: TypeInfo) error{AlreadyDiagnosed}!void {
        if (self.failed) return error.AlreadyDiagnosed;
    }
};

pub const TypeEnv = analysis_env.ValueEnv(TypeInfo);

pub fn ensureTypeArgumentCount(state: ?*core.DocumentState, expected: usize, actual: usize, origin: core.SourceOrigin) !void {
    if (expected == actual) return;
    if (state) |document| {
        try document.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{
                .code = "InvalidTypeArity",
                .message = try std.fmt.allocPrint(document.allocator, "expected {d} type arguments, got {d}", .{ expected, actual }),
            },
        });
    }
    return error.InvalidTypeArity;
}

/// `Patch<T>` is well formed only when T is a record type. A type parameter
/// is checked again when an instance substitutes it.
pub fn ensurePatchTarget(state: ?*core.DocumentState, target: Type, origin: core.SourceOrigin) !void {
    switch (target.kind) {
        .record, .parameter, .hole => return,
        else => {},
    }
    if (state) |document| {
        const label = try target.formatAlloc(document.allocator);
        defer document.allocator.free(label);
        try document.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{
                .code = "InvalidPatchType",
                .message = try std.fmt.allocPrint(document.allocator, "Patch<T> requires a record type T, got {s}", .{label}),
            },
        });
    }
    return error.InvalidType;
}

pub fn infoFromType(ty: Type) TypeInfo {
    if (holeIdFromType(ty)) |hole_id| return infoFromHole(hole_id);
    return .{
        .ty = ty,
    };
}

pub fn infoFromHole(hole_id: ast.HoleId) TypeInfo {
    return .{
        // The hole field carries HoleType semantics. Keep ty difficult to accept if a path overlooks the hole.
        .ty = Type.none,
        .hole = .{ .hole_id = hole_id },
    };
}

pub fn typeLabelAlloc(allocator: std.mem.Allocator, ty: Type) ![]const u8 {
    return ty.formatAlloc(allocator);
}

pub fn typeInfoLabelAlloc(allocator: std.mem.Allocator, info: TypeInfo) ![]const u8 {
    try info.requireValid();
    if (info.hole != null or info.ty.kind == .hole) return allocator.dupe(u8, "HoleType");
    return typeLabelAlloc(allocator, info.ty);
}

// The annotation and actual value constrain the same value, unlike a control-flow join.
pub fn refineTypeInfo(annotation: TypeInfo, actual: TypeInfo) TypeInfo {
    if (annotation.hole != null) return annotation;
    if (actual.hole != null) return actual;
    var result = actual;
    result.ty = annotation.ty;
    return result;
}

pub fn checkedAnnotation(
    allocator: std.mem.Allocator,
    state: ?*core.DocumentState,
    inferred: TypeInfo,
    annotation: ?Type,
    origin: core.SourceOrigin,
) !TypeInfo {
    const expected = annotation orelse return inferred;
    try ensureType(state, allocator, inferred, expected, origin);
    return refineTypeInfo(infoFromType(expected), inferred);
}

/// Settings properties are read from and written to documents, pages and
/// scopes, which are either.
pub fn isPropertyTarget(info: TypeInfo) bool {
    return switch (info.ty.kind) {
        .document, .page, .scope => true,
        else => false,
    };
}

pub const Assignability = union(enum) {
    assignable,
    blocked_by_hole: ast.HoleId,
    mismatch,
};

pub fn assignability(actual: TypeInfo, expected: Type) Assignability {
    if (actual.hole) |hole| return .{ .blocked_by_hole = hole.hole_id };
    if (holeIdFromType(actual.ty)) |hole_id| return .{ .blocked_by_hole = hole_id };
    if (holeIdFromType(expected)) |hole_id| return .{ .blocked_by_hole = hole_id };
    return if (Type.accepts(expected, actual.ty)) .assignable else .mismatch;
}

pub fn holeIdFromType(ty: Type) ?ast.HoleId {
    if (ty.kind == .hole) return ty.hole_id;
    for (ty.arguments) |argument| if (holeIdFromType(argument)) |id| return id;
    if (ty.optional_child) |child| if (holeIdFromType(child.*)) |id| return id;
    for (ty.fn_params) |param| if (holeIdFromType(param)) |id| return id;
    if (ty.fn_result) |result| if (holeIdFromType(result.*)) |id| return id;
    return null;
}

pub fn ensureType(
    state: ?*core.DocumentState,
    allocator: std.mem.Allocator,
    actual: TypeInfo,
    expected: Type,
    origin: core.SourceOrigin,
) !void {
    try actual.requireValid();
    switch (assignability(actual, expected)) {
        .assignable, .blocked_by_hole => return,
        .mismatch => {},
    }
    if (state) |sink| {
        const actual_label = try typeInfoLabelAlloc(allocator, actual);
        defer allocator.free(actual_label);
        const expected_label = try typeLabelAlloc(allocator, expected);
        defer allocator.free(expected_label);
        const message = try std.fmt.allocPrint(sink.allocator, "expected {s}, got {s}", .{ expected_label, actual_label });
        try sink.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{ .code = "TypeMismatch", .message = message },
        });
    }
    return error.InvalidType;
}

pub fn ensurePlaced(
    state: ?*core.DocumentState,
    allocator: std.mem.Allocator,
    actual: TypeInfo,
    origin: core.SourceOrigin,
) !void {
    try actual.requireValid();
    if (actual.hole != null or holeIdFromType(actual.ty) != null or actual.ty.placedInput() != null) return;
    if (state) |sink| {
        const label = try typeInfoLabelAlloc(allocator, actual);
        defer allocator.free(label);
        try sink.addValidationDiagnostic(.@"error", null, null, origin, .{
            .user_report = .{
                .code = "TypeMismatch",
                .message = try std.fmt.allocPrint(sink.allocator, "expected Placed<T>, got {s}", .{label}),
            },
        });
    }
    return error.InvalidType;
}

// Stored properties must have a function-free value type. Placement and
// page references do not embed the properties of their referents.
pub fn isPropertyStorable(allocator: std.mem.Allocator, sema: *const @import("../language/env.zig").SemanticEnv, ty: Type) !bool {
    var pending = std.ArrayList(Type).empty;
    defer pending.deinit(allocator);
    var visited = std.ArrayList(core.NominalId).empty;
    defer visited.deinit(allocator);
    try pending.append(allocator, ty);
    while (pending.pop()) |current| {
        switch (current.kind) {
            .function, .any => return false,
            .optional => if (current.optional_child) |child| {
                try pending.append(allocator, child.*);
            },
            .patch => for (current.arguments) |argument| try pending.append(allocator, argument),
            .record => {
                const id = current.nominalId() orelse return false;
                var seen = false;
                for (visited.items) |previous| if (previous.eql(id)) {
                    seen = true;
                    break;
                };
                if (seen) continue;
                try visited.append(allocator, id);
                const record = sema.record(id.module_id, id.name) orelse return false;
                for (record.decl.fields.items) |field| try pending.append(allocator, field.value_type);
            },
            else => {},
        }
    }
    return true;
}
