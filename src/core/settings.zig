//! The page settings the kernel reads: the typed contract between the
//! `std:internal/settings::PageSettings` record and layout and rendering.
//!
//! Every reader takes the effective value of a page (its own setting, else
//! the document's, else the declared default). The kernel never reads the
//! `theme` setting: only displays read themes.
const std = @import("std");
const ast = @import("ast");
const model = @import("model");
const fields = @import("fields.zig");
const render_policy = @import("render_policy.zig");
const render_paint = @import("render_paint.zig");
const DeclarationIndex = @import("declarations.zig").DeclarationIndex;

const Node = model.Node;

pub const Insets = struct {
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
};

pub const HorizontalFlow = enum { left, center, right };
pub const VerticalFlow = enum { top, center };
pub const OverflowPolicy = enum { warn, @"error", ignore };

/// The margins when no setting is readable, as declared by the default.
pub const fallback_margin: Insets = .{ .left = 80, .right = 80, .top = 60, .bottom = 60 };

pub fn margin(state: anytype, page: *const Node) Insets {
    const record = recordSetting(state, page, "margin") orelse return fallback_margin;
    return .{
        .left = recordNumber(record, "left") orelse fallback_margin.left,
        .right = recordNumber(record, "right") orelse fallback_margin.right,
        .top = recordNumber(record, "top") orelse fallback_margin.top,
        .bottom = recordNumber(record, "bottom") orelse fallback_margin.bottom,
    };
}

/// The paint behind the page's objects.
pub fn background(state: anytype, page: *const Node) render_paint.VectorFillPaint {
    const record = recordSetting(state, page, "background") orelse return .{};
    return render_policy.vectorFillFromRecord(record);
}

pub fn horizontalFlow(state: anytype, page: *const Node) HorizontalFlow {
    return enumSetting(HorizontalFlow, state, page, "horizontal_flow") orelse .left;
}

pub fn horizontalCenterOffset(state: anytype, page: *const Node) f32 {
    return fields.read(state.allocator, state, page, "horizontal_center_offset", &.{}, .number) orelse 0;
}

/// Without a readable setting, as in a document state built without the
/// standard library, objects flow from the top.
pub fn verticalFlow(state: anytype, page: *const Node) VerticalFlow {
    return enumSetting(VerticalFlow, state, page, "vertical_flow") orelse .top;
}

pub fn verticalCenterOffset(state: anytype, page: *const Node) f32 {
    return fields.read(state.allocator, state, page, "vertical_center_offset", &.{}, .number) orelse 0;
}

pub fn overflow(state: anytype, page: *const Node) OverflowPolicy {
    return enumSetting(OverflowPolicy, state, page, "overflow") orelse .warn;
}

pub fn speakerNotes(state: anytype, page: *const Node) []const u8 {
    return fields.read(state.allocator, state, page, "speaker_notes", &.{}, .text) orelse "";
}

const FieldContract = struct {
    name: []const u8,
    kind: union(enum) {
        number,
        string,
        /// A record or enum declared by the standard library, by name.
        named: []const u8,
    },
};

/// The fields the kernel reads, and their declared types.
const contract = [_]FieldContract{
    .{ .name = "background", .kind = .{ .named = "Fill" } },
    .{ .name = "margin", .kind = .{ .named = "Insets" } },
    .{ .name = "horizontal_flow", .kind = .{ .named = "HorizontalFlow" } },
    .{ .name = "horizontal_center_offset", .kind = .number },
    .{ .name = "vertical_flow", .kind = .{ .named = "VerticalFlow" } },
    .{ .name = "vertical_center_offset", .kind = .number },
    .{ .name = "overflow", .kind = .{ .named = "OverflowPolicy" } },
    .{ .name = "speaker_notes", .kind = .string },
};

/// Checks that `PageSettings` declares every field the kernel reads, with
/// the type the readers above expect.
pub fn validate(index: *const DeclarationIndex) !void {
    const id = index.settingsId() orelse return;
    for (contract) |expected| {
        const field = index.recordField(id, expected.name) orelse return error.InvalidSettingsContract;
        const ty: ast.Type = field.value_type;
        const valid = switch (expected.kind) {
            .number => ty.kind == .number,
            .string => ty.kind == .string,
            .named => |name| (ty.kind == .record or ty.kind == .enum_type) and if (ty.nominalId()) |nominal| std.mem.eql(u8, nominal.name, name) else false,
        };
        if (!valid) return error.InvalidSettingsContract;
    }
}

fn recordSetting(state: anytype, page: *const Node, key: []const u8) ?model.RecordValue {
    const slot = (fields.get(state.allocator, state, page, key) catch return null) orelse return null;
    // Effective settings are borrowed from the page, the document or the defaults.
    std.debug.assert(!slot.owned);
    return switch (slot.value) {
        .record => |record| record,
        else => null,
    };
}

fn enumSetting(comptime T: type, state: anytype, page: *const Node, key: []const u8) ?T {
    const name = fields.read(state.allocator, state, page, key, &.{}, .text) orelse return null;
    return std.meta.stringToEnum(T, name);
}

fn recordNumber(record: model.RecordValue, key: []const u8) ?f32 {
    return fields.readValue(record.field(key) orelse return null, .number);
}
