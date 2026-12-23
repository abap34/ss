const std = @import("std");
const language_type = @import("language_type");
const Type = language_type.Type;
pub const GroupComposition = language_type.GroupComposition;
const path_model = @import("path.zig");
pub const catalog = @import("diagnostic_catalog.zig");

pub const Path = path_model.Path;
pub const PathCommand = path_model.Command;
pub const PathPoint = path_model.Point;
pub const PathCubic = path_model.Cubic;

pub const SourceOrigin = language_type.SourceOrigin;
pub const SourceSpan = language_type.SourceSpan;

pub const Allocator = std.mem.Allocator;
pub const NodeId = u32;

pub const FunctionKey = struct {
    module_id: u32,
    name: []const u8,
    instance_id: ?u32 = null,
    declaration_start: ?usize = null,

    pub fn eql(left: FunctionKey, right: FunctionKey) bool {
        return left.module_id == right.module_id and left.instance_id == right.instance_id and left.declaration_start == right.declaration_start and std.mem.eql(u8, left.name, right.name);
    }
};

pub const FunctionKeyContext = struct {
    pub fn hash(_: FunctionKeyContext, key: FunctionKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.module_id));
        hasher.update(key.name);
        std.hash.autoHash(&hasher, key.instance_id);
        std.hash.autoHash(&hasher, key.declaration_start);
        return hasher.final();
    }

    pub fn eql(_: FunctionKeyContext, left: FunctionKey, right: FunctionKey) bool {
        return left.eql(right);
    }
};

pub const NominalId = language_type.NominalId;

pub const PropertyPath = @import("property_path.zig");
pub const patch = @import("patch.zig");
pub const PatchValue = patch.PatchValue;

pub const PropertyDefinition = struct {
    path: []const u8,
    origin: ?SourceOrigin,
};

pub const Field = struct {
    key: []const u8,
    value: Value,
    scope_depth: u32 = 0,
    // Source strings are borrowed from the document, as in Node.origin.
    origin: ?SourceOrigin = null,

    pub fn deinit(self: *Field, allocator: Allocator) void {
        allocator.free(self.key);
        self.value.deinit(allocator);
    }
};

pub const ContentProvenance = struct {
    content_start: usize,
    content_end: usize,
    origin: SourceOrigin,

    pub fn deinit(self: *ContentProvenance, allocator: Allocator) void {
        self.origin.deinit(allocator);
    }

    pub fn clone(self: ContentProvenance, allocator: Allocator) !ContentProvenance {
        return .{
            .content_start = self.content_start,
            .content_end = self.content_end,
            .origin = try self.origin.clone(allocator),
        };
    }

    pub fn cloneWithOffset(self: ContentProvenance, allocator: Allocator, offset: usize) !ContentProvenance {
        return .{
            .content_start = self.content_start + offset,
            .content_end = self.content_end + offset,
            .origin = try self.origin.clone(allocator),
        };
    }

    pub fn originForSpan(entries: []const ContentProvenance, content_start: usize, content_end: usize) ?SourceOrigin {
        const normalized_end = @max(content_end, content_start);
        for (entries) |entry| {
            if (content_start < entry.content_start or normalized_end > entry.content_end) continue;
            const source_span = entry.origin.span orelse continue;
            const start = std.math.add(usize, source_span.start, content_start - entry.content_start) catch return null;
            const end = std.math.add(usize, source_span.start, normalized_end - entry.content_start) catch return null;
            return entry.origin.withSpan(.{ .start = start, .end = end });
        }
        return null;
    }
};

pub const NodeKind = enum {
    document,
    page,
    object,
};

pub const PayloadKind = enum {
    text,
    latex,
    image_ref,
    pdf_ref,
};

pub const Anchor = enum {
    left,
    right,
    top,
    bottom,
    center_x,
    center_y,
};

pub const Axis = enum {
    horizontal,
    vertical,
};

/// Where a constraint statement writes its relation: the statement's action
/// and the byte spans of the target, source and offset in its module. Source
/// edits read it; layout only carries it, so layout needs no syntax tree.
pub const ConstraintSyntax = struct {
    pub const Action = enum {
        add,
        update,
    };

    action: Action,
    target: SourceSpan,
    source: ?SourceSpan,
    offset: ?SourceSpan,
};

pub const ConstraintSource = union(enum) {
    page: Anchor,
    node: struct {
        node_id: NodeId,
        anchor: Anchor,
    },

    pub fn eql(self: ConstraintSource, other: ConstraintSource) bool {
        return switch (self) {
            .page => |anchor| other == .page and anchor == other.page,
            .node => |endpoint| other == .node and endpoint.node_id == other.node.node_id and endpoint.anchor == other.node.anchor,
        };
    }
};

pub const ConstraintRole = enum {
    position,
    size,
};

pub const Constraint = struct {
    /// Required page, fixed by a page anchor or by explicit registration.
    page_id: ?NodeId = null,
    target_node: NodeId,
    target_anchor: Anchor,
    source: ConstraintSource,
    offset: f32,
    /// Affine term: source anchor + factor * axis extent of `extent_node`,
    /// or of the source node when `extent_node` is null.
    source_extent_factor: f32 = 0,
    /// The placement or page whose extent scales `source_extent_factor`.
    extent_node: ?NodeId = null,
    origin: ?SourceOrigin = null,
    role: ConstraintRole = .position,
    scope_depth: u32 = 0,
    from_update: bool = false,
    default_alignment: bool = false,
    /// Applied after natural group measurement; normalized with ordinary updates.
    group_split: bool = false,

    /// Exact identity: every field agrees, including the origin and the
    /// solver's bookkeeping. Use it to find a stored constraint again, such
    /// as the copy that a failure or an editor replacement carries.
    pub fn identical(a: Constraint, b: Constraint) bool {
        return a.page_id == b.page_id and
            a.target_node == b.target_node and
            a.target_anchor == b.target_anchor and
            a.source.eql(b.source) and
            a.offset == b.offset and
            a.source_extent_factor == b.source_extent_factor and
            a.extent_node == b.extent_node and
            SourceOrigin.optionalEql(a.origin, b.origin) and
            a.role == b.role and
            a.scope_depth == b.scope_depth and
            a.from_update == b.from_update and
            a.default_alignment == b.default_alignment and
            a.group_split == b.group_split;
    }

    /// Same relation: the same target and source endpoints and affine term,
    /// with offsets equal within `ConstraintTolerance`. Where and how the
    /// relation was written is ignored, so deduplication and conflict
    /// grouping treat two writes of one relation as one.
    pub fn sameRelation(a: Constraint, b: Constraint) bool {
        return a.target_node == b.target_node and
            a.target_anchor == b.target_anchor and
            a.source.eql(b.source) and
            a.source_extent_factor == b.source_extent_factor and
            a.extent_node == b.extent_node and
            lengthsEqual(a.offset, b.offset);
    }

    /// Writes the relation as `target.anchor = source.anchor + factor *
    /// extent.dimension + offset`, naming nodes by `nodeLabel`. Messages,
    /// the propagation trace and the conflict report print constraints
    /// with it. `nodes` provides `getNode(id)`.
    pub fn formatExpression(self: Constraint, allocator: Allocator, nodes: anytype) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "{s}.{s} = ", .{ nodeLabel(nodes, self.target_node), @tagName(self.target_anchor) });
        try self.writeSource(allocator, &out, nodes);
        return out.toOwnedSlice(allocator);
    }

    /// Writes the right side of `formatExpression`.
    pub fn formatSource(self: Constraint, allocator: Allocator, nodes: anytype) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        try self.writeSource(allocator, &out, nodes);
        return out.toOwnedSlice(allocator);
    }

    fn writeSource(self: Constraint, allocator: Allocator, out: *std.ArrayList(u8), nodes: anytype) !void {
        var buffer: [64]u8 = undefined;
        switch (self.source) {
            .page => |anchor| try out.print(allocator, "page.{s}", .{@tagName(anchor)}),
            .node => |node| try out.print(allocator, "{s}.{s}", .{ nodeLabel(nodes, node.node_id), @tagName(node.anchor) }),
        }
        if (self.source_extent_factor != 0) {
            // The factor scales the extent of `extent_node`, else of the source.
            const extent = if (self.extent_node) |id| nodeLabel(nodes, id) else switch (self.source) {
                .page => "page",
                .node => |node| nodeLabel(nodes, node.node_id),
            };
            const dimension = if (anchorAxis(self.target_anchor) == .horizontal) "width" else "height";
            const factor = std.fmt.bufPrint(&buffer, "{d}", .{@abs(self.source_extent_factor)}) catch "?";
            try out.print(allocator, " {s} {s} * {s}.{s}", .{ if (self.source_extent_factor < 0) "-" else "+", factor, extent, dimension });
        }
        if (!lengthsEqual(self.offset, 0)) {
            try out.print(allocator, " {s} {s}", .{ if (self.offset < 0) "-" else "+", formatLength(&buffer, @abs(self.offset)) });
        }
    }
};

/// Two layout lengths closer than this are equal. Constraint solving,
/// `Constraint.sameRelation` and the overflow checks all compare with it.
pub const ConstraintTolerance: f32 = 0.01;

pub fn lengthsEqual(a: f32, b: f32) bool {
    return @abs(a - b) < ConstraintTolerance;
}

/// Messages print lengths with at most this many decimals, which resolves
/// `ConstraintTolerance`, so every reported difference is visible.
pub const message_length_decimals = 2;

/// Formats a length for a message: rounded to `message_length_decimals`
/// without trailing zeros, so 12.5 prints as `12.5` and 80 as `80`.
pub fn formatLength(buffer: []u8, value: f32) []const u8 {
    const text = std.fmt.bufPrint(buffer, "{d:.2}", .{value}) catch return "?";
    var end = text.len;
    if (std.mem.indexOfScalar(u8, text, '.') != null) {
        while (end > 0 and text[end - 1] == '0') end -= 1;
        if (end > 0 and text[end - 1] == '.') end -= 1;
    }
    const trimmed = text[0..end];
    return if (std.mem.eql(u8, trimmed, "-0")) "0" else trimmed;
}

/// A length printed with `formatLength` by `{f}`.
pub const Length = struct {
    value: f32,

    pub fn format(self: Length, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var buffer: [64]u8 = undefined;
        try writer.writeAll(formatLength(&buffer, self.value));
    }
};

pub fn length(value: f32) Length {
    return .{ .value = value };
}

pub const ConstraintUpdate = struct {
    target_node: NodeId,
    target_anchor: Anchor,
    role: ConstraintRole,
    scope_depth: u32,
    replacement: ?Constraint = null,
    origin: ?SourceOrigin = null,
    active: bool = false,
};

pub fn constraintRoleForRelation(target_node: NodeId, target_anchor: Anchor, source: ConstraintSource) ConstraintRole {
    const node_source = switch (source) {
        .page => return .position,
        .node => |value| value,
    };
    if (node_source.node_id != target_node or node_source.anchor == target_anchor) return .position;
    return if (anchorAxis(target_anchor) == anchorAxis(node_source.anchor)) .size else .position;
}

pub fn anchorAxis(anchor: Anchor) Axis {
    return switch (anchor) {
        .left, .right, .center_x => .horizontal,
        .top, .bottom, .center_y => .vertical,
    };
}

pub const ConstraintFailureKind = enum {
    conflict,
    negative_frame_size,
};

pub const ConstraintFailureReason = enum {
    anchor_value_conflict,
    overconstrained_frame,
    negative_frame_size,
    constraint_cycle,
    group_size_conflict,
};

pub const ConstraintFailure = struct {
    kind: ConstraintFailureKind,
    reason: ConstraintFailureReason,
    page_id: NodeId,
    axis: ?Axis = null,
    constraint: Constraint,
    existing_constraint: ?Constraint = null,
    actual: ?f32 = null,
    expected: ?f32 = null,
    propagation: ?ConstraintPropagation = null,

    pub fn code(self: ConstraintFailure) catalog.Code {
        return switch (self.kind) {
            .conflict => .ConstraintConflict,
            .negative_frame_size => .NegativeFrameSize,
        };
    }

    /// The constraint whose source the failure is reported at.
    pub fn origin(self: ConstraintFailure) ?SourceOrigin {
        if (self.constraint.origin) |value| return value;
        if (self.existing_constraint) |constraint| return constraint.origin;
        return null;
    }

    /// Writes what failed, the failed constraint as
    /// `Constraint.formatExpression` writes it, and the values involved.
    pub fn formatMessage(self: ConstraintFailure, allocator: Allocator, nodes: anytype) ![]u8 {
        const expression = try self.constraint.formatExpression(allocator, nodes);
        defer allocator.free(expression);
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        const axis = self.axis orelse anchorAxis(self.constraint.target_anchor);
        const dimension = if (axis == .horizontal) "width" else "height";
        switch (self.reason) {
            .anchor_value_conflict => try out.print(allocator, "`{s}` conflicts with an earlier constraint", .{expression}),
            .overconstrained_frame => try out.print(allocator, "`{s}` sets a {s} that other constraints already fix", .{ expression, dimension }),
            .negative_frame_size => if (self.actual) |actual|
                try out.print(allocator, "`{s}` makes the {s} {f}", .{ expression, dimension, length(actual) })
            else
                try out.print(allocator, "`{s}` makes the {s} negative", .{ expression, dimension }),
            .constraint_cycle => try out.print(allocator, "`{s}` is part of a constraint cycle that has no solution", .{expression}),
            .group_size_conflict => try out.print(allocator, "`{s}` conflicts with the size of its group", .{expression}),
        }
        if (self.kind == .negative_frame_size) {
            // The size is in the sentence; a negative group size names its reason.
            if (self.reason != .negative_frame_size) try out.appendSlice(allocator, ": the size would be negative");
        } else if (self.actual) |actual| {
            if (self.expected) |expected| try out.print(allocator, ": it requires {f}, but the value is already {f}", .{ length(expected), length(actual) });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn deinit(self: *ConstraintFailure, allocator: Allocator) void {
        if (self.propagation) |*propagation| propagation.deinit(allocator);
        self.propagation = null;
    }

    pub fn clone(self: ConstraintFailure, allocator: Allocator) !ConstraintFailure {
        var cloned = ConstraintFailure{
            .kind = self.kind,
            .reason = self.reason,
            .page_id = self.page_id,
            .axis = self.axis,
            .constraint = self.constraint,
            .existing_constraint = self.existing_constraint,
            .actual = self.actual,
            .expected = self.expected,
            .propagation = null,
        };
        if (self.propagation) |propagation| {
            cloned.propagation = try propagation.clone(allocator);
        }
        return cloned;
    }
};

pub const ConstraintPropagation = struct {
    target: ?[]const u8 = null,
    paths: []PropagationPath = &.{},
    result: []const []const u8 = &.{},

    pub fn deinit(self: *ConstraintPropagation, allocator: Allocator) void {
        if (self.target) |target| allocator.free(target);
        for (self.paths) |*path| path.deinit(allocator);
        allocator.free(self.paths);
        for (self.result) |line| allocator.free(line);
        allocator.free(self.result);
        self.* = .{};
    }

    pub fn clone(self: ConstraintPropagation, allocator: Allocator) !ConstraintPropagation {
        var cloned = ConstraintPropagation{};
        cloned.target = if (self.target) |target| try allocator.dupe(u8, target) else null;
        errdefer if (cloned.target) |target| allocator.free(target);
        cloned.paths = try allocator.alloc(PropagationPath, self.paths.len);
        var copied_paths: usize = 0;
        errdefer {
            for (cloned.paths[0..copied_paths]) |*path| path.deinit(allocator);
            allocator.free(cloned.paths);
        }
        for (self.paths, 0..) |path, index| {
            cloned.paths[index] = try path.clone(allocator);
            copied_paths += 1;
        }
        const result_lines = try allocator.alloc([]const u8, self.result.len);
        var copied_result: usize = 0;
        errdefer {
            for (result_lines[0..copied_result]) |line| allocator.free(line);
            allocator.free(result_lines);
        }
        for (self.result, 0..) |line, index| {
            result_lines[index] = try allocator.dupe(u8, line);
            copied_result += 1;
        }
        cloned.result = result_lines;
        return cloned;
    }
};

pub const PropagationPath = struct {
    title: []const u8,
    lines: []const []const u8,
    line_sources: []const ?[]const u8 = &.{},

    pub fn deinit(self: *PropagationPath, allocator: Allocator) void {
        allocator.free(self.title);
        for (self.lines) |line| allocator.free(line);
        allocator.free(self.lines);
        for (self.line_sources) |source| {
            if (source) |text| allocator.free(text);
        }
        allocator.free(self.line_sources);
        self.* = .{ .title = "", .lines = &.{}, .line_sources = &.{} };
    }

    pub fn clone(self: PropagationPath, allocator: Allocator) !PropagationPath {
        var cloned = PropagationPath{
            .title = try allocator.dupe(u8, self.title),
            .lines = &.{},
            .line_sources = &.{},
        };
        errdefer allocator.free(cloned.title);
        const lines = try allocator.alloc([]const u8, self.lines.len);
        var copied_lines: usize = 0;
        errdefer {
            for (lines[0..copied_lines]) |line| allocator.free(line);
            allocator.free(lines);
        }
        for (self.lines, 0..) |line, index| {
            lines[index] = try allocator.dupe(u8, line);
            copied_lines += 1;
        }
        const line_sources = try allocator.alloc(?[]const u8, self.line_sources.len);
        var copied_sources: usize = 0;
        errdefer {
            for (line_sources[0..copied_sources]) |source| {
                if (source) |text| allocator.free(text);
            }
            allocator.free(line_sources);
        }
        for (self.line_sources, 0..) |source, index| {
            line_sources[index] = if (source) |text| try allocator.dupe(u8, text) else null;
            copied_sources += 1;
        }
        cloned.lines = lines;
        cloned.line_sources = line_sources;
        return cloned;
    }
};

pub const AnchorValue = union(enum) {
    page: struct { page_id: NodeId, anchor: Anchor, offset: f32 = 0 },
    node: struct {
        node_id: NodeId,
        anchor: Anchor,
        offset: f32 = 0,
    },

    pub fn offset(self: AnchorValue) f32 {
        return switch (self) {
            .page => |value| value.offset,
            .node => |value| value.offset,
        };
    }

    pub fn shifted(self: AnchorValue, amount: f32) AnchorValue {
        var result = self;
        switch (result) {
            .page => |*value| value.offset += amount,
            .node => |*value| value.offset += amount,
        }
        return result;
    }

    pub fn toConstraintSource(self: AnchorValue) ConstraintSource {
        return switch (self) {
            .page => |page| .{ .page = page.anchor },
            .node => |node| .{ .node = .{ .node_id = node.node_id, .anchor = node.anchor } },
        };
    }
};

/// A placement's or a page's extent on one axis, as `scale * extent + offset`.
pub const DimensionValue = struct {
    node_id: NodeId,
    /// The node is a page rather than a placement.
    page: bool = false,
    axis: Axis,
    scale: f32 = 1,
    offset: f32 = 0,

    pub fn shifted(self: DimensionValue, amount: f32) DimensionValue {
        var result = self;
        result.offset += amount;
        return result;
    }

    pub fn scaled(self: DimensionValue, factor: f32) DimensionValue {
        var result = self;
        result.scale *= factor;
        result.offset *= factor;
        return result;
    }
};

pub const Frame = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    x_set: bool = false,
    y_set: bool = false,
};

pub const AxisState = struct {
    start: ?f32 = null,
    end: ?f32 = null,
    center: ?f32 = null,
    size: ?f32 = null,
    start_source: ?Constraint = null,
    end_source: ?Constraint = null,
    center_source: ?Constraint = null,
    size_source: ?Constraint = null,
    size_is_default: bool = false,
};

// Orders authored composition independently of dependency-driven evaluation.
pub const CompositionOrder = struct {
    source_order: usize,
    sequence: usize = 0,

    pub fn lessThan(self: CompositionOrder, other: CompositionOrder) bool {
        return self.source_order < other.source_order or
            (self.source_order == other.source_order and self.sequence < other.sequence);
    }
};

pub const NativeDisplayKind = enum { text, image, shape };

/// Input storage follows Value ownership: recursive storage is owned, while
/// strings, names and function identities borrow the document's runtime inputs.
/// Page is fixed at registration. A page root may acquire one group parent.
pub const Placement = struct {
    value: Value,
    // Authored input stays immutable even after the native display has run.
    native_output: ?Value = null,
    adopted_group: bool = false,
    parent_id: NodeId,
    page_id: NodeId,
    display: union(enum) {
        pending,
        running,
        native: NativeDisplayKind,
        group,
        expanded: struct {
            target: FunctionKey,
            child: NodeId,
        },
    } = .pending,

    pub fn renderValue(self: Placement) Value {
        return self.native_output orelse self.value;
    }
};

pub const Node = struct {
    id: NodeId,
    kind: NodeKind,
    name: []const u8,
    attached: bool = false,
    draw_enabled: bool = true,
    placement: ?Placement = null,
    /// The one-based position of a page in the document.
    page_index: ?usize = null,
    composition_order: ?CompositionOrder = null,
    origin: ?SourceOrigin = null,
    fields: std.ArrayList(Field) = .empty,
    property_definitions: std.ArrayList(PropertyDefinition) = .empty,

    pub fn deinit(self: *Node, allocator: Allocator) void {
        if (self.placement) |*placement| {
            placement.value.deinit(allocator);
            if (placement.native_output) |*output| output.deinit(allocator);
        }
        for (self.fields.items) |*field| field.deinit(allocator);
        self.fields.deinit(allocator);
        for (self.property_definitions.items) |definition| allocator.free(definition.path);
        self.property_definitions.deinit(allocator);
    }
};

/// How messages and reports name a node: `page` for a page, else its name.
/// How diagnostics name a node: `page` for a page, the page-level binding
/// that holds a placement when `nodes` provides `placementBinding(id)`, else
/// the node's name.
pub fn nodeLabel(nodes: anytype, id: NodeId) []const u8 {
    const node = nodes.getNode(id) orelse return "unknown";
    if (node.kind == .page) return "page";
    const Nodes = switch (@typeInfo(@TypeOf(nodes))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(nodes),
    };
    if (comptime @hasDecl(Nodes, "placementBinding")) {
        if (nodes.placementBinding(id)) |binding| return binding;
    }
    return node.name;
}

pub const LayoutMeasurementMode = enum {
    natural,
    width_constrained,
};

pub const LayoutMeasurement = @import("layout_measurement.zig").Measurement;
pub const LayoutBounds = @import("layout_measurement.zig").Bounds;

pub const ValueTag = enum {
    none,
    document,
    page,
    object,
    binding_ref,
    selection,
    anchor,
    dimension,
    function,
    string,
    enum_case,
    record,
    /// A `Patch<T>` value that is not a whole record of T.
    patch,
    group,
    path,
    number,
    boolean,
    constraints,
    void,
};

pub const SelectionItemTag = enum {
    page,
    object,
};

pub const Selection = struct {
    item_tag: SelectionItemTag,
    provenance: []const u8,
    ids: std.ArrayList(NodeId),

    pub fn init(item_tag: SelectionItemTag, provenance: []const u8) Selection {
        return .{
            .item_tag = item_tag,
            .provenance = provenance,
            .ids = std.ArrayList(NodeId).empty,
        };
    }

    pub fn deinit(self: *Selection, allocator: Allocator) void {
        self.ids.deinit(allocator);
    }

    pub fn clone(self: Selection, allocator: Allocator) !Selection {
        var copied = Selection.init(self.item_tag, self.provenance);
        errdefer copied.deinit(allocator);
        try copied.ids.appendSlice(allocator, self.ids.items);
        return copied;
    }

    pub fn first(self: Selection) ?NodeId {
        if (self.ids.items.len == 0) return null;
        return self.ids.items[0];
    }

    pub fn contains(self: Selection, id: NodeId) bool {
        for (self.ids.items) |existing| {
            if (existing == id) return true;
        }
        return false;
    }

    pub fn appendUnique(self: *Selection, allocator: Allocator, id: NodeId) !void {
        if (self.contains(id)) return;
        try self.ids.append(allocator, id);
    }
};

pub const ConstraintSet = struct {
    items: std.ArrayList(Constraint),

    pub fn init() ConstraintSet {
        return .{ .items = std.ArrayList(Constraint).empty };
    }

    pub fn deinit(self: *ConstraintSet, allocator: Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn clone(self: ConstraintSet, allocator: Allocator) !ConstraintSet {
        var copied = ConstraintSet.init();
        errdefer copied.deinit(allocator);
        try copied.items.appendSlice(allocator, self.items.items);
        return copied;
    }
};

/// A borrowed function identity. Names refer to module syntax, and closure_id
/// indexes the evaluator's closure store; copying does not extend either lifetime.
pub const FunctionRef = struct {
    name: []const u8,
    module_id: u32 = 0,
    /// The declaration of a named function, as resolved by the checker.
    key: ?FunctionKey = null,
    closure_id: ?usize = null,
};

/// Enum and case names borrow module syntax or the property value backing text.
pub const EnumCaseValue = struct {
    module_id: ?u32 = null,
    enum_name: []const u8,
    case_name: []const u8,
};

/// The field name is borrowed; value follows the recursive Value ownership rules.
pub const RecordFieldValue = struct {
    name: []const u8,
    value: Value,
    explicit: bool = true,

    pub fn deinit(self: *RecordFieldValue, allocator: Allocator) void {
        self.value.deinit(allocator);
    }

    pub fn clone(self: RecordFieldValue, allocator: Allocator) anyerror!RecordFieldValue {
        return .{
            .name = self.name,
            .value = try self.value.clone(allocator),
            .explicit = self.explicit,
        };
    }
};

/// Owns type structure, fields and their values; nominal and field names are borrowed.
/// Clones share the fields until one of them changes.
pub const RecordValue = struct {
    ty: Type,
    storage: ?*Storage = null,

    const Storage = struct {
        allocator: Allocator,
        references: std.atomic.Value(usize) = .init(1),
        fields: std.ArrayList(RecordFieldValue) = .empty,

        fn create(allocator: Allocator, capacity: usize) !*Storage {
            const storage = try allocator.create(Storage);
            errdefer allocator.destroy(storage);
            storage.* = .{ .allocator = allocator };
            try storage.fields.ensureTotalCapacity(allocator, capacity);
            return storage;
        }

        /// A storage of its own whose fields are clones of these.
        fn copy(self: *const Storage, allocator: Allocator, capacity: usize) !*Storage {
            const result = try create(allocator, @max(capacity, self.fields.items.len));
            errdefer result.release();
            for (self.fields.items) |item| result.fields.appendAssumeCapacity(try item.clone(allocator));
            return result;
        }

        fn release(self: *Storage) void {
            if (self.references.fetchSub(1, .acq_rel) != 1) return;
            const allocator = self.allocator;
            for (self.fields.items) |*item| item.deinit(allocator);
            self.fields.deinit(allocator);
            allocator.destroy(self);
        }

        fn sharesWith(self: *const Storage, allocator: Allocator) bool {
            if (self.allocator.vtable != allocator.vtable) return false;
            // The global allocator has no state, and its pointer is undefined.
            return allocator.vtable == std.heap.smp_allocator.vtable or self.allocator.ptr == allocator.ptr;
        }
    };

    /// Takes ownership of the type's structural storage.
    pub fn init(ty: Type) RecordValue {
        std.debug.assert(ty.kind == .record);
        return .{ .ty = ty };
    }

    pub fn deinit(self: *RecordValue, allocator: Allocator) void {
        self.ty.deinit(allocator);
        if (self.storage) |storage| storage.release();
        self.storage = null;
    }

    pub fn clone(self: RecordValue, allocator: Allocator) anyerror!RecordValue {
        var copied = RecordValue.init(try self.ty.clone(allocator));
        errdefer copied.deinit(allocator);
        const storage = self.storage orelse return copied;
        if (storage.sharesWith(allocator)) {
            _ = storage.references.fetchAdd(1, .monotonic);
            copied.storage = storage;
        } else copied.storage = try storage.copy(allocator, 0);
        return copied;
    }

    pub fn items(self: RecordValue) []const RecordFieldValue {
        return if (self.storage) |storage| storage.fields.items else &.{};
    }

    /// The fields for changing them in place, no longer shared with clones.
    pub fn mutableItems(self: *RecordValue, allocator: Allocator) ![]RecordFieldValue {
        if (self.storage == null) return &.{};
        return (try self.ownStorage(allocator, 0)).fields.items;
    }

    fn ownStorage(self: *RecordValue, allocator: Allocator, extra: usize) !*Storage {
        const shared = self.storage orelse {
            self.storage = try Storage.create(allocator, extra);
            return self.storage.?;
        };
        if (shared.references.load(.acquire) == 1) return shared;
        const own = try shared.copy(allocator, shared.fields.items.len + extra);
        shared.release();
        self.storage = own;
        return own;
    }

    pub fn field(self: RecordValue, name: []const u8) ?Value {
        for (self.items()) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.value;
        }
        return null;
    }

    /// Adds a field the record does not have. Takes ownership of its value on success.
    pub fn append(self: *RecordValue, allocator: Allocator, added: RecordFieldValue) !void {
        const storage = try self.ownStorage(allocator, 1);
        try storage.fields.append(allocator, added);
    }

    /// Sets or adds a field; the value is consumed even on failure. A null
    /// `explicit` keeps whether an existing field was written explicitly.
    pub fn put(self: *RecordValue, allocator: Allocator, name: []const u8, value: Value, explicit: ?bool) !void {
        var owned = value;
        errdefer owned.deinit(allocator);
        for (self.items(), 0..) |existing, index| {
            if (!std.mem.eql(u8, existing.name, name)) continue;
            const slot = &(try self.mutableItems(allocator))[index];
            slot.value.deinit(allocator);
            slot.value = owned;
            if (explicit) |flag| slot.explicit = flag;
            return;
        }
        try self.append(allocator, .{ .name = name, .value = owned, .explicit = explicit orelse true });
    }
};

/// A finite product of unplaced presentation inputs. Repeated values retain
/// separate positions; identities are allocated only when it is placed.
pub const GroupValue = struct {
    ty: Type,
    composition: language_type.GroupComposition = .overlay,
    gap: f32 = language_type.GroupComposition.default_gap,
    children: std.ArrayList(Value) = .empty,

    pub fn deinit(self: *GroupValue, allocator: Allocator) void {
        self.ty.deinit(allocator);
        for (self.children.items) |*child| child.deinit(allocator);
        self.children.deinit(allocator);
    }

    pub fn clone(self: GroupValue, allocator: Allocator) anyerror!GroupValue {
        var result = GroupValue{ .ty = try self.ty.clone(allocator), .composition = self.composition, .gap = self.gap };
        errdefer result.deinit(allocator);
        try result.children.ensureTotalCapacity(allocator, self.children.items.len);
        for (self.children.items) |child| result.children.appendAssumeCapacity(try child.clone(allocator));
        return result;
    }
};

/// Runtime values own selections, record fields, group children, paths and constraints.
/// Strings, nominal names and function identities are borrowed from module syntax,
/// document strings/content, or the evaluator's closure store. Those owners must
/// outlive every copy: clone copies or shares owned storage without extending borrows.
pub const Value = union(ValueTag) {
    none: void,
    document: NodeId,
    page: NodeId,
    object: NodeId,
    binding_ref: u32,
    selection: Selection,
    anchor: AnchorValue,
    dimension: DimensionValue,
    function: FunctionRef,
    string: []const u8,
    enum_case: EnumCaseValue,
    record: RecordValue,
    patch: PatchValue,
    group: GroupValue,
    path: Path,
    number: f32,
    boolean: bool,
    constraints: ConstraintSet,
    void: void,

    pub fn deinit(self: *Value, allocator: Allocator) void {
        switch (self.*) {
            .selection => |*selection| selection.deinit(allocator),
            .record => |*record| record.deinit(allocator),
            .patch => |*value| value.deinit(allocator),
            .group => |*group| group.deinit(allocator),
            .path => |*value| value.deinit(allocator),
            .constraints => |*constraints| constraints.deinit(allocator),
            else => {},
        }
    }

    pub fn clone(self: Value, allocator: Allocator) anyerror!Value {
        return switch (self) {
            .none => .{ .none = {} },
            .document => |id| .{ .document = id },
            .page => |id| .{ .page = id },
            .object => |id| .{ .object = id },
            .binding_ref => |id| .{ .binding_ref = id },
            .selection => |selection| .{ .selection = try selection.clone(allocator) },
            .anchor => |anchor| .{ .anchor = anchor },
            .dimension => |dimension| .{ .dimension = dimension },
            .function => |function| .{ .function = function },
            .string => |text| .{ .string = text },
            .enum_case => |enum_case| .{ .enum_case = enum_case },
            .record => |record| .{ .record = try record.clone(allocator) },
            .patch => |value| .{ .patch = try value.clone(allocator) },
            .group => |group| .{ .group = try group.clone(allocator) },
            .path => |value| .{ .path = try value.clone(allocator) },
            .number => |number| .{ .number = number },
            .boolean => |boolean| .{ .boolean = boolean },
            .constraints => |constraints| .{ .constraints = try constraints.clone(allocator) },
            .void => .{ .void = {} },
        };
    }

    pub fn presentationType(self: Value) ?Type {
        return switch (self) {
            .record => |record| record.ty,
            .group => |group| group.ty,
            else => null,
        };
    }
};

pub const TextStyle = struct {
    font_size: f32,
    line_height: f32,
    spacing_after: f32,
};

pub const DiagnosticPhase = enum {
    layout,
    validation,
    render,
};

pub const DiagnosticSeverity = enum {
    warning,
    @"error",
};

pub const LayoutConvergenceStage = enum {
    constraint_propagation,
    group_constraints,
    horizontal_groups,
    fallback_centering,
};

pub const Diagnostic = struct {
    phase: DiagnosticPhase,
    severity: DiagnosticSeverity,
    page_id: ?NodeId = null,
    node_id: ?NodeId = null,
    origin: ?SourceOrigin = null,
    data: Data,

    pub const Data = union(enum) {
        /// A report of a catalog code; `message` states what was checked.
        report: struct {
            code: catalog.Code,
            message: []const u8,
        },
        /// A parse error recovered into a hole. The code is the parser's
        /// error name, as the language server reports it for syntax holes.
        syntax_error: struct {
            code: []const u8,
            message: []const u8,
        },
        /// A message of `report_error` or `report_warning` in the program.
        user_report: struct {
            message: []const u8,
        },
        asset_not_found: struct {
            requested_path: []const u8,
            resolved_path: []const u8,
        },
        asset_invalid: struct {
            reason: []const u8,
        },
        render_failed: struct {
            reason: []const u8,
            /// The catalog code of the failure that stopped drawing.
            cause_code: ?catalog.Code = null,
            /// The name of an internal error without a catalog code, kept
            /// for bug reports. Static; never owned.
            cause: ?[]const u8 = null,
        },
        recursive_function: struct {
            function_name: []const u8,
        },
        page_overflow: struct {
            overflow_left: f32,
            overflow_right: f32,
            overflow_top: f32,
            overflow_bottom: f32,
        },
        content_overflow: struct {
            required_width: f32,
            frame_width: f32,
            overflow_width: f32,
            required_height: f32,
            frame_height: f32,
            overflow_height: f32,
        },
        layout_nonconvergence: struct {
            axis: Axis,
            stage: LayoutConvergenceStage,
            iterations: usize,
            limit: usize,
            constraint: ?Constraint = null,
        },
        /// A constraint the solver could not satisfy. Its constraints borrow
        /// their origins from the evaluated source generation.
        constraint_failure: ConstraintFailure,
    };

    /// The code a diagnostic carries as text: its catalog code, or the
    /// parser's error name for a syntax error.
    pub fn code(self: Diagnostic) []const u8 {
        return switch (self.data) {
            .syntax_error => |data| data.code,
            else => catalog.name(self.catalogCode().?),
        };
    }

    /// The catalog code of a diagnostic; null for a syntax error.
    pub fn catalogCode(self: Diagnostic) ?catalog.Code {
        return switch (self.data) {
            .report => |data| data.code,
            .syntax_error => null,
            .user_report => .UserReport,
            .asset_not_found => .AssetNotFound,
            .asset_invalid => .InvalidAsset,
            .render_failed => .RenderFailed,
            .recursive_function => .RecursiveFunction,
            .page_overflow => .PageOverflow,
            .content_overflow => .FrameTooSmall,
            .layout_nonconvergence => .LayoutDidNotConverge,
            .constraint_failure => |failure| failure.code(),
        };
    }

    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        if (self.origin) |origin| origin.deinit(allocator);
        switch (self.data) {
            .report => |data| allocator.free(data.message),
            .syntax_error => |data| allocator.free(data.message),
            .user_report => |data| allocator.free(data.message),
            .asset_not_found => |data| {
                allocator.free(data.requested_path);
                allocator.free(data.resolved_path);
            },
            .asset_invalid => |data| allocator.free(data.reason),
            .render_failed => |data| allocator.free(data.reason),
            .constraint_failure => |*failure| failure.deinit(allocator),
            else => {},
        }
    }

    pub fn clone(self: Diagnostic, allocator: Allocator) !Diagnostic {
        var cloned = Diagnostic{
            .phase = self.phase,
            .severity = self.severity,
            .page_id = self.page_id,
            .node_id = self.node_id,
            .origin = if (self.origin) |origin| try origin.clone(allocator) else null,
            .data = undefined,
        };
        errdefer if (cloned.origin) |origin| origin.deinit(allocator);
        cloned.data = try cloneDiagnosticData(allocator, self.data);
        return cloned;
    }
};

fn cloneDiagnosticData(allocator: Allocator, data: Diagnostic.Data) !Diagnostic.Data {
    return switch (data) {
        .report => |value| .{
            .report = .{ .code = value.code, .message = try allocator.dupe(u8, value.message) },
        },
        .syntax_error => |value| .{
            .syntax_error = .{ .code = value.code, .message = try allocator.dupe(u8, value.message) },
        },
        .user_report => |value| .{
            .user_report = .{ .message = try allocator.dupe(u8, value.message) },
        },
        .asset_not_found => |value| blk: {
            const requested_path = try allocator.dupe(u8, value.requested_path);
            errdefer allocator.free(requested_path);
            const resolved_path = try allocator.dupe(u8, value.resolved_path);
            break :blk .{
                .asset_not_found = .{
                    .requested_path = requested_path,
                    .resolved_path = resolved_path,
                },
            };
        },
        .asset_invalid => |value| .{
            .asset_invalid = .{
                .reason = try allocator.dupe(u8, value.reason),
            },
        },
        .render_failed => |value| .{
            .render_failed = .{
                .reason = try allocator.dupe(u8, value.reason),
                .cause_code = value.cause_code,
                .cause = value.cause,
            },
        },
        .recursive_function => |value| .{ .recursive_function = value },
        .page_overflow => |value| .{ .page_overflow = value },
        .content_overflow => |value| .{ .content_overflow = value },
        .layout_nonconvergence => |value| .{ .layout_nonconvergence = value },
        .constraint_failure => |value| .{ .constraint_failure = try value.clone(allocator) },
    };
}

pub fn nodeField(node: *const Node, key: []const u8) ?Value {
    if (node.placement) |placement| {
        if (placement.display == .native) {
            const style = placement.renderValue().record.field("style") orelse return null;
            if (style != .record) return null;
            return switch (placement.display.native) {
                .shape => if (style.record.field(key)) |field| field else placement.renderValue().record.field(key),
                .text => if (std.mem.eql(u8, key, "content") or std.mem.eql(u8, key, "code") or std.mem.eql(u8, key, "semantics"))
                    placement.renderValue().record.field(key)
                else
                    style.record.field(key),
                .image => if (std.mem.eql(u8, key, "image_source")) placement.renderValue().record.field("source") else if (std.mem.eql(u8, key, "image")) style else style.record.field(key),
            };
        }
    }
    for (node.fields.items) |field| {
        if (std.mem.eql(u8, field.key, key)) return field.value;
    }
    return null;
}

pub fn nodeContent(node: *const Node) ?[]const u8 {
    if (node.placement) |placement| {
        if (placement.display == .native) return switch (placement.display.native) {
            .text => nodeTextContent(node).?.field("source").?.string,
            .image => nodeImageSource(node).?.field("source").?.string,
            .shape => "",
        };
    }
    return null;
}

pub fn nodeDisplayContent(node: *const Node) []const u8 {
    return nodeContent(node) orelse "";
}

pub const TextContentKind = enum { text, code };
pub const ImageSourceKind = enum { file, pdf, icon, latex };

pub fn nodeTextContent(node: *const Node) ?RecordValue {
    const placement = node.placement orelse return null;
    if (placement.display != .native or placement.display.native != .text) return null;
    const value = placement.renderValue().record.field("content") orelse return null;
    return if (value == .record) value.record else null;
}

pub fn nodeTextContentKind(node: *const Node) ?TextContentKind {
    const content = nodeTextContent(node) orelse return null;
    const kind = content.field("kind") orelse return null;
    return if (kind == .enum_case) std.meta.stringToEnum(TextContentKind, kind.enum_case.case_name) else null;
}

pub fn nodeImageSource(node: *const Node) ?RecordValue {
    const placement = node.placement orelse return null;
    if (placement.display != .native or placement.display.native != .image) return null;
    const value = placement.renderValue().record.field("source") orelse return null;
    return if (value == .record) value.record else null;
}

pub fn nodeImageSourceKind(node: *const Node) ?ImageSourceKind {
    const input = nodeImageSource(node) orelse return null;
    const kind = input.field("kind") orelse return null;
    return if (kind == .enum_case) std.meta.stringToEnum(ImageSourceKind, kind.enum_case.case_name) else null;
}

pub fn nodePayloadKind(node: *const Node) ?PayloadKind {
    const placement = node.placement orelse return null;
    if (placement.display != .native) return null;
    return switch (placement.display.native) {
        .text, .shape => .text,
        .image => switch (nodeImageSourceKind(node) orelse return null) {
            .file => .image_ref,
            .pdf => .pdf_ref,
            .icon => .text,
            .latex => .latex,
        },
    };
}

pub const Query = struct {
    input: ValueTag,
    name: []const u8,
    op: Op,

    pub const Op = union(enum) {
        self_placement: void,
        previous_page: void,
        document_pages: void,
    };

    pub fn selfPlacement() Query {
        return .{
            .input = .object,
            .name = "self-placement",
            .op = .{ .self_placement = {} },
        };
    }

    pub fn previousPage() Query {
        return .{
            .input = .page,
            .name = "previous-page",
            .op = .{ .previous_page = {} },
        };
    }

    pub fn documentPages() Query {
        return .{
            .input = .document,
            .name = "document-pages",
            .op = .{ .document_pages = {} },
        };
    }
};

/// Expanded displays and input groups own the bounds of their children.
pub fn isGroupNode(node: *const Node) bool {
    if (node.placement) |placement| return placement.display == .expanded or placement.display == .group;
    return false;
}
