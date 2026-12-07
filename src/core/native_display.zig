const std = @import("std");
const ast = @import("ast");
const model = @import("model");
const markdown = @import("markdown.zig");
const source_utils = @import("utils").source;
const fontawesome = @import("fontawesome.zig");

pub const Kind = model.NativeDisplayKind;
pub const Target = union(enum) {
    function: model.FunctionKey,
    // A native input can define display(self) -> Self to finalize its render
    // value in page context. It remains a leaf with the original identity.
    native: struct { kind: Kind, resolve: ?model.FunctionKey = null },
    group,
};

pub const Step = struct {
    input: ast.Type,
    target: Target,
    parent: ?usize,
    path: []const usize,
    children: std.ArrayList(usize) = .empty,
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,

    pub fn deinit(self: *Plan) void {
        for (self.steps.items) |*step| {
            step.input.deinit(self.allocator);
            self.allocator.free(step.path);
            step.children.deinit(self.allocator);
        }
        self.steps.deinit(self.allocator);
    }

    /// Parents precede children, but siblings need not be adjacent. Publish the
    /// step and its parent edge together after all allocation has succeeded.
    pub fn append(self: *Plan, input: ast.Type, target: Target, parent: ?usize) !usize {
        if (parent) |index| {
            if (index >= self.steps.items.len) return error.InvalidDisplayPlan;
        } else if (self.steps.items.len != 0) return error.InvalidDisplayPlan;
        var owned = try input.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        const path = try self.allocator.alloc(usize, if (parent) |owner| self.steps.items[owner].path.len + 1 else 0);
        errdefer self.allocator.free(path);
        if (parent) |owner| {
            @memcpy(path[0 .. path.len - 1], self.steps.items[owner].path);
            path[path.len - 1] = self.steps.items[owner].children.items.len;
        }
        try self.steps.ensureUnusedCapacity(self.allocator, 1);
        if (parent) |index| try self.steps.items[index].children.ensureUnusedCapacity(self.allocator, 1);
        const index = self.steps.items.len;
        self.steps.appendAssumeCapacity(.{
            .input = owned,
            .target = target,
            .parent = parent,
            .path = path,
        });
        if (parent) |owner| self.steps.items[owner].children.appendAssumeCapacity(index);
        return index;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    plans: std.ArrayList(Plan) = .empty,
    call_targets: std.AutoHashMap(u64, usize),
    /// Checked calls that adopt existing placements instead of displaying inputs.
    adoptions: std.AutoHashMap(u64, ast.Type),

    // Before input discovery converges, only the complete set of checked
    // display plans can rule out a producer, including expanded group children.
    pub fn canProduce(self: *const Store, input: ast.Type) bool {
        for (self.plans.items) |plan| for (plan.steps.items) |step| {
            if (ast.Type.accepts(input, step.input) or ast.Type.accepts(step.input, input)) return true;
        };
        var it = self.adoptions.valueIterator();
        while (it.next()) |ty| if (ast.Type.accepts(input, ty.*) or ast.Type.accepts(ty.*, input)) return true;
        return false;
    }

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{ .allocator = allocator, .call_targets = .init(allocator), .adoptions = .init(allocator) };
    }

    pub fn deinit(self: *Store) void {
        for (self.plans.items) |*plan| plan.deinit();
        self.plans.deinit(self.allocator);
        self.call_targets.deinit();
        var types = self.adoptions.valueIterator();
        while (types.next()) |ty| ty.deinit(self.allocator);
        self.adoptions.deinit();
    }

    pub fn find(self: *const Store, input: ast.Type) ?usize {
        for (self.plans.items, 0..) |plan, index| {
            if (ast.Type.eql(plan.steps.items[0].input, input)) return index;
        }
        return null;
    }
};

fn isLibraryType(state: anytype, ty: ast.Type, spec: []const u8, name: []const u8) bool {
    if (ty.kind != .record or ty.arguments.len != 0) return false;
    const id = ty.nominalId() orelse return false;
    const module = state.moduleById(id.module_id) orelse return false;
    return module.kind == .library and std.mem.eql(u8, module.spec, spec) and std.mem.eql(u8, id.name, name);
}

const Contract = struct {
    // An optional field may be none. A resolved field has the type Patch<S>:
    // the author writes a patch, and display must resolve it against its
    // base, so the renderer only ever reads a whole S.
    const Presence = enum { required, optional, resolved };

    module: []const u8,
    name: []const u8,
    value_fields: []const struct { field: []const u8, ty: ast.Type, tag: model.ValueTag } = &.{},
    record_fields: []const struct { field: []const u8, module: []const u8, name: []const u8, presence: Presence = .required },
};

fn contract(kind: Kind) Contract {
    return switch (kind) {
        .shape => .{
            .module = "std:internal/content",
            .name = "Shape",
            .value_fields = &.{
                .{ .field = "path", .ty = ast.Type.path, .tag = .path },
                .{ .field = "width", .ty = ast.Type.number, .tag = .number },
                .{ .field = "height", .ty = ast.Type.number, .tag = .number },
            },
            .record_fields = &.{
                .{ .field = "style", .module = "std:internal/style", .name = "ShapeStyle", .presence = .resolved },
                .{ .field = "start_marker", .module = "std:internal/style", .name = "Marker", .presence = .optional },
                .{ .field = "end_marker", .module = "std:internal/style", .name = "Marker", .presence = .optional },
            },
        },
        .text => .{
            .module = "std:internal/content",
            .name = "Text",
            .record_fields = &.{
                .{ .field = "content", .module = "std:internal/content", .name = "TextContent" },
                .{ .field = "style", .module = "std:internal/style", .name = "TextStyle", .presence = .resolved },
                .{ .field = "code", .module = "std:internal/style", .name = "CodeStyle", .presence = .resolved },
            },
        },
        .image => .{
            .module = "std:internal/content",
            .name = "Image",
            .record_fields = &.{
                .{ .field = "source", .module = "std:internal/content", .name = "ImageSource" },
                .{ .field = "style", .module = "std:internal/style", .name = "ImageStyle", .presence = .resolved },
            },
        },
    };
}

/// Renderer leaves are identified by their defining module and nominal type,
/// never by a role, field shape, or an unqualified user-defined name.
pub fn kindForType(state: anytype, ty: ast.Type) ?Kind {
    inline for (std.meta.tags(Kind)) |kind| {
        const expected = contract(kind);
        if (isLibraryType(state, ty, expected.module, expected.name)) return kind;
    }
    return null;
}

pub fn validateType(state: anytype, ty: ast.Type, kind: Kind) !void {
    if (kindForType(state, ty) != kind) return error.InvalidNativeDisplay;
    const id = ty.nominalId().?;
    const index = state.declaration_index;
    const expected = contract(kind);
    for (expected.value_fields) |value| {
        const field = index.recordField(id, value.field) orelse return error.InvalidNativeDisplay;
        if (!ast.Type.eql(field.value_type, value.ty)) return error.InvalidNativeDisplay;
    }
    for (expected.record_fields) |record| {
        const field = index.recordField(id, record.field) orelse return error.InvalidNativeDisplay;
        const field_type = switch (record.presence) {
            .required => field.value_type,
            .optional => blk: {
                if (field.value_type.kind != .optional) return error.InvalidNativeDisplay;
                break :blk (field.value_type.optional_child orelse return error.InvalidNativeDisplay).*;
            },
            .resolved => field.value_type.patchTarget() orelse return error.InvalidNativeDisplay,
        };
        if (!isLibraryType(state, field_type, record.module, record.name)) return error.InvalidNativeDisplay;
    }
}

pub fn validateValue(state: anytype, value: model.Value, kind: Kind) !void {
    const record = switch (value) {
        .record => |record| record,
        else => return error.InvalidNativeDisplay,
    };
    try validateType(state, record.ty, kind);
    const expected = contract(kind);
    for (expected.value_fields) |expected_value| {
        const field = record.field(expected_value.field) orelse return error.InvalidNativeDisplay;
        if (std.meta.activeTag(field) != expected_value.tag) return error.InvalidNativeDisplay;
    }
    for (expected.record_fields) |expected_record| {
        const field = record.field(expected_record.field) orelse return error.InvalidNativeDisplay;
        if (expected_record.presence == .optional and field == .none) continue;
        // A resolved field must hold a whole record, never a patch.
        if (field != .record or !isLibraryType(state, field.record.ty, expected_record.module, expected_record.name)) return error.InvalidNativeDisplay;
    }
    if (kind == .shape) try validateShapeDimensions(value);
    if (kind == .text or kind == .image) {
        const input = record.field(if (kind == .text) "content" else "source").?.record;
        const source = input.field("source") orelse return error.InvalidNativeDisplay;
        if (source != .string) return error.InvalidNativeDisplay;
        const tag = input.field("kind") orelse return error.InvalidNativeDisplay;
        if (tag != .enum_case) return error.InvalidNativeDisplay;
        const input_kind = tag.enum_case.case_name;
        if (kind == .text) {
            const content_kind = std.meta.stringToEnum(model.TextContentKind, input_kind) orelse return error.InvalidNativeDisplay;
            const latex = input.field("latex_config") orelse return error.InvalidNativeDisplay;
            if (latex != .record or !isLibraryType(state, latex.record.ty, "std:internal/style", "LatexConfig")) return error.InvalidNativeDisplay;
            if (content_kind == .code) {
                const language = input.field("language") orelse return error.InvalidNativeDisplay;
                if (language != .string) return error.InvalidNativeDisplay;
                const lines = input.field("highlight_lines") orelse return error.InvalidNativeDisplay;
                if (lines != .string) return error.InvalidNativeDisplay;
                if (lines.string.len != 0) {
                    const ranges = markdown.parseCodeLineRanges(state.allocator, lines.string) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => return error.InvalidNativeDisplay,
                    };
                    defer state.allocator.free(ranges);
                    const count = if (source.string.len == 0) 0 else source_utils.lineCount(source.string);
                    for (ranges) |range| if (range.end > count) return error.InvalidNativeDisplay;
                }
            }
        } else {
            const source_kind = std.meta.stringToEnum(model.ImageSourceKind, input_kind) orelse return error.InvalidNativeDisplay;
            if (source_kind == .latex) {
                try validateNumber(input, "min_height", false);
                const config = input.field("latex_config") orelse return error.InvalidNativeDisplay;
                if (config != .record or !isLibraryType(state, config.record.ty, "std:internal/style", "LatexConfig")) return error.InvalidNativeDisplay;
            }
        }
        if (kind == .image and std.mem.eql(u8, input_kind, "icon")) {
            const spec = fontawesome.parseSource(input.field("source").?.string) orelse return error.InvalidFontAwesomeIcon;
            if (!fontawesome.contains(spec)) return error.InvalidFontAwesomeIcon;
        }
        const style = record.field("style").?.record;
        try validateBox(style);
        if (kind == .text) try validateBox(record.field("code").?.record);
        if (kind == .image) try validateNumber(style, "scale", false);
    }
}

fn validateBox(style: model.RecordValue) !void {
    const box = style.field("box") orelse return error.InvalidNativeDisplay;
    if (box != .record) return error.InvalidNativeDisplay;
    try validateNumber(box.record, "padding_x", true);
    try validateNumber(box.record, "padding_y", true);
}

fn validateNumber(record: model.RecordValue, key: []const u8, zero_allowed: bool) !void {
    const value = record.field(key) orelse return error.InvalidNativeDisplay;
    if (value != .number or !std.math.isFinite(value.number)) return error.InvalidNativeDisplay;
    if (if (zero_allowed) value.number < 0 else value.number <= 0) return error.InvalidNativeDisplay;
}

/// Dimensions describe the natural frame. Placement constraints may resize it.
fn validateShapeDimensions(value: model.Value) !void {
    for ([_][]const u8{ "width", "height" }) |name| {
        const number = value.record.field(name).?.number;
        if (!std.math.isFinite(number) or number <= 0) return error.InvalidShapeSize;
    }
}
