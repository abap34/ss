const std = @import("std");
const ast = @import("ast");
const core = @import("core");
const utils = @import("utils");

const interp = @import("interp.zig");
const access = interp.access;
const captures = @import("captures.zig");
const resource_index = @import("resource_index.zig");
const semantic_env = @import("../language/env.zig");
const declarations = @import("core").declarations;

const SemanticEnv = semantic_env.SemanticEnv;

/// A page block of the graph. Its document page is registered before
/// evaluation, in document order.
pub const Page = struct {
    module_id: core.SourceModuleId,
    index: usize,
    name: []const u8,
    span: ast.Span,
    source_order: usize,
    node: ?core.NodeId = null,
};

pub const ExecutionUnit = struct {
    module_id: core.SourceModuleId,
    source: []const u8,
    path: []const u8,
    source_order: usize,
    span: ast.Span,
    summary: access.AccessSummary,
    stage_label: ?[]const u8 = null,
    kind: Kind,

    pub const Kind = union(enum) {
        drawing: struct { producer: usize, key: u64 },
        display: struct {
            producer: usize,
            call_id: u64,
            plan: usize,
            step: usize,
        },
        document_statement: struct {
            stmt: ast.Statement,
            index: usize,
        },
        page_statement: struct {
            stmt: ast.Statement,
            page: access.PageId,
            index: usize,
        },
    };

    pub fn deinit(self: *ExecutionUnit) void {
        self.summary.deinit();
    }
};

pub const DependencyEdge = struct {
    from: usize,
    to: usize,
    reason: enum { resource, display_input } = .resource,
};

pub const ExecutionGraph = struct {
    allocator: std.mem.Allocator,
    // Borrowed from the document whose source generation defines this graph.
    declarations: *const declarations.DeclarationIndex,
    captures: captures.Index,
    // Computed resource names must outlive every analyzer and summary cache.
    resource_strings: std.heap.ArenaAllocator,
    units: std.ArrayList(ExecutionUnit),
    edges: std.ArrayList(DependencyEdge),
    order: []usize,
    pages: std.ArrayList(Page) = .empty,
    /// The document and page blocks, in document order.
    blocks: std.ArrayList(interp.Block) = .empty,

    /// Reads declarations and source modules and appends diagnostics; it
    /// does not change the document. The returned graph borrows this source
    /// generation.
    pub fn build(
        allocator: std.mem.Allocator,
        state: *core.DocumentState,
        declaration_index: *const declarations.DeclarationIndex,
    ) !ExecutionGraph {
        var graph = ExecutionGraph{
            .allocator = allocator,
            .declarations = declaration_index,
            .captures = captures.Index.init(allocator),
            .resource_strings = std.heap.ArenaAllocator.init(allocator),
            .units = .empty,
            .edges = .empty,
            .order = &.{},
        };
        errdefer graph.deinit();

        var builder = GraphBuilder{
            .allocator = allocator,
            .state = state,
            .graph = &graph,
            .source_order = 0,
        };
        defer builder.blocks.deinit(allocator);
        try builder.collectBlocks(state.projectModule());
        for (builder.blocks.items) |block| try graph.blocks.append(allocator, block.block);
        const sema = SemanticEnv.init(state, declaration_index, &state.functions);
        const roots = try interp.analyzeRoots(allocator, state, &sema, graph.blocks.items, .{
            .allocator = allocator,
            .strings = graph.resource_strings.allocator(),
        });
        defer {
            for (roots.statements) |summaries| allocator.free(summaries);
            allocator.free(roots.statements);
        }
        // Units take ownership of the summaries; release those not yet moved.
        var moved = Moved{};
        errdefer for (roots.statements[moved.block..], moved.block..) |summaries, index| {
            for (summaries[if (index == moved.block) moved.statement else 0..]) |*summary| summary.deinit();
        };
        while (moved.block < roots.statements.len) : (moved.block += 1) {
            moved.statement = 0;
            try builder.appendBlockUnits(builder.blocks.items[moved.block], roots.statements[moved.block], &moved.statement);
        }
        try graph.appendDisplayUnits(state);
        try graph.appendDrawingUnits(state);
        try validateExecutionUnits(state, graph.units.items);
        try buildDependencyEdges(allocator, graph.units.items, &graph.edges);
        var cycle = std.ArrayList(usize).empty;
        defer cycle.deinit(allocator);
        graph.order = scheduleFromEdges(allocator, graph.units.items, graph.edges.items, &cycle) catch |err| {
            if (err == error.ExecutionDependencyCycle) try addCycleDiagnostic(allocator, state, graph.units.items, graph.edges.items, cycle.items);
            return err;
        };
        return graph;
    }

    fn appendDisplayUnits(self: *ExecutionGraph, state: *core.DocumentState) !void {
        const source_count = self.units.items.len;
        for (0..source_count) |producer| {
            const source = self.units.items[producer];
            for (source.summary.placements.items) |definition| {
                const plan_index = state.displays.call_targets.get(definition.call_id).?;
                const plan = state.displays.plans.items[plan_index];
                const first_unit = self.units.items.len;
                for (plan.steps.items, 0..) |step, index| {
                    var summary = try definition.steps.items[index].clone(self.allocator);
                    var moved = false;
                    errdefer if (!moved) summary.deinit();
                    summary.writes_layout_input = step.target != .group;
                    for (step.children.items) |child_index| {
                        const child = plan.steps.items[child_index];
                        const resource = access.Resource{ .objects = .{
                            .input_type = child.input,
                            .placement = .exact(definition.call_id, child.path),
                            .page_scope = definition.page_scope,
                        } };
                        if (step.target == .group) {
                            // Registering a value also registers its complete
                            // group structure. Only user displays create later
                            // structure, in their own execution unit.
                            var ancestor = step.parent;
                            while (ancestor) |parent| {
                                if (plan.steps.items[parent].target != .group) break;
                                ancestor = plan.steps.items[parent].parent;
                            }
                            const registration = if (ancestor) |parent| first_unit + parent else producer;
                            try self.units.items[registration].summary.addWrite(resource);
                        } else {
                            try summary.addWrite(resource);
                        }
                    }
                    const module_id = switch (step.target) {
                        .native, .group => source.module_id,
                        .function => |key| key.module_id,
                    };
                    const module = state.moduleById(module_id).?;
                    const span = switch (step.target) {
                        .native, .group => source.span,
                        .function => |key| state.functions.get(key).?.span,
                    };
                    const unit = self.units.items.len;
                    try self.units.append(self.allocator, .{
                        .module_id = module_id,
                        .source = module.source,
                        .path = module.originPath(),
                        .source_order = source.source_order,
                        .stage_label = source.stage_label,
                        .span = span,
                        .summary = summary,
                        .kind = .{ .display = .{ .producer = producer, .call_id = definition.call_id, .plan = plan_index, .step = index } },
                    });
                    moved = true;
                    try self.edges.append(self.allocator, .{
                        .from = if (step.parent) |parent| first_unit + parent else producer,
                        .to = unit,
                        .reason = .display_input,
                    });
                }
            }
        }
    }

    fn appendDrawingUnits(self: *ExecutionGraph, state: *const core.DocumentState) !void {
        const count = self.units.items.len;
        for (0..count) |producer| {
            // Appending units can move the backing array; copy the source first.
            const source = self.units.items[producer];
            for (source.summary.drawings.items) |drawing| {
                var summary = try drawing.condition.clone(self.allocator);
                var moved = false;
                errdefer if (!moved) summary.deinit();
                const index = self.units.items.len;
                const module = if (drawing.origin.path) |path| state.moduleByPathOrSpec(path) else null;
                try self.units.append(self.allocator, .{
                    .module_id = if (module) |value| value.id else source.module_id,
                    .source = if (module) |value| value.source else source.source,
                    .path = drawing.origin.path orelse source.path,
                    .source_order = source.source_order,
                    .stage_label = source.stage_label,
                    .span = drawing.origin.span orelse source.span,
                    .summary = summary,
                    .kind = .{ .drawing = .{ .producer = producer, .key = drawing.key } },
                });
                moved = true;
                try self.edges.append(self.allocator, .{ .from = producer, .to = index });
            }
        }
    }

    /// Register each page block's document page and source, in document
    /// order, before evaluation.
    pub fn registerPages(self: *ExecutionGraph, state: *core.DocumentState) !void {
        for (self.pages.items) |*page| {
            if (page.node != null) continue;
            const module = state.moduleById(page.module_id).?;
            const previous_cursor = state.graph.composition_cursor;
            state.graph.composition_cursor = .{ .source_order = page.source_order };
            defer state.graph.composition_cursor = previous_cursor;
            const node = try state.addPage(page.name);
            try state.addPageSource(node, module.id, module.originPath(), page.span);
            page.node = node;
        }
        for (state.modules.entries.items) |module| try self.captures.collectModule(module.syntax);
        for (state.instantiations.entries.items) |instance| try self.captures.collectFunction(instance.declaration);
        for (state.type_instances.entries.items) |instance| try self.captures.collectRecord(instance.declaration);
    }

    /// The document page of a page block, once registered.
    pub fn pageNode(self: *const ExecutionGraph, page: access.PageId) core.NodeId {
        return self.pages.items[page].node.?;
    }

    pub fn deinit(self: *ExecutionGraph) void {
        self.blocks.deinit(self.allocator);
        self.pages.deinit(self.allocator);
        self.captures.deinit();
        self.allocator.free(self.order);
        self.edges.deinit(self.allocator);
        for (self.units.items) |*unit| unit.deinit();
        self.units.deinit(self.allocator);
        self.resource_strings.deinit();
    }
};

const GraphBuilder = struct {
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    graph: *ExecutionGraph,
    source_order: usize,

    // Identify all pages before interpreting any initializer: a reference
    // may name a placement in a module or page appearing later.
    blocks: std.ArrayList(Block) = .empty,
    const Block = struct {
        block: interp.Block,
        statement_start: usize,
        source_order: usize,
        stage_label: ?[]const u8 = null,
    };

    /// Imported modules bind names only; checking rejects page and
    /// document blocks in them, so only the project's blocks run.
    fn collectBlocks(self: *GraphBuilder, module: *const core.SourceModule) !void {
        if (module.syntax.top_level_items.items.len == 0) {
            try self.queueDocument(module, 0, module.syntax.document_statements.items.len);
            for (0..module.syntax.pages.items.len) |index| try self.queuePage(module, index);
            return;
        }

        for (module.syntax.top_level_items.items) |item| {
            switch (item) {
                .import => {},
                .document => |document_index| {
                    if (document_index >= module.syntax.document_blocks.items.len) continue;
                    const block = module.syntax.document_blocks.items[document_index];
                    try self.queueDocument(module, block.statement_start, block.statement_count);
                },
                .page => |page_index| {
                    if (page_index >= module.syntax.pages.items.len) continue;
                    try self.queuePage(module, page_index);
                },
            }
        }
    }

    fn queueDocument(self: *GraphBuilder, module: *const core.SourceModule, start: usize, count: usize) !void {
        const statements = module.syntax.document_statements.items[start..][0..count];
        try self.blocks.append(self.allocator, .{ .block = .{ .module = module, .statements = statements }, .statement_start = start, .source_order = self.source_order });
        self.source_order += count;
    }

    fn queuePage(self: *GraphBuilder, module: *const core.SourceModule, index: usize) !void {
        const page = module.syntax.pages.items[index];
        // Reserve a position even for empty static pages.
        const id: access.PageId = @intCast(self.graph.pages.items.len);
        try self.graph.pages.append(self.allocator, .{
            .module_id = module.id,
            .index = index,
            .name = page.name,
            .span = page.span,
            .source_order = self.source_order,
        });
        self.source_order += 1;
        try self.blocks.append(self.allocator, .{
            .block = .{ .module = module, .statements = page.statements.items, .page = id, .page_index = index },
            .statement_start = 0,
            .source_order = self.source_order,
            .stage_label = if (page.stage_index != null) page.name else null,
        });
        self.source_order += page.statements.items.len;
    }

    /// One execution unit per statement, owning the statement's summary.
    fn appendBlockUnits(self: *GraphBuilder, block: Block, summaries: []access.AccessSummary, moved: *usize) !void {
        const module = block.block.module;
        for (block.block.statements, summaries, 0..) |stmt, summary, i| {
            try self.graph.units.append(self.allocator, .{
                .module_id = module.id,
                .source = module.source,
                .path = module.originPath(),
                .source_order = block.source_order + i,
                .span = stmt.span,
                .summary = summary,
                .stage_label = block.stage_label,
                .kind = if (block.block.page) |page| .{ .page_statement = .{ .stmt = stmt, .index = i, .page = page } } else .{ .document_statement = .{ .stmt = stmt, .index = block.statement_start + i } },
            });
            moved.* += 1;
        }
    }
};

const Moved = struct { block: usize = 0, statement: usize = 0 };

fn validateExecutionUnits(state: *core.DocumentState, units: []const ExecutionUnit) !void {
    for (units) |unit| {
        if (unit.summary.invalid_drawing_condition) |source_origin| {
            var origin = source_origin;
            origin.label = unit.stage_label;
            try state.addValidationDiagnostic(.@"error", null, null, origin, .{
                .user_report = .{ .code = "DrawingConditionHasEffects", .message = try state.allocator.dupe(u8, "A show condition must only read values. Move placement creation, property changes, and constraints into the show body.") },
            });
            return error.DrawingConditionHasEffects;
        }
        if (unit.summary.invalid_selection_mutation) {
            const message = "callbacks must not add placements or pages to the selection being iterated";
            try addUnitErrorDiagnostic(state, unit, "InvalidSelectionMutation", message);
            return error.InvalidSelectionMutation;
        }
    }
}

fn buildDependencyEdges(allocator: std.mem.Allocator, units: []const ExecutionUnit, edges: *std.ArrayList(DependencyEdge)) !void {
    var edge_index = EdgeIndex.init(allocator);
    defer edge_index.deinit();
    for (edges.items, 0..) |edge, index| try edge_index.put(.{ .from = edge.from, .to = edge.to }, index);

    var writer_index = resource_index.ResourceWriterIndex.init(allocator);
    defer writer_index.deinit();
    const Setting = @import("defined_settings.zig").Key;
    // The first unit, in source order, that definitely defines each page setting.
    var present = std.HashMap(Setting, usize, Setting.Context, std.hash_map.default_max_load_percentage).init(allocator);
    defer present.deinit();
    for (units, 0..) |writer, unit_index| {
        for (writer.summary.defined_settings.entries.items) |fact| {
            if (fact.key.page == null or !fact.present) continue;
            const entry = try present.getOrPut(fact.key);
            if (!entry.found_existing or before(units, unit_index, entry.value_ptr.*)) entry.value_ptr.* = unit_index;
        }
        for (writer.summary.writes.items) |write| try writer_index.addWrite(unit_index, write);
    }

    // Writes of a setting take effect in source order: a later write
    // replaces an earlier one or, like `theme(with { … })`, reads and
    // updates it.
    for (units, 0..) |writer, unit_index| {
        for (writer.summary.writes.items) |write| {
            if (write != .property) continue;
            var visitor = WriteOrderVisitor{
                .allocator = allocator,
                .units = units,
                .later = unit_index,
                .edges = edges,
                .edge_index = &edge_index,
            };
            try writer_index.forEachCandidate(write, &visitor);
        }
    }

    for (units, 0..) |reader, reader_index| {
        if (reader.summary.reads.items.len == 0) continue;
        for (reader.summary.reads.items) |read| {
            if (read == .property) if (read.property.unless_defined_on) |page| {
                if (read.property.key.displayName()) |name| if (definedOnPage(&present, units, reader_index, page, name)) continue;
            };
            var visitor = EdgeVisitor{
                .allocator = allocator,
                .units = units,
                .read = read,
                .reader_index = reader_index,
                .needs_own_write = reader.summary.needsOwnWrite(read),
                .edges = edges,
                .edge_index = &edge_index,
            };
            try writer_index.forEachCandidate(read, &visitor);
        }
    }
}

/// Whether unit `a` precedes unit `b` in source order.
fn before(units: []const ExecutionUnit, a: usize, b: usize) bool {
    if (units[a].source_order != units[b].source_order) return units[a].source_order < units[b].source_order;
    return a < b;
}

/// Whether a unit writes a setting that overlaps `resource`.
fn writesSetting(summary: access.AccessSummary, resource: access.Resource) bool {
    for (summary.writes.items) |write| {
        if (write == .property and write.intersects(resource)) return true;
    }
    return false;
}

/// Whether the reader can rely on the page to define the setting at `name`
/// or at an enclosing path. A reader that writes the setting itself reads it
/// before its own write, so only an earlier definition counts.
fn definedOnPage(present: anytype, units: []const ExecutionUnit, reader: usize, page: access.PageId, name: []const u8) bool {
    const own: access.Resource = .{ .property = .{ .owner = .{ .page = page }, .key = .{ .named = name } } };
    const updates = writesSetting(units[reader].summary, own);
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, name, start, '.') orelse name.len;
        if (present.get(.{ .page = page, .name = name[0..end] })) |definer| {
            if (!updates or before(units, definer, reader)) return true;
        }
        if (end == name.len) return false;
        start = end + 1;
    }
}

const EdgeKey = struct {
    from: usize,
    to: usize,
};

const EdgeKeyContext = struct {
    pub fn hash(_: EdgeKeyContext, key: EdgeKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.from));
        hasher.update(std.mem.asBytes(&key.to));
        return hasher.final();
    }

    pub fn eql(_: EdgeKeyContext, left: EdgeKey, right: EdgeKey) bool {
        return left.from == right.from and left.to == right.to;
    }
};

const EdgeIndex = std.HashMap(EdgeKey, usize, EdgeKeyContext, std.hash_map.default_max_load_percentage);

const EdgeVisitor = struct {
    allocator: std.mem.Allocator,
    units: []const ExecutionUnit,
    read: access.Resource,
    reader_index: usize,
    needs_own_write: bool,
    edges: *std.ArrayList(DependencyEdge),
    edge_index: *EdgeIndex,

    pub fn visit(self: *EdgeVisitor, entry: resource_index.WriteEntry) !void {
        if (entry.unit_index == self.reader_index) {
            // A unit reads a setting before its own later write of it.
            if (!self.needs_own_write or entry.resource == .property) return;
        } else if (entry.resource == .property and
            writesSetting(self.units[self.reader_index].summary, entry.resource) and
            before(self.units, self.reader_index, entry.unit_index))
        {
            // A later write of a setting this unit also writes applies after it.
            return;
        }
        if (entry.resource.intersects(self.read)) {
            try addDependencyEdge(self.allocator, self.edges, self.edge_index, entry.unit_index, self.reader_index);
        }
    }
};

/// Orders each earlier write of an overlapping setting before `later`.
const WriteOrderVisitor = struct {
    allocator: std.mem.Allocator,
    units: []const ExecutionUnit,
    later: usize,
    edges: *std.ArrayList(DependencyEdge),
    edge_index: *EdgeIndex,

    pub fn visit(self: *WriteOrderVisitor, entry: resource_index.WriteEntry) !void {
        if (entry.unit_index == self.later or !before(self.units, entry.unit_index, self.later)) return;
        try addDependencyEdge(self.allocator, self.edges, self.edge_index, entry.unit_index, self.later);
    }
};

fn scheduleFromEdges(
    allocator: std.mem.Allocator,
    units: []const ExecutionUnit,
    edges: []const DependencyEdge,
    cycle: *std.ArrayList(usize),
) ![]usize {
    const count = units.len;
    const indegree = try allocator.alloc(usize, count);
    defer allocator.free(indegree);
    @memset(indegree, 0);

    for (edges) |edge| indegree[edge.to] += 1;
    const adjacency = try buildAdjacency(allocator, count, edges);
    defer adjacency.deinit(allocator);

    var done = try allocator.alloc(bool, count);
    defer allocator.free(done);
    @memset(done, false);

    var ready = ReadyQueue.init(allocator, units);
    defer ready.deinit();
    for (indegree, 0..) |degree, index| {
        if (degree == 0) try ready.push(index);
    }

    var out = try allocator.alloc(usize, count);
    errdefer allocator.free(out);
    var produced: usize = 0;
    while (ready.pop()) |next| {
        done[next] = true;
        out[produced] = next;
        produced += 1;
        for (adjacency.neighbors(next)) |to| {
            std.debug.assert(indegree[to] > 0);
            indegree[to] -= 1;
            if (indegree[to] == 0) try ready.push(to);
        }
    }
    if (produced != count) {
        try findCycle(allocator, adjacency, done, cycle);
        return error.ExecutionDependencyCycle;
    }
    return out;
}

// An unfinished unit can be downstream of a cycle. Recover an actual closed
// path instead of treating every unit left by Kahn's algorithm as cyclic.
// Use an explicit stack so long dependency chains cannot exhaust the call stack.
fn findCycle(allocator: std.mem.Allocator, adjacency: Adjacency, done: []const bool, cycle: *std.ArrayList(usize)) !void {
    const Visit = enum { unseen, active, finished };
    const visits = try allocator.alloc(Visit, done.len);
    defer allocator.free(visits);
    for (done, visits) |is_done, *visit| visit.* = if (is_done) .finished else .unseen;
    const Frame = struct { unit: usize, cursor: usize = 0 };
    var stack = std.ArrayList(Frame).empty;
    defer stack.deinit(allocator);
    for (0..done.len) |root| {
        if (visits[root] != .unseen) continue;
        visits[root] = .active;
        try stack.append(allocator, .{ .unit = root });
        while (stack.items.len != 0) {
            const frame = &stack.items[stack.items.len - 1];
            const neighbors = adjacency.neighbors(frame.unit);
            if (frame.cursor == neighbors.len) {
                visits[frame.unit] = .finished;
                _ = stack.pop();
                continue;
            }
            const next = neighbors[frame.cursor];
            frame.cursor += 1;
            switch (visits[next]) {
                .finished => {},
                .unseen => {
                    visits[next] = .active;
                    try stack.append(allocator, .{ .unit = next });
                },
                .active => {
                    var in_cycle = false;
                    for (stack.items) |entry| {
                        if (entry.unit == next) in_cycle = true;
                        if (in_cycle) try cycle.append(allocator, entry.unit);
                    }
                    std.debug.assert(cycle.items.len != 0);
                    return;
                },
            }
        }
    }
    unreachable; // A finite graph left unfinished by Kahn's algorithm has a cycle.
}

fn addCycleDiagnostic(allocator: std.mem.Allocator, state: *core.DocumentState, units: []const ExecutionUnit, edges: []const DependencyEdge, cycle: []const usize) !void {
    std.debug.assert(cycle.len != 0);
    var first: usize = 0;
    for (cycle, 0..) |unit, index| {
        if (units[unit].source_order < units[cycle[first]].source_order) first = index;
    }
    var message = std.ArrayList(u8).empty;
    defer message.deinit(allocator);
    try message.appendSlice(allocator, "document evaluation dependencies contain a cycle:");
    for (0..cycle.len) |offset| {
        const from_index = cycle[(first + offset) % cycle.len];
        const to_index = cycle[(first + offset + 1) % cycle.len];
        const from = units[from_index];
        const to = units[to_index];
        const location = try std.fmt.allocPrint(allocator, "\n  {s}:bytes:{d}-{d} -> {s}:bytes:{d}-{d} via ", .{
            from.path, from.span.start, from.span.end, to.path, to.span.start, to.span.end,
        });
        defer allocator.free(location);
        try message.appendSlice(allocator, location);
        const reason = for (edges) |edge| {
            if (edge.from == from_index and edge.to == to_index) break edge.reason;
        } else unreachable; // The cycle is recovered from these edges.
        switch (reason) {
            .resource => try appendDependencyReason(allocator, &message, from.summary, to.summary, from_index == to_index),
            .display_input => try message.appendSlice(allocator, "display expansion input"),
        }
    }
    try addUnitErrorDiagnostic(state, units[cycle[first]], "ExecutionDependencyCycle", message.items);
}

fn appendDependencyReason(allocator: std.mem.Allocator, out: *std.ArrayList(u8), writer: access.AccessSummary, reader: access.AccessSummary, same_unit: bool) !void {
    for (writer.writes.items) |write| {
        for (reader.reads.items) |read| {
            if (!write.intersects(read) or (same_unit and !reader.needsOwnWrite(read))) continue;
            try access.appendResource(allocator, out, write, .{});
            if (!write.eql(read)) {
                try out.appendSlice(allocator, " (read as ");
                try access.appendResource(allocator, out, read, .{});
                try out.append(allocator, ')');
            }
            return;
        }
    }
    unreachable; // Resource edges come from an intersecting write/read pair.
}

const Adjacency = struct {
    offsets: []usize,
    targets: []usize,

    fn deinit(self: Adjacency, allocator: std.mem.Allocator) void {
        allocator.free(self.offsets);
        allocator.free(self.targets);
    }

    fn neighbors(self: Adjacency, unit_index: usize) []const usize {
        return self.targets[self.offsets[unit_index]..self.offsets[unit_index + 1]];
    }
};

const ReadyQueue = struct {
    allocator: std.mem.Allocator,
    units: []const ExecutionUnit,
    heap: std.ArrayList(usize),

    fn init(allocator: std.mem.Allocator, units: []const ExecutionUnit) ReadyQueue {
        return .{
            .allocator = allocator,
            .units = units,
            .heap = .empty,
        };
    }

    fn deinit(self: *ReadyQueue) void {
        self.heap.deinit(self.allocator);
    }

    fn push(self: *ReadyQueue, unit_index: usize) !void {
        try self.heap.append(self.allocator, unit_index);
        self.siftUp(self.heap.items.len - 1);
    }

    fn pop(self: *ReadyQueue) ?usize {
        if (self.heap.items.len == 0) return null;
        const result = self.heap.items[0];
        const last = self.heap.pop().?;
        if (self.heap.items.len != 0) {
            self.heap.items[0] = last;
            self.siftDown(0);
        }
        return result;
    }

    fn siftUp(self: *ReadyQueue, start: usize) void {
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!self.before(self.heap.items[index], self.heap.items[parent])) break;
            std.mem.swap(usize, &self.heap.items[index], &self.heap.items[parent]);
            index = parent;
        }
    }

    fn siftDown(self: *ReadyQueue, start: usize) void {
        var index = start;
        while (true) {
            const left = index * 2 + 1;
            if (left >= self.heap.items.len) break;
            const right = left + 1;
            var child = left;
            if (right < self.heap.items.len and self.before(self.heap.items[right], self.heap.items[left])) {
                child = right;
            }
            if (!self.before(self.heap.items[child], self.heap.items[index])) break;
            std.mem.swap(usize, &self.heap.items[index], &self.heap.items[child]);
            index = child;
        }
    }

    fn before(self: *const ReadyQueue, left: usize, right: usize) bool {
        const left_order = self.units[left].source_order;
        const right_order = self.units[right].source_order;
        if (left_order != right_order) return left_order < right_order;
        return left < right;
    }
};

fn buildAdjacency(allocator: std.mem.Allocator, unit_count: usize, edges: []const DependencyEdge) !Adjacency {
    var offsets = try allocator.alloc(usize, unit_count + 1);
    errdefer allocator.free(offsets);
    @memset(offsets, 0);

    for (edges) |edge| offsets[edge.from + 1] += 1;
    for (offsets[1..], 1..) |*offset, index| {
        offset.* += offsets[index - 1];
    }

    const targets = try allocator.alloc(usize, edges.len);
    errdefer allocator.free(targets);
    const cursor = try allocator.dupe(usize, offsets[0..unit_count]);
    defer allocator.free(cursor);
    for (edges) |edge| {
        targets[cursor[edge.from]] = edge.to;
        cursor[edge.from] += 1;
    }
    return .{ .offsets = offsets, .targets = targets };
}

fn addDependencyEdge(
    allocator: std.mem.Allocator,
    edges: *std.ArrayList(DependencyEdge),
    edge_index: *EdgeIndex,
    from: usize,
    to: usize,
) !void {
    const key = EdgeKey{ .from = from, .to = to };
    const gop = try edge_index.getOrPut(key);
    if (gop.found_existing) return;
    errdefer _ = edge_index.remove(key);
    const edge_pos = edges.items.len;
    try edges.append(allocator, .{
        .from = from,
        .to = to,
    });
    errdefer edges.items.len -= 1;
    gop.value_ptr.* = edge_pos;
}

pub fn executionGraphJson(allocator: std.mem.Allocator, state: *const core.DocumentState, graph: *const ExecutionGraph) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);

    var root = try utils.json.Object.beginBuffer(allocator, &buffer);
    try root.intField("schema", 1);
    try root.stringField("kind", "ss-schedule-trace");
    try root.stringField("entry_path", state.projectPath());

    var units = try root.arrayField("units");
    for (graph.units.items, 0..) |unit, index| {
        var item = try units.objectItem();
        try item.intField("id", index);
        try item.intField("source_order", unit.source_order);
        try item.intField("module_id", unit.module_id);
        try item.stringField("path", unit.path);
        try writeScheduleSpan(&item, unit.span);
        switch (unit.kind) {
            .drawing => |data| {
                try item.stringField("kind", "drawing_condition");
                try item.intField("producer", data.producer);
            },
            .display => |data| {
                try item.stringField("kind", "display");
                try item.intField("producer", data.producer);
                try item.intField("call_id", data.call_id);
                try item.intField("display_step", data.step);
            },
            .document_statement => |data| {
                try item.stringField("kind", "document_statement");
                try item.nullField("page_id");
                try item.intField("statement_index", data.index);
            },
            .page_statement => |data| {
                try item.stringField("kind", "page_statement");
                if (graph.pages.items[data.page].node) |node| try item.intField("page_id", node) else try item.nullField("page_id");
                try item.intField("statement_index", data.index);
            },
        }
        try item.stringField("source", executionUnitSource(unit));
        try item.end();
    }
    try units.end();

    var edges = try root.arrayField("edges");
    for (graph.edges.items) |edge| {
        var item = try edges.objectItem();
        try item.intField("from", edge.from);
        try item.intField("to", edge.to);
        try item.stringField("kind", "dependency");
        try item.end();
    }
    try edges.end();

    var execution_order = try root.arrayField("execution_order");
    for (graph.order) |unit_index| try execution_order.intItem(unit_index);
    try execution_order.end();

    try root.end();
    try utils.json.appendNewline(&buffer, allocator);
    return buffer.toOwnedSlice(allocator);
}

fn writeScheduleSpan(object: *utils.json.Object, span: ast.Span) !void {
    var span_object = try object.objectField("span");
    try span_object.intField("start", span.start);
    try span_object.intField("end", span.end);
    try span_object.end();
}

fn executionUnitSource(unit: ExecutionUnit) []const u8 {
    if (unit.span.start > unit.span.end or unit.span.end > unit.source.len) return "";
    return std.mem.trim(u8, unit.source[unit.span.start..unit.span.end], " \t\r\n");
}

fn addUnitErrorDiagnostic(state: *core.DocumentState, unit: ExecutionUnit, code: []const u8, message: []const u8) !void {
    var origin = core.SourceOrigin.at(unit.path, unit.span);
    origin.label = unit.stage_label;

    try state.addValidationDiagnostic(.@"error", null, null, origin, .{
        .user_report = .{ .code = code, .message = try state.allocator.dupe(u8, message) },
    });
}
