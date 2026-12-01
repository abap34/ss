const std = @import("std");
const ast = @import("ast");
const core = @import("core");

pub const input_members = [_][]const u8{ "value", "page", "document" };

pub const Member = union(enum) { value, page, document, anchor: core.Anchor, dimension: core.Axis };

pub fn member(name: []const u8) ?Member {
    if (std.mem.eql(u8, name, "value")) return .value;
    if (std.mem.eql(u8, name, "page")) return .page;
    if (std.mem.eql(u8, name, "document")) return .document;
    if (std.meta.stringToEnum(core.Anchor, name)) |anchor| return .{ .anchor = anchor };
    if (dimensionAxis(name)) |axis| return .{ .dimension = axis };
    return null;
}

/// `width` and `height` name a placement's or a page's extent on one axis.
pub fn dimensionAxis(name: []const u8) ?core.Axis {
    if (std.mem.eql(u8, name, "width")) return .horizontal;
    if (std.mem.eql(u8, name, "height")) return .vertical;
    return null;
}

pub const dimension_members = [_][]const u8{ "width", "height" };

/// Returns a borrowed type. Input fields are accessed through Placed<T>.value.
pub fn memberType(receiver: ast.Type, name: []const u8) ?ast.Type {
    if (receiver.kind != .placed) return null;
    return switch (member(name) orelse return null) {
        .value => receiver.placedInput(),
        .page => ast.Type.page,
        .document => ast.Type.document,
        .anchor => ast.Type.anchor,
        .dimension => ast.Type.dimension,
    };
}
