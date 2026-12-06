const std = @import("std");
const model = @import("model");
const ast = @import("ast");
const value_text = @import("value_text.zig");
const declarations = @import("declarations.zig");
const utils = @import("utils");
const group_composition = @import("group_composition.zig");
const constraints_store = @import("constraints.zig");
const DocumentConstraints = constraints_store.DocumentConstraints;
const DocumentDiagnostics = @import("diagnostics.zig").DocumentDiagnostics;

const Allocator = model.Allocator;
const NodeId = model.NodeId;
const Node = model.Node;
const Constraint = model.Constraint;
const ContentProvenance = model.ContentProvenance;
const Selection = model.Selection;
const SelectionItemTag = model.SelectionItemTag;
const ValueTag = model.ValueTag;
const Value = model.Value;
const Query = model.Query;

const Diagnostic = model.Diagnostic;
const DiagnosticSeverity = model.DiagnosticSeverity;
const nodeField = model.nodeField;

pub const SourceModuleId = u32;

pub const FunctionKey = model.FunctionKey;

/// What a name occurrence denotes after checking. Evaluation reads this
/// instead of resolving names again.
pub const ResolvedReference = union(enum) {
    /// A lexical binding of the evaluation environment, found by its name.
    local,
    constant: FunctionKey,
    /// A function declaration, or the instance a generic call selected.
    function: FunctionKey,
    /// A kernel primitive, by the index of its registry operation.
    primitive: u16,
    /// A built-in operator; its overload is in `operator_overloads`.
    operator,
};
pub const FunctionKeyContext = model.FunctionKeyContext;

pub const FunctionMap = std.HashMap(FunctionKey, ast.FunctionDecl, FunctionKeyContext, std.hash_map.default_max_load_percentage);
pub const ConstMap = std.HashMap(FunctionKey, ast.ConstDecl, FunctionKeyContext, std.hash_map.default_max_load_percentage);
pub const ConstValueMap = std.HashMap(FunctionKey, Value, FunctionKeyContext, std.hash_map.default_max_load_percentage);
pub const ConstEvalStateMap = std.HashMap(FunctionKey, u8, FunctionKeyContext, std.hash_map.default_max_load_percentage);

pub fn functionKey(module_id: SourceModuleId, name: []const u8) FunctionKey {
    return .{ .module_id = module_id, .name = name };
}

/// Display entries share a source name but retain distinct declaration identities.
pub fn functionDeclarationKey(module_id: SourceModuleId, declaration: ast.FunctionDecl) FunctionKey {
    return .{
        .module_id = module_id,
        .name = declaration.name,
        .instance_id = declaration.instance_id,
        .declaration_start = if (declaration.isDisplay()) declaration.span.start else null,
    };
}

pub fn constKey(module_id: SourceModuleId, name: []const u8) FunctionKey {
    return .{ .module_id = module_id, .name = name };
}

pub const SourceModuleKind = enum {
    project,
    library,
};

pub const SourceModule = struct {
    id: SourceModuleId,
    kind: SourceModuleKind,
    spec: []u8,
    path: ?[]u8,
    source: []u8,
    original_source: ?[]u8 = null,
    line_index: utils.source.LineIndex,
    syntax: ast.Module,
    implicit_import_ids: std.ArrayList(SourceModuleId),
    resolved_import_ids: std.ArrayList(SourceModuleId),

    pub const Location = ast.SourceFile.Location;

    /// The path diagnostics report: the file path, or the import spec of an
    /// embedded module.
    pub fn originPath(self: *const SourceModule) []const u8 {
        return self.path orelse self.spec;
    }

    pub fn location(self: *const SourceModule, span: model.SourceSpan) Location {
        return ast.SourceFile.locate(self.syntax.source_files.items, self.originPath(), self.original_source orelse self.source, span);
    }

    pub fn expandedSource(allocator: Allocator, root: []u8, syntax: ast.Module) ![]u8 {
        if (syntax.source_files.items.len == 0) return root;
        const last = syntax.source_files.items[syntax.source_files.items.len - 1];
        const text = try allocator.alloc(u8, last.offset + last.source.len + 1);
        @memset(text, '\n');
        @memcpy(text[0..root.len], root);
        for (syntax.source_files.items) |file| @memcpy(text[file.offset..][0..file.source.len], file.source);
        return text;
    }

    pub fn prepareIncludes(self: *SourceModule, allocator: Allocator) !void {
        if (self.syntax.source_files.items.len == 0) return;
        const text = try expandedSource(allocator, self.source, self.syntax);
        errdefer allocator.free(text);
        const line_index = try utils.source.LineIndex.init(allocator, text);
        self.line_index.deinit(allocator);
        self.original_source = self.source;
        self.source = text;
        self.line_index = line_index;
    }

    pub fn deinit(self: *SourceModule, allocator: Allocator) void {
        self.line_index.deinit(allocator);
        self.syntax.deinit(allocator);
        self.implicit_import_ids.deinit(allocator);
        self.resolved_import_ids.deinit(allocator);
        allocator.free(self.spec);
        allocator.free(self.source);
        if (self.original_source) |text| allocator.free(text);
        if (self.path) |path| allocator.free(path);
    }
};

pub const ObjectSource = struct {
    node_id: NodeId,
    page_id: NodeId,
    module_id: SourceModuleId,
    path: []const u8,
    binding_base: ?[]const u8,
    span_start: usize,
    span_end: usize,
};

pub const PageSource = struct {
    page_id: NodeId,
    module_id: SourceModuleId,
    path: []const u8,
    span_start: usize,
    span_end: usize,
};

pub const DefinitionKind = enum {
    function,
    constant,
    variable,
};

pub const DefinitionScopeKind = enum {
    module,
    function,
    document,
    page,
};

pub const BindingLocation = struct {
    module_id: SourceModuleId,
    offset: usize,
};

/// The source span that identifies an expression: an identifier or member
/// name, a callee, a record type name or a lambda.
pub const ExpressionLocation = struct {
    module_id: SourceModuleId,
    start: usize,
    end: usize,
};

// These types borrow the analyzed source generation, like function signatures.
pub const BindingType = struct {
    ty: ast.Type,
};

pub const Definition = struct {
    name: []const u8,
    line: usize,
    column: usize,
    length: usize,
    span_start: usize,
    span_end: usize,
    visible_start: usize = 0,
    visible_end: usize = std.math.maxInt(usize),
    kind: DefinitionKind,
    module_id: SourceModuleId,
    file: ?[]const u8 = null,
    scope_kind: DefinitionScopeKind = .module,
    scope_name: ?[]const u8 = null,
};

const PageOwnershipInfo = struct {
    first: ?NodeId = null,
    count: usize = 0,
};

pub const DocumentModules = struct {
    entries: std.ArrayList(SourceModule) = .empty,
    order: std.ArrayList(SourceModuleId) = .empty,
    project_id: SourceModuleId = 0,

    fn deinit(self: *DocumentModules, allocator: Allocator) void {
        for (self.entries.items) |*module| module.deinit(allocator);
        self.entries.deinit(allocator);
        self.order.deinit(allocator);
    }
};

pub const DocumentConstants = struct {
    declarations: ConstMap,
    values: ConstValueMap,
    eval_states: ConstEvalStateMap,

    fn init(allocator: Allocator) DocumentConstants {
        return .{
            .declarations = ConstMap.init(allocator),
            .values = ConstValueMap.init(allocator),
            .eval_states = ConstEvalStateMap.init(allocator),
        };
    }

    fn deinit(self: *DocumentConstants, allocator: Allocator) void {
        self.declarations.deinit();
        var iterator = self.values.valueIterator();
        while (iterator.next()) |value| value.deinit(allocator);
        self.values.deinit();
        self.eval_states.deinit();
    }
};

pub const DocumentGraph = struct {
    nodes: std.ArrayList(Node) = .empty,
    page_order: std.ArrayList(NodeId) = .empty,
    composition_cursor: ?model.CompositionOrder = null,
    contains: std.AutoHashMap(NodeId, std.ArrayList(NodeId)),
    /// Original registrations, including roots later adopted by groups. This
    /// order supports typed queries; contains holds the final drawing tree.
    page_placement_roots: std.AutoHashMap(NodeId, std.ArrayList(NodeId)),
    direct_page_ownership: std.ArrayList(PageOwnershipInfo) = .empty,
    next_id: NodeId = 1,
    document_id: NodeId = 0,

    fn init(allocator: Allocator) DocumentGraph {
        return .{
            .contains = .init(allocator),
            .page_placement_roots = .init(allocator),
        };
    }

    fn deinit(self: *DocumentGraph, allocator: Allocator) void {
        var children = self.contains.valueIterator();
        while (children.next()) |ids| ids.deinit(allocator);
        self.contains.deinit();
        var roots = self.page_placement_roots.valueIterator();
        while (roots.next()) |ids| ids.deinit(allocator);
        self.page_placement_roots.deinit();
        self.direct_page_ownership.deinit(allocator);
        for (self.nodes.items) |*node| node.deinit(allocator);
        self.nodes.deinit(allocator);
        self.page_order.deinit(allocator);
    }
};

pub const DocumentSourceMap = struct {
    objects: std.ArrayList(ObjectSource) = .empty,
    pages: std.ArrayList(PageSource) = .empty,
    definitions: std.ArrayList(Definition) = .empty,
    binding_types: std.AutoHashMap(BindingLocation, BindingType),
    placement_uses: std.AutoHashMapUnmanaged(BindingLocation, u32) = .empty,
    /// Types the checker synthesized for source expressions; editor queries
    /// read them instead of typing expressions again.
    expression_types: std.AutoHashMapUnmanaged(ExpressionLocation, ast.Type) = .empty,
    inferred_values: std.heap.ArenaAllocator,

    fn init(allocator: Allocator) DocumentSourceMap {
        return .{ .binding_types = .init(allocator), .inferred_values = .init(allocator) };
    }

    fn deinit(self: *DocumentSourceMap, allocator: Allocator) void {
        self.objects.deinit(allocator);
        self.pages.deinit(allocator);
        for (self.definitions.items) |definition| {
            allocator.free(definition.name);
            if (definition.file) |file| allocator.free(file);
            if (definition.scope_name) |scope_name| allocator.free(scope_name);
        }
        self.definitions.deinit(allocator);
        self.binding_types.deinit();
        self.placement_uses.deinit(allocator);
        self.expression_types.deinit(allocator);
        self.inferred_values.deinit();
    }
};

pub const DocumentRuntime = struct {
    analysis_cancellation: ?utils.Cancellation = null,
    strings: std.ArrayList([]u8) = .empty,
    string_provenance: std.AutoHashMap(usize, std.ArrayList(ContentProvenance)),
    /// Evaluated defaults of the Document and Page settings, by field name.
    settings_defaults: std.StringHashMapUnmanaged(Value) = .empty,

    fn init(allocator: Allocator) !DocumentRuntime {
        return .{
            .string_provenance = .init(allocator),
        };
    }

    fn clearSettingsDefaults(self: *DocumentRuntime, allocator: Allocator) void {
        var values = self.settings_defaults.valueIterator();
        while (values.next()) |value| value.deinit(allocator);
        self.settings_defaults.clearRetainingCapacity();
    }

    fn deinit(self: *DocumentRuntime, allocator: Allocator) void {
        var iterator = self.string_provenance.valueIterator();
        while (iterator.next()) |entries| {
            for (entries.items) |*entry| entry.deinit(allocator);
            entries.deinit(allocator);
        }
        self.string_provenance.deinit();
        self.clearSettingsDefaults(allocator);
        self.settings_defaults.deinit(allocator);
        for (self.strings.items) |text| allocator.free(text);
        self.strings.deinit(allocator);
    }
};

pub const DocumentState = struct {
    allocator: Allocator,
    asset_base_dir: []u8,
    modules: DocumentModules,
    declaration_index: *declarations.DeclarationIndex,
    constants: DocumentConstants,
    functions: FunctionMap,
    instantiations: @import("function_instances.zig").Store,
    type_instances: @import("type_instances.zig").Store,
    displays: @import("native_display.zig").Store,
    /// The overload the checker selected for each operator call, by call id.
    operator_overloads: std.AutoHashMapUnmanaged(u64, ast.types.operators.Implementation) = .empty,
    /// The binding each checked name occurrence denotes, by call or identifier id.
    resolved_references: std.AutoHashMapUnmanaged(u64, ResolvedReference) = .empty,
    /// The source of each parameter of a checked call with named arguments,
    /// by call id. Calls without names bind their arguments by position.
    argument_maps: std.AutoHashMapUnmanaged(u64, []const ast.ParamSource) = .empty,
    /// The patched type and entry paths of each checked `with` body, by the
    /// id of its patch literal or update. Storage is inference-owned.
    patch_layouts: std.AutoHashMapUnmanaged(u64, model.patch.Layout) = .empty,
    next_expression_id: u64 = 0,
    // Entries borrow the checked module tree and generation-owned inferred types.
    scheduled_bindings: std.ArrayList(struct {
        name: []const u8,
        name_span: ?ast.Span,
        page_name_span: ?ast.Span,
        page_index: ?usize,
        module_id: SourceModuleId,
        initializer: *const ast.Expr,
        ty: ?ast.Type,
        referenced: bool = false,
    }) = .empty,
    graph: DocumentGraph,
    constraints: DocumentConstraints,
    source_map: DocumentSourceMap,
    diagnostics: DocumentDiagnostics,
    runtime: DocumentRuntime,

    // Borrowed observer owned by the host build request.
    file_inputs: ?*utils.FileInputs = null,

    /// The recorded parameter sources of a checked call with named
    /// arguments; null when the call binds its arguments by position.
    pub fn argumentMap(self: *const DocumentState, call: ast.CallExpr) ?[]const ast.ParamSource {
        if (!call.arg_names.any()) return null;
        return self.argument_maps.get(call.callee.call_id orelse return null);
    }

    pub fn checkAnalysisCanceled(self: *const DocumentState) !void {
        if (self.runtime.analysis_cancellation) |token| try token.check();
    }

    pub fn init(
        allocator: Allocator,
        asset_base_dir: []u8,
        project_path: []u8,
        project_source: []u8,
        project_syntax: ast.Module,
    ) !DocumentState {
        const declaration_index = try allocator.create(declarations.DeclarationIndex);
        const runtime = DocumentRuntime.init(allocator) catch |err| {
            allocator.destroy(declaration_index);
            return err;
        };
        declaration_index.* = declarations.DeclarationIndex.init(allocator);
        var state = DocumentState{
            .allocator = allocator,
            .asset_base_dir = asset_base_dir,
            .modules = .{},
            .declaration_index = declaration_index,
            .constants = .init(allocator),
            .functions = FunctionMap.init(allocator),
            .instantiations = .init(allocator),
            .type_instances = .init(allocator),
            .displays = .init(allocator),
            .graph = .init(allocator),
            .constraints = .{},
            .source_map = .init(allocator),
            .diagnostics = .{},
            .runtime = runtime,
        };
        errdefer state.deinitPartial();

        const project_spec = try allocator.dupe(u8, project_path);
        errdefer allocator.free(project_spec);

        const doc_id = try state.freshId();
        try state.graph.nodes.append(allocator, .{
            .id = doc_id,
            .kind = .document,
            .name = "document",
            .attached = true,
        });
        state.graph.document_id = doc_id;

        const expanded_source = try SourceModule.expandedSource(allocator, project_source, project_syntax);
        errdefer if (expanded_source.ptr != project_source.ptr) allocator.free(expanded_source);
        const line_index = try utils.source.LineIndex.init(allocator, expanded_source);
        errdefer line_index.deinit(allocator);
        try state.modules.entries.append(allocator, .{
            .id = 0,
            .kind = .project,
            .spec = project_spec,
            .path = project_path,
            .source = expanded_source,
            .original_source = if (expanded_source.ptr != project_source.ptr) project_source else null,
            .line_index = line_index,
            .syntax = project_syntax,
            .implicit_import_ids = .empty,
            .resolved_import_ids = .empty,
        });

        try state.rebuildDeclarationIndex();
        return state;
    }

    pub fn recordBindingType(self: *DocumentState, module_id: SourceModuleId, span: ?ast.Span, value: BindingType) !void {
        const location = span orelse return;
        const module = self.moduleById(module_id) orelse return;
        if (module.path == null) return;
        try self.source_map.binding_types.put(.{ .module_id = module_id, .offset = location.start }, value);
    }

    pub fn bindingTypeAt(self: *const DocumentState, module_id: SourceModuleId, offset: usize) ?BindingType {
        return self.source_map.binding_types.get(.{ .module_id = module_id, .offset = offset });
    }

    // Inferred types and facts are shared by environments, caches, and bindings.
    // Their storage follows the state, including retained evaluation inputs.
    // Callers must obtain this allocator again after moving DocumentState.
    pub fn inferenceAllocator(self: *DocumentState) Allocator {
        return self.source_map.inferred_values.allocator();
    }

    pub fn rebuildDeclarationIndex(self: *DocumentState) !void {
        const next = try declarations.build(self.allocator, self);
        self.declaration_index.deinit();
        self.declaration_index.* = next;
        self.runtime.clearSettingsDefaults(self.allocator);
    }

    const InputOwnership = enum { borrowed, owned };

    fn deinitPartial(self: *DocumentState) void {
        self.deinitWithInputOwnership(.borrowed);
    }

    pub fn deinit(self: *DocumentState) void {
        self.deinitWithInputOwnership(.owned);
    }

    // init transfers its inputs only on success; partial cleanup owns storage only.
    fn deinitWithInputOwnership(self: *DocumentState, inputs: InputOwnership) void {
        self.declaration_index.deinit();
        self.allocator.destroy(self.declaration_index);
        self.scheduled_bindings.deinit(self.allocator);
        self.instantiations.deinit();
        self.type_instances.deinit();
        self.displays.deinit();
        self.operator_overloads.deinit(self.allocator);
        self.resolved_references.deinit(self.allocator);
        var argument_maps = self.argument_maps.valueIterator();
        while (argument_maps.next()) |sources| self.allocator.free(sources.*);
        self.argument_maps.deinit(self.allocator);
        self.patch_layouts.deinit(self.allocator);
        switch (inputs) {
            .borrowed => {
                self.modules.entries.deinit(self.allocator);
                self.modules.order.deinit(self.allocator);
            },
            .owned => self.modules.deinit(self.allocator),
        }
        self.constants.deinit(self.allocator);
        self.functions.deinit();
        self.graph.deinit(self.allocator);
        self.constraints.deinit(self.allocator);
        self.source_map.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.runtime.deinit(self.allocator);
        if (inputs == .owned) self.allocator.free(self.asset_base_dir);
    }

    /// The evaluated default of a Document or Page setting.
    pub fn settingsDefault(self: *const DocumentState, name: []const u8) ?Value {
        return self.runtime.settings_defaults.get(name);
    }

    /// Adopts `value` as the default of setting `name`; the key borrows the declaration.
    pub fn putSettingsDefault(self: *DocumentState, name: []const u8, value: Value) !void {
        const entry = try self.runtime.settings_defaults.getOrPut(self.allocator, name);
        if (entry.found_existing) entry.value_ptr.deinit(self.allocator);
        entry.value_ptr.* = value;
    }

    fn stringKey(text: []const u8) usize {
        return @intFromPtr(text.ptr);
    }

    fn deinitProvenanceList(self: *DocumentState, entries: *std.ArrayList(ContentProvenance)) void {
        for (entries.items) |*entry| entry.deinit(self.allocator);
        entries.deinit(self.allocator);
    }

    fn cloneProvenanceList(self: *DocumentState, entries: []const ContentProvenance) !std.ArrayList(ContentProvenance) {
        var cloned = std.ArrayList(ContentProvenance).empty;
        errdefer self.deinitProvenanceList(&cloned);
        for (entries) |entry| {
            try cloned.append(self.allocator, try entry.clone(self.allocator));
        }
        return cloned;
    }

    pub fn setStringProvenance(self: *DocumentState, text: []const u8, entries: []const ContentProvenance) !void {
        if (text.len == 0 or entries.len == 0) return;
        var cloned = try self.cloneProvenanceList(entries);
        errdefer self.deinitProvenanceList(&cloned);
        const gop = try self.runtime.string_provenance.getOrPut(stringKey(text));
        if (gop.found_existing) self.deinitProvenanceList(gop.value_ptr);
        gop.value_ptr.* = cloned;
    }

    pub fn stringProvenance(self: *const DocumentState, text: []const u8) []const ContentProvenance {
        if (text.len == 0) return &.{};
        const entries = self.runtime.string_provenance.get(stringKey(text)) orelse return &.{};
        return entries.items;
    }

    pub fn ownString(self: *DocumentState, text: []u8) ![]const u8 {
        errdefer self.allocator.free(text);
        try self.runtime.strings.append(self.allocator, text);
        return text;
    }

    pub fn ownStringWithProvenance(self: *DocumentState, text: []u8, entries: []const ContentProvenance) ![]const u8 {
        errdefer self.allocator.free(text);
        try self.runtime.strings.append(self.allocator, text);
        var appended = true;
        errdefer {
            if (appended) _ = self.runtime.strings.pop();
        }
        try self.setStringProvenance(text, entries);
        appended = false;
        return text;
    }

    pub fn copyString(self: *DocumentState, text: []const u8) ![]const u8 {
        return self.ownString(try self.allocator.dupe(u8, text));
    }

    fn copyOptionalString(self: *DocumentState, text: ?[]const u8) !?[]const u8 {
        return if (text) |value| try self.copyString(value) else null;
    }

    pub fn projectPath(self: *const DocumentState) []const u8 {
        return self.projectModule().path orelse "";
    }

    pub fn sourceOrigin(self: *const DocumentState, module_id: SourceModuleId, span: model.SourceSpan) model.SourceOrigin {
        const module = self.moduleById(module_id);
        const path = if (module) |value| value.originPath() else "";
        return model.SourceOrigin.at(path, span);
    }

    fn copyOrigin(self: *DocumentState, origin: model.SourceOrigin) !model.SourceOrigin {
        return .{
            .path = try self.copyOptionalString(origin.path),
            .span = origin.span,
            .label = try self.copyOptionalString(origin.label),
        };
    }

    pub fn projectSource(self: *const DocumentState) []const u8 {
        return self.projectModule().source;
    }

    pub fn projectSyntax(self: *const DocumentState) ast.Module {
        return self.projectModule().syntax;
    }

    pub fn projectModule(self: *const DocumentState) *const SourceModule {
        return self.moduleById(self.modules.project_id).?;
    }

    pub fn moduleById(self: *const DocumentState, id: SourceModuleId) ?*const SourceModule {
        const index: usize = @intCast(id);
        if (index < self.modules.entries.items.len and self.modules.entries.items[index].id == id) {
            return &self.modules.entries.items[index];
        }
        for (self.modules.entries.items) |*module| {
            if (module.id == id) return module;
        }
        return null;
    }

    /// The module a source origin names: by path for a module read from a
    /// file, by specification for an embedded one. A standard-library file
    /// opened as the project shares its specification with the embedded
    /// module, whose origins name the specification.
    pub fn moduleByPathOrSpec(self: *const DocumentState, key: []const u8) ?*const SourceModule {
        for (self.modules.entries.items) |*module| {
            if (module.path) |module_path| {
                if (std.mem.eql(u8, module_path, key)) return module;
            } else if (std.mem.eql(u8, module.spec, key)) return module;
        }
        return null;
    }

    /// The written relation of the constraint statement at `origin`, as
    /// plain spans for source edits. Null when the origin is not a
    /// constraint statement with a relation the parser could split.
    pub fn constraintSyntaxAt(self: *const DocumentState, origin: ?model.SourceOrigin) ?model.ConstraintSyntax {
        const located = (origin orelse return null).location() orelse return null;
        const module = if (located.path) |origin_path|
            self.moduleByPathOrSpec(origin_path) orelse return null
        else
            self.projectModule();
        const statement = findStatement(&module.syntax, .{
            .start = located.span.start,
            .end = located.span.end,
        }) orelse return null;
        const constraint = switch (statement.kind) {
            .constrain => |value| value,
            else => return null,
        };
        const syntax = constraint.syntax orelse return null;
        return .{
            .action = switch (constraint.action) {
                .add => .add,
                .update => .update,
            },
            .target = module.location(syntax.target).span,
            .source = if (syntax.source) |span| module.location(span).span else null,
            .offset = if (syntax.offset) |span| module.location(span).span else null,
        };
    }

    pub fn projectModuleMutable(self: *DocumentState) *SourceModule {
        return self.moduleByIdMutable(self.modules.project_id).?;
    }

    /// Names the project module by `spec` instead of its path, as when the
    /// project file is one of the standard library's sources.
    pub fn setProjectSpec(self: *DocumentState, spec: []const u8) !void {
        const owned = try self.allocator.dupe(u8, spec);
        const module = self.projectModuleMutable();
        self.allocator.free(module.spec);
        module.spec = owned;
    }

    pub fn moduleByIdMutable(self: *DocumentState, id: SourceModuleId) ?*SourceModule {
        const index: usize = @intCast(id);
        if (index < self.modules.entries.items.len and self.modules.entries.items[index].id == id) {
            return &self.modules.entries.items[index];
        }
        for (self.modules.entries.items) |*module| {
            if (module.id == id) return module;
        }
        return null;
    }

    fn freshId(self: *DocumentState) !NodeId {
        const id = self.graph.next_id;
        try self.graph.direct_page_ownership.append(self.allocator, .{});
        self.graph.next_id += 1;
        return id;
    }

    pub fn nodeCount(self: *const DocumentState) usize {
        return self.graph.nodes.items.len;
    }

    fn nextCompositionOrder(self: *DocumentState) ?model.CompositionOrder {
        const order = self.graph.composition_cursor orelse return null;
        self.graph.composition_cursor.?.sequence += 1;
        return order;
    }

    fn insertComposition(self: *DocumentState, ids: *std.ArrayList(NodeId), id: NodeId) !usize {
        const index = self.compositionInsertionIndex(ids.items, id);
        try ids.insert(self.allocator, index, id);
        return index;
    }

    fn compositionInsertionIndex(self: *DocumentState, ids: []const NodeId, id: NodeId) usize {
        var index = ids.len;
        if (self.getNode(id).?.composition_order) |order| {
            while (index > 0) {
                const previous = self.getNode(ids[index - 1]).?.composition_order orelse break;
                if (!order.lessThan(previous)) break;
                index -= 1;
            }
        }
        return index;
    }

    pub fn addContainment(self: *DocumentState, parent: NodeId, child: NodeId) !void {
        if (self.getNode(child)) |node| {
            if (node.placement) |placement| {
                if (parent != placement.parent_id) return error.DuplicateObjectParent;
                // Registration publishes this edge together with the input.
                return;
            }
        }
        if (self.getNode(parent)) |node| {
            if (node.placement != null) return error.InvalidPlacementParent;
        }
        const parent_is_page = if (self.getNode(parent)) |node| node.kind == .page else false;
        const gop = try self.graph.contains.getOrPut(parent);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        for (gop.value_ptr.items) |existing| {
            if (existing == child) return;
        }
        if (parent_is_page or parent == self.graph.document_id) {
            _ = try self.insertComposition(gop.value_ptr, child);
        } else {
            // Group child order is the explicit argument order.
            try gop.value_ptr.append(self.allocator, child);
        }
        if (!parent_is_page or child == 0) return;
        const child_index: usize = @intCast(child - 1);
        if (child_index >= self.graph.direct_page_ownership.items.len) return;
        const ownership = &self.graph.direct_page_ownership.items[child_index];
        if (ownership.first == null) ownership.first = parent;
        ownership.count += 1;
    }

    pub fn addPage(self: *DocumentState, name: []const u8) !NodeId {
        const page_id = try self.freshId();
        const owned_name = try self.copyString(name);
        try self.graph.nodes.append(self.allocator, .{
            .id = page_id,
            .kind = .page,
            .name = owned_name,
            .attached = true,
            .composition_order = self.nextCompositionOrder(),
        });
        const index = try self.insertComposition(&self.graph.page_order, page_id);
        for (self.graph.page_order.items[index..], index + 1..) |id, page_index| {
            self.getNode(id).?.page_index = page_index;
        }
        try self.addContainment(self.graph.document_id, page_id);
        return page_id;
    }

    /// Drawing permission follows the final containment chain, including
    /// children materialized after their display function has run.
    pub fn isDrawn(self: *DocumentState, id: NodeId) bool {
        var current: ?NodeId = id;
        var remaining = self.graph.nodes.items.len + 1;
        while (current) |node_id| {
            if (remaining == 0) return false;
            remaining -= 1;
            const node = self.getNode(node_id) orelse return false;
            if (!node.draw_enabled) return false;
            current = if (node.placement) |placement| placement.parent_id else null;
        }
        return true;
    }

    /// Register a fresh placement without evaluating its display. The caller
    /// has checked the input's display contract and keeps borrowed Value data
    /// alive for the document. No rendering kind is inferred.
    pub fn registerPlacement(
        self: *DocumentState,
        parent_id: NodeId,
        input: Value,
        origin: ?model.SourceOrigin,
    ) !NodeId {
        const id = self.graph.next_id;
        _ = try self.registerPlacements(parent_id, &.{input}, origin);
        return id;
    }

    /// Publish a display's direct children and their immutable group structure
    /// together. Failed registration leaves identities and containment intact.
    pub fn registerPlacementChildren(self: *DocumentState, parent_id: NodeId, inputs: []const Value, origin: ?model.SourceOrigin) ![]const NodeId {
        const parent = self.getNode(parent_id) orelse return error.UnknownNode;
        if (parent.placement == null) return error.InvalidPlacementParent;
        if (self.childrenOf(parent_id)) |existing| if (existing.len != 0) return error.InvalidPlacementParent;
        return self.registerPlacements(parent_id, inputs, origin);
    }

    fn registerPlacements(self: *DocumentState, parent_id: NodeId, inputs: []const Value, origin: ?model.SourceOrigin) ![]const NodeId {
        const parent = self.getNode(parent_id) orelse return error.UnknownNode;
        const is_root = parent.kind == .page;
        const page_id = if (is_root) parent_id else if (parent.placement) |placement|
            placement.page_id
        else
            return error.InvalidPlacementParent;
        const GroupChildren = struct { id: NodeId, children: std.ArrayList(NodeId) };
        var nodes = std.ArrayList(Node).empty;
        defer nodes.deinit(self.allocator);
        errdefer for (nodes.items) |*node| node.deinit(self.allocator);
        var groups = std.ArrayList(GroupChildren).empty;
        defer groups.deinit(self.allocator);
        errdefer for (groups.items) |*group| group.children.deinit(self.allocator);
        const owned_origin = if (origin) |source| try self.copyOrigin(source) else null;
        for (inputs) |input| try self.appendPlacementNode(&nodes, parent_id, page_id, input, owned_origin);

        // Group children are part of the input value, so their identities and
        // parent relations do not depend on evaluating a display function.
        var index: usize = 0;
        while (index < nodes.items.len) : (index += 1) {
            const node = nodes.items[index];
            const value = node.placement.?.value;
            if (value != .group) continue;
            var children = std.ArrayList(NodeId).empty;
            errdefer children.deinit(self.allocator);
            try children.ensureTotalCapacity(self.allocator, value.group.children.items.len);
            for (value.group.children.items) |input| {
                const id = self.graph.next_id + @as(NodeId, @intCast(nodes.items.len));
                try self.appendPlacementNode(&nodes, node.id, page_id, input, owned_origin);
                children.appendAssumeCapacity(id);
            }
            try groups.append(self.allocator, .{ .id = node.id, .children = children });
        }

        try self.graph.nodes.ensureUnusedCapacity(self.allocator, nodes.items.len);
        try self.graph.direct_page_ownership.ensureUnusedCapacity(self.allocator, nodes.items.len);
        try self.graph.contains.ensureUnusedCapacity(@intCast(groups.items.len + 1));
        const children = try self.graph.contains.getOrPut(parent_id);
        if (!children.found_existing) children.value_ptr.* = .empty;
        errdefer if (!children.found_existing) {
            children.value_ptr.deinit(self.allocator);
            _ = self.graph.contains.remove(parent_id);
        };
        try children.value_ptr.ensureUnusedCapacity(self.allocator, inputs.len);
        const roots: ?*std.ArrayList(NodeId) = if (is_root) blk: {
            const entry = try self.graph.page_placement_roots.getOrPut(page_id);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            errdefer if (!entry.found_existing) {
                entry.value_ptr.deinit(self.allocator);
                _ = self.graph.page_placement_roots.remove(page_id);
            };
            try entry.value_ptr.ensureUnusedCapacity(self.allocator, inputs.len);
            break :blk entry.value_ptr;
        } else null;

        // Every allocation precedes publication of the whole structural tree.
        for (nodes.items, 0..) |*node, offset| {
            if (is_root and offset < inputs.len) node.composition_order = self.nextCompositionOrder();
            self.graph.nodes.appendAssumeCapacity(node.*);
            self.graph.direct_page_ownership.appendAssumeCapacity(.{ .first = page_id, .count = 1 });
        }
        for (groups.items) |group| self.graph.contains.putAssumeCapacity(group.id, group.children);
        for (0..inputs.len) |offset| {
            const id = self.graph.next_id + @as(NodeId, @intCast(offset));
            if (is_root) {
                const position = self.compositionInsertionIndex(children.value_ptr.items, id);
                children.value_ptr.insertAssumeCapacity(position, id);
                const root_position = self.compositionInsertionIndex(roots.?.items, id);
                roots.?.insertAssumeCapacity(root_position, id);
            } else {
                children.value_ptr.appendAssumeCapacity(id);
            }
        }
        self.graph.next_id += @intCast(nodes.items.len);
        return children.value_ptr.items;
    }

    /// Define one parent for existing roots. Validate and allocate everything
    /// before publishing the node, containment, or changed parent references.
    pub fn adoptGroup(self: *DocumentState, context_page: NodeId, ids: []const NodeId, composition: model.GroupComposition, gap: f32, origin: ?model.SourceOrigin) !NodeId {
        if (!std.math.isFinite(gap) or gap < 0) return error.InvalidGroupSplit;
        var page_id = context_page;
        var seen = std.AutoHashMap(NodeId, void).init(self.allocator);
        defer seen.deinit();
        for (ids, 0..) |id, index| {
            const child = self.getNode(id) orelse return error.UnknownNode;
            const placement = child.placement orelse return error.InvalidGroupInput;
            if (index == 0) page_id = placement.page_id;
            if (placement.page_id != page_id) return error.CrossPageGroup;
            if (placement.parent_id != page_id) return error.DuplicatePlacementParent;
            if ((try seen.getOrPut(id)).found_existing) return error.DuplicateGroupChild;
        }
        const page = self.getNode(page_id) orelse return error.InvalidGroupPage;
        if (page.kind != .page) return error.InvalidGroupPage;
        var group = model.GroupValue{ .ty = .{ .kind = .group }, .composition = composition, .gap = gap };
        defer group.deinit(self.allocator);
        try group.children.ensureTotalCapacity(self.allocator, ids.len);
        const types = try self.allocator.alloc(ast.Type, ids.len);
        defer self.allocator.free(types);
        for (ids, types) |id, *ty| {
            const input = self.getNode(id).?.placement.?.value;
            group.children.appendAssumeCapacity(try input.clone(self.allocator));
            ty.* = input.presentationType().?;
        }
        group.ty = try group.ty.withArguments(self.allocator, types);
        const owned_origin = if (origin) |source| try self.copyOrigin(source) else null;
        var nodes = std.ArrayList(Node).empty;
        defer nodes.deinit(self.allocator);
        try self.appendPlacementNode(&nodes, page_id, page_id, .{ .group = group }, owned_origin);
        var published = false;
        defer if (!published) nodes.items[0].deinit(self.allocator);
        var children = std.ArrayList(NodeId).empty;
        errdefer children.deinit(self.allocator);
        try children.appendSlice(self.allocator, ids);
        var page_children = std.ArrayList(NodeId).empty;
        errdefer page_children.deinit(self.allocator);
        const existing_children: []const NodeId = self.childrenOf(page_id) orelse &.{};
        try page_children.ensureTotalCapacity(self.allocator, existing_children.len + 1);
        for (existing_children) |id| if (!seen.contains(id)) {
            page_children.appendAssumeCapacity(id);
        };
        try self.graph.nodes.ensureUnusedCapacity(self.allocator, 1);
        try self.graph.direct_page_ownership.ensureUnusedCapacity(self.allocator, 1);
        try self.graph.contains.ensureUnusedCapacity(2);
        const roots = try self.graph.page_placement_roots.getOrPut(page_id);
        if (!roots.found_existing) roots.value_ptr.* = .empty;
        errdefer if (!roots.found_existing) {
            roots.value_ptr.deinit(self.allocator);
            _ = self.graph.page_placement_roots.remove(page_id);
        };
        try roots.value_ptr.ensureUnusedCapacity(self.allocator, 1);

        const id = self.graph.next_id;
        nodes.items[0].composition_order = self.nextCompositionOrder();
        nodes.items[0].placement.?.adopted_group = true;
        self.graph.nodes.appendAssumeCapacity(nodes.items[0]);
        self.graph.direct_page_ownership.appendAssumeCapacity(.{ .first = page_id, .count = 1 });
        self.graph.next_id += 1;
        published = true;
        page_children.insertAssumeCapacity(self.compositionInsertionIndex(page_children.items, id), id);
        if (self.graph.contains.getPtr(page_id)) |old| old.deinit(self.allocator);
        self.graph.contains.putAssumeCapacity(page_id, page_children);
        self.graph.contains.putAssumeCapacity(id, children);
        // Registration roots define query/numbering order independently of
        // the final containment tree used for drawing and layout.
        roots.value_ptr.insertAssumeCapacity(self.compositionInsertionIndex(roots.value_ptr.items, id), id);
        for (ids) |child| self.getNode(child).?.placement.?.parent_id = id;
        return id;
    }

    fn appendPlacementNode(self: *DocumentState, nodes: *std.ArrayList(Node), parent_id: NodeId, page_id: NodeId, input: Value, origin: ?model.SourceOrigin) !void {
        if (input.presentationType() == null) return error.InvalidValueTag;
        var value = try input.clone(self.allocator);
        errdefer value.deinit(self.allocator);
        try nodes.append(self.allocator, .{
            .id = self.graph.next_id + @as(NodeId, @intCast(nodes.items.len)),
            .kind = .object,
            .name = "placement",
            .attached = true,
            .placement = .{
                .value = value,
                .parent_id = parent_id,
                .page_id = page_id,
                .display = if (input == .group) .group else .pending,
            },
            .origin = origin,
        });
    }

    /// Attribute every placement created by an invocation to its call site,
    /// including side effects that are not reachable from its return value.
    /// Earlier placements passed as arguments retain their own source.
    pub fn markCreatedObjectOrigins(self: *DocumentState, start_index: usize, origin: model.SourceOrigin) !void {
        const nodes = self.graph.nodes.items[start_index..];
        if (nodes.len == 0) return;
        const owned_origin = try self.copyOrigin(origin);
        for (nodes) |*node| {
            if (node.kind == .object) node.origin = owned_origin;
        }
    }

    pub fn setNodeFieldValue(self: *DocumentState, node_id: NodeId, key: []const u8, value: Value) !void {
        return self.setNodeFieldValueWithOrigin(node_id, key, value, 0, null);
    }

    pub fn setNodeFieldValueWithOrigin(
        self: *DocumentState,
        node_id: NodeId,
        key: []const u8,
        value: Value,
        scope_depth: u32,
        origin: ?model.SourceOrigin,
    ) !void {
        try self.defineNodeFieldPath(node_id, key, key, value, scope_depth, origin);
    }

    pub fn conflictingPropertyDefinition(self: *DocumentState, node_id: NodeId, path: []const u8) ?model.PropertyDefinition {
        const node = self.getNode(node_id) orelse return null;
        for (node.property_definitions.items) |definition| {
            if (model.PropertyPath.intersects(definition.path, path)) return definition;
        }
        return null;
    }

    // The field is a materialized value. Definitions retain the exact paths
    // that supplied it, independently of defaults and sibling definitions.
    // Document and page settings take writes in source order: a later write
    // replaces the definitions it overlaps. Other nodes are defined once.
    pub fn defineNodeFieldPath(
        self: *DocumentState,
        node_id: NodeId,
        key: []const u8,
        path: []const u8,
        value: Value,
        scope_depth: u32,
        origin: ?model.SourceOrigin,
    ) !void {
        const node = self.getNode(node_id) orelse return error.UnknownNode;
        const settings = node.kind == .document or node.kind == .page;
        if (!settings and self.conflictingPropertyDefinition(node_id, path) != null) return error.DuplicatePropertyDefinition;
        if (settings) {
            var kept: usize = 0;
            for (node.property_definitions.items) |definition| {
                if (model.PropertyPath.intersects(definition.path, path)) {
                    self.allocator.free(definition.path);
                    continue;
                }
                node.property_definitions.items[kept] = definition;
                kept += 1;
            }
            node.property_definitions.shrinkRetainingCapacity(kept);
        }
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        var owned_value = try value.clone(self.allocator);
        errdefer owned_value.deinit(self.allocator);
        try node.property_definitions.ensureUnusedCapacity(self.allocator, 1);
        for (node.fields.items) |*field| {
            if (!std.mem.eql(u8, field.key, key)) continue;
            field.value.deinit(self.allocator);
            field.value = owned_value;
            node.property_definitions.appendAssumeCapacity(.{ .path = owned_path, .origin = origin });
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try node.fields.append(self.allocator, .{
            .key = owned_key,
            .value = owned_value,
            .scope_depth = scope_depth,
            .origin = origin,
        });
        node.property_definitions.appendAssumeCapacity(.{ .path = owned_path, .origin = origin });
    }

    /// Materialize group composition constraints once, after evaluation and before
    /// constraint-update normalization. Repeated calls do not recreate masked
    /// candidates. Anchor selection is deferred to the page layout policy.
    pub fn collectDefaultAlignments(self: *DocumentState) !void {
        if (self.constraints.default_alignments_collected) return;
        var candidates = std.ArrayList(Constraint).empty;
        defer candidates.deinit(self.allocator);
        for (self.graph.nodes.items) |node| {
            if (node.kind != .object or !model.isGroupNode(&node)) continue;
            group_composition.collect(self, &node, &candidates) catch |err| {
                if (err != error.InvalidGroupSplit) return err;
                try self.addValidationDiagnostic(.@"error", null, node.id, node.origin, .{
                    .report = .{
                        .code = .InvalidGroupSplit,
                        .message = try self.allocator.dupe(u8, "a composed group requires at least two live placements and finite spacing; equal splits require non-negative spacing"),
                    },
                });
                return err;
            };
        }
        try self.constraints.active.appendSlice(self.allocator, candidates.items);
        self.constraints.default_alignments_collected = true;
    }

    pub fn getNodeField(self: *DocumentState, node_id: NodeId, key: []const u8) ?Value {
        const node = self.getNode(node_id) orelse return null;
        return nodeField(node, key);
    }

    /// The page-level binding that first held `node_id`: `item` for
    /// `let item = text!("A")`, `card.title` for a placement in a record
    /// field. Placements bound only inside functions have none.
    pub fn placementBinding(self: *const DocumentState, node_id: NodeId) ?[]const u8 {
        for (self.source_map.objects.items) |source| {
            if (source.node_id == node_id and source.binding_base == null and source.path.len > 0) return source.path;
        }
        return null;
    }

    pub fn addObjectSource(
        self: *DocumentState,
        node_id: NodeId,
        page_id: NodeId,
        module_id: SourceModuleId,
        path: []const u8,
        binding_base: ?[]const u8,
        span: ast.Span,
    ) !void {
        try self.source_map.objects.append(self.allocator, .{
            .node_id = node_id,
            .page_id = page_id,
            .module_id = module_id,
            .path = try self.copyString(path),
            .binding_base = if (binding_base) |base| try self.copyString(base) else null,
            .span_start = span.start,
            .span_end = span.end,
        });
    }

    pub fn addPageSource(
        self: *DocumentState,
        page_id: NodeId,
        module_id: SourceModuleId,
        path: []const u8,
        span: ast.Span,
    ) !void {
        const origin = try self.copyOrigin(self.sourceOrigin(module_id, span));
        try self.source_map.pages.append(self.allocator, .{
            .page_id = page_id,
            .module_id = module_id,
            .path = try self.copyString(path),
            .span_start = span.start,
            .span_end = span.end,
        });
        if (self.getNode(page_id)) |page| page.origin = origin;
    }

    pub fn labelDiagnostics(self: *DocumentState, start: usize, label: []const u8) !void {
        for (self.diagnostics.entries.items[start..]) |*entry| {
            const owned = try self.allocator.dupe(u8, label);
            if (entry.origin) |*origin| {
                if (origin.label) |previous| self.allocator.free(previous);
                origin.label = owned;
            } else entry.origin = .{ .label = owned };
        }
    }

    pub fn addValidationDiagnostic(
        self: *DocumentState,
        severity: DiagnosticSeverity,
        page_id: ?NodeId,
        node_id: ?NodeId,
        origin: ?model.SourceOrigin,
        data: Diagnostic.Data,
    ) !void {
        var diagnostic = Diagnostic{
            .phase = .validation,
            .severity = severity,
            .page_id = page_id,
            .node_id = node_id,
            .origin = null,
            .data = data,
        };
        errdefer diagnostic.deinit(self.allocator);
        if (origin) |value| diagnostic.origin = try value.clone(self.allocator);
        try self.diagnostics.addDiagnostic(self.allocator, diagnostic);
    }

    pub fn addRenderDiagnostic(
        self: *DocumentState,
        severity: DiagnosticSeverity,
        page_id: ?NodeId,
        node_id: ?NodeId,
        origin: ?model.SourceOrigin,
        data: Diagnostic.Data,
    ) !void {
        var diagnostic = Diagnostic{
            .phase = .render,
            .severity = severity,
            .page_id = page_id,
            .node_id = node_id,
            .origin = null,
            .data = data,
        };
        errdefer diagnostic.deinit(self.allocator);
        if (origin) |value| diagnostic.origin = try value.clone(self.allocator);
        try self.diagnostics.addDiagnostic(self.allocator, diagnostic);
    }

    pub fn validatePageLocalLayout(self: *DocumentState) !void {
        try self.addPageOwnershipDiagnostics();
        for (self.constraints.active.items) |constraint| {
            // Evaluation rejects non-finite numbers; layout never receives them.
            if (!constraints_store.isFinite(constraint)) {
                try self.addValidationDiagnostic(.@"error", constraint.page_id, constraint.target_node, constraint.origin, .{
                    .report = .{ .code = .NonFiniteNumber, .message = try self.allocator.dupe(u8, "constraint offset is not a finite number") },
                });
                continue;
            }
            try self.addConstraintEndpointOwnershipDiagnostics(constraint);
            try self.addCrossPageConstraintDiagnosticIfKnown(constraint);
        }
    }

    fn addPageOwnershipDiagnostics(self: *DocumentState) !void {
        for (self.graph.nodes.items) |node| {
            if (node.kind != .object) continue;
            const ownership = self.directPageOwnershipInfo(node.id);
            if (ownership.count > 1) {
                const message = try std.fmt.allocPrint(self.allocator, "placement '{s}' belongs to several pages", .{node.name});
                try self.addValidationDiagnostic(.@"error", null, node.id, node.origin, .{
                    .report = .{ .code = .PageOwnershipConflict, .message = message },
                });
            } else if (node.attached and ownership.count == 0) {
                const message = try std.fmt.allocPrint(self.allocator, "placement '{s}' is not on a page", .{node.name});
                try self.addValidationDiagnostic(.@"error", null, node.id, node.origin, .{
                    .report = .{ .code = .PageOwnershipConflict, .message = message },
                });
            }
        }
    }

    fn directPageOwnershipInfo(self: *DocumentState, child_id: NodeId) PageOwnershipInfo {
        if (child_id == 0) return .{};
        const child_index: usize = @intCast(child_id - 1);
        if (child_index >= self.graph.direct_page_ownership.items.len) return .{};
        return self.graph.direct_page_ownership.items[child_index];
    }

    pub fn layoutPageOf(self: *DocumentState, node_id: NodeId) ?NodeId {
        const direct = self.directPageOwnershipInfo(node_id);
        return if (direct.count == 1) direct.first else null;
    }

    fn addCrossPageConstraintDiagnosticIfKnown(self: *DocumentState, constraint: Constraint) !void {
        const target_page = self.layoutPageOf(constraint.target_node) orelse return;
        const source_page = switch (constraint.source) {
            .page => constraint.page_id orelse target_page,
            .node => |source| self.layoutPageOf(source.node_id) orelse return,
        };
        const registered_page = constraint.page_id orelse target_page;
        if (target_page == source_page and target_page == registered_page) return;
        if (self.hasCrossPageConstraintDiagnostic(constraint)) return;

        const target_node = self.getNode(constraint.target_node);
        const target_name = if (target_node) |node| node.name else "unknown";
        const message = try std.fmt.allocPrint(
            self.allocator,
            "the constraint on '{s}' relates page {d} to page {d} but is registered on page {d}",
            .{ target_name, self.pageIndexOf(target_page), self.pageIndexOf(source_page), self.pageIndexOf(registered_page) },
        );
        try self.addValidationDiagnostic(.@"error", target_page, constraint.target_node, constraint.origin, .{
            .report = .{ .code = .ConstraintAcrossPages, .message = message },
        });
    }

    fn addConstraintEndpointOwnershipDiagnostics(self: *DocumentState, constraint: Constraint) !void {
        try self.addConstraintEndpointOwnershipDiagnostic(constraint.target_node, "target", constraint.origin);
        switch (constraint.source) {
            .page => {},
            .node => |source| try self.addConstraintEndpointOwnershipDiagnostic(source.node_id, "source", constraint.origin),
        }
    }

    fn addConstraintEndpointOwnershipDiagnostic(self: *DocumentState, node_id: NodeId, endpoint: []const u8, origin: ?model.SourceOrigin) !void {
        if (self.layoutPageOf(node_id) != null) return;
        const ownership = self.directPageOwnershipInfo(node_id);
        if (ownership.count > 1) return;
        const node = self.getNode(node_id) orelse return;
        if (node.kind != .object) return;
        if (self.hasUnownedLayoutObjectDiagnostic(node_id, origin)) return;
        const message = try std.fmt.allocPrint(
            self.allocator,
            "the constraint {s} '{s}' is not on a page",
            .{ endpoint, node.name },
        );
        try self.addValidationDiagnostic(.@"error", null, node_id, origin orelse node.origin, .{
            .report = .{ .code = .UnownedLayoutObject, .message = message },
        });
    }

    fn hasUnownedLayoutObjectDiagnostic(self: *DocumentState, node_id: NodeId, origin: ?model.SourceOrigin) bool {
        for (self.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.phase != .validation or diagnostic.node_id != node_id) continue;
            switch (diagnostic.data) {
                .report => |data| {
                    if (data.code != .UnownedLayoutObject) continue;
                    if (origin == null) return true;
                    if (diagnostic.origin == null) continue;
                    if (origin.?.eql(diagnostic.origin.?)) return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn hasCrossPageConstraintDiagnostic(self: *DocumentState, constraint: Constraint) bool {
        for (self.diagnostics.entries.items) |diagnostic| {
            if (diagnostic.phase != .validation or diagnostic.node_id != constraint.target_node) continue;
            switch (diagnostic.data) {
                .report => |data| {
                    if (data.code != .ConstraintAcrossPages) continue;
                    if (constraint.origin == null and diagnostic.origin == null) return true;
                    if (constraint.origin == null or diagnostic.origin == null) continue;
                    if (constraint.origin.?.eql(diagnostic.origin.?)) return true;
                },
                else => {},
            }
        }
        return false;
    }

    pub fn getNode(self: *DocumentState, id: NodeId) ?*Node {
        if (id != 0) {
            const index: usize = @intCast(id - 1);
            if (index < self.graph.nodes.items.len and self.graph.nodes.items[index].id == id) {
                return &self.graph.nodes.items[index];
            }
        }
        for (self.graph.nodes.items) |*node| {
            if (node.id == id) return node;
        }
        return null;
    }

    pub fn childrenOf(self: *DocumentState, parent: NodeId) ?[]const NodeId {
        const children = self.graph.contains.get(parent) orelse return null;
        return children.items;
    }

    /// Roots of independent registrations in construction order. A later
    /// adoption does not remove the original registration from this sequence.
    pub fn placementRootsOf(self: *DocumentState, page_id: NodeId) []const NodeId {
        const roots = self.graph.page_placement_roots.get(page_id) orelse return &.{};
        return roots.items;
    }

    pub fn pageIndexOf(self: *DocumentState, page_id: NodeId) usize {
        const node = self.getNode(page_id) orelse unreachable;
        return node.page_index.?;
    }

    pub fn pageCount(self: *DocumentState) usize {
        return self.graph.page_order.items.len;
    }

    pub fn parentPageOf(self: *DocumentState, child_id: NodeId) ?NodeId {
        return self.directPageOwnershipInfo(child_id).first;
    }

    fn previousPageOf(self: *DocumentState, page_id: NodeId) ?NodeId {
        for (self.graph.page_order.items, 0..) |candidate, index| {
            if (candidate != page_id) continue;
            if (index == 0) return null;
            return self.graph.page_order.items[index - 1];
        }
        return null;
    }

    fn ensureValueTag(self: *DocumentState, value: Value, expected: ValueTag, context: []const u8) !void {
        _ = self;
        const actual = std.meta.activeTag(value);
        if (actual != expected) {
            std.debug.print("runtime value type mismatch in {s}: expected {s}, got {s}\n", .{
                context,
                @tagName(expected),
                @tagName(actual),
            });
            return error.InvalidValueTag;
        }
    }

    fn singletonSelection(
        self: *DocumentState,
        allocator: Allocator,
        item_tag: SelectionItemTag,
        provenance: []const u8,
        id: NodeId,
    ) !Selection {
        _ = self;
        var selection = Selection.init(item_tag, provenance);
        try selection.ids.append(allocator, id);
        return selection;
    }

    fn selectDocumentPages(self: *DocumentState, allocator: Allocator, provenance: []const u8) !Selection {
        var selection = Selection.init(.page, provenance);
        for (self.graph.page_order.items) |page_id| {
            try selection.ids.append(allocator, page_id);
        }
        return selection;
    }

    fn selectChildren(self: *DocumentState, allocator: Allocator, parent_id: NodeId, provenance: []const u8) !Selection {
        var selection = Selection.init(.object, provenance);
        errdefer selection.deinit(allocator);
        for (self.childrenOf(parent_id) orelse &.{}) |child_id| {
            const child = self.getNode(child_id) orelse return error.UnknownNode;
            if (child.placement == null) return error.InvalidSelectionScope;
            try selection.ids.append(allocator, child_id);
        }
        return selection;
    }

    fn selectDescendants(self: *DocumentState, allocator: Allocator, parent_id: NodeId, provenance: []const u8) !Selection {
        var selection = Selection.init(.object, provenance);
        errdefer selection.deinit(allocator);
        try self.appendMatchingPlacements(allocator, self.childrenOf(parent_id) orelse &.{}, null, null, false, &selection.ids);
        return selection;
    }

    pub fn select(self: *DocumentState, allocator: Allocator, base: Value, query: Query) !Value {
        try self.ensureValueTag(base, query.input, query.name);
        switch (query.op) {
            .self_placement, .children, .descendants => {
                const node = self.getNode(base.object) orelse return error.UnknownNode;
                if (node.placement == null) return error.InvalidSelectionScope;
            },
            else => {},
        }

        return switch (query.op) {
            .self_placement => .{
                .selection = try self.singletonSelection(allocator, .object, query.name, base.object),
            },
            .previous_page => if (self.previousPageOf(base.page)) |page_id| .{ .page = page_id } else .none,
            .children => .{
                .selection = try self.selectChildren(allocator, base.object, query.name),
            },
            .descendants => .{
                .selection = try self.selectDescendants(allocator, base.object, query.name),
            },
            .document_pages => .{
                .selection = try self.selectDocumentPages(allocator, query.name),
            },
        };
    }

    /// Search registered input values in document construction order. The
    /// execution graph has already waited for every relevant producer.
    pub fn selectTypedPlacements(self: *DocumentState, allocator: Allocator, scope: Value, input: ast.Type) !Selection {
        if (input.kind != .record and input.kind != .group) return error.InvalidSelectionType;
        var result = Selection.init(.object, "typed placements");
        errdefer result.deinit(allocator);
        switch (scope) {
            .document => |id| {
                if (id != self.graph.document_id) return error.InvalidSelectionScope;
                for (self.graph.page_order.items) |page| {
                    try self.appendMatchingPlacements(allocator, self.placementRootsOf(page), input, null, true, &result.ids);
                }
            },
            .page => |id| {
                const node = self.getNode(id) orelse return error.UnknownNode;
                if (node.kind != .page) return error.InvalidSelectionScope;
                try self.appendMatchingPlacements(allocator, self.placementRootsOf(id), input, null, true, &result.ids);
            },
            .object => |id| {
                const node = self.getNode(id) orelse return error.UnknownNode;
                if (node.placement == null) return error.InvalidSelectionScope;
                try self.appendMatchingPlacements(allocator, self.childrenOf(id) orelse &.{}, input, null, false, &result.ids);
            },
            else => return error.InvalidSelectionScope,
        }
        try self.orderSelection(allocator, &result);
        return result;
    }

    /// Set algebra must not make operand order determine numbering order.
    pub fn orderSelection(self: *DocumentState, allocator: Allocator, selection: *Selection) !void {
        for (selection.ids.items) |id| {
            const node = self.getNode(id) orelse return error.UnknownNode;
            if (selection.item_tag == .object and node.placement == null) return error.InvalidSelectionScope;
            if (selection.item_tag == .page and node.kind != .page) return error.InvalidSelectionScope;
        }
        if (selection.ids.items.len < 2) return;
        var wanted = std.AutoHashMap(NodeId, void).init(allocator);
        defer wanted.deinit();
        for (selection.ids.items) |id| try wanted.put(id, {});
        var ordered = std.ArrayList(NodeId).empty;
        errdefer ordered.deinit(allocator);
        try ordered.ensureTotalCapacity(allocator, wanted.count());
        for (self.graph.page_order.items) |page| {
            if (selection.item_tag == .page) {
                if (wanted.contains(page)) try ordered.append(allocator, page);
            } else try self.appendMatchingPlacements(allocator, self.placementRootsOf(page), null, &wanted, true, &ordered);
        }
        if (ordered.items.len != wanted.count()) return error.InvalidSelectionScope;
        selection.ids.deinit(allocator);
        selection.ids = ordered;
    }

    fn appendMatchingPlacements(
        self: *DocumentState,
        allocator: Allocator,
        roots: []const NodeId,
        input: ?ast.Type,
        wanted: ?*const std.AutoHashMap(NodeId, void),
        construction_order: bool,
        result: *std.ArrayList(NodeId),
    ) !void {
        var pending = std.ArrayList(NodeId).empty;
        defer pending.deinit(allocator);
        try pending.appendSlice(allocator, roots);
        std.mem.reverse(NodeId, pending.items);
        while (pending.pop()) |id| {
            const node = self.getNode(id) orelse return error.UnknownNode;
            const placement = node.placement orelse return error.InvalidSelectionScope;
            const matches = if (input) |ty|
                if (placement.value.presentationType()) |actual| ast.Type.accepts(ty, actual) else false
            else if (wanted) |ids| ids.contains(id) else true;
            if (matches) try result.append(allocator, id);
            if (construction_order and placement.adopted_group) continue;
            const children = self.childrenOf(id) orelse continue;
            const start = pending.items.len;
            try pending.appendSlice(allocator, children);
            std.mem.reverse(NodeId, pending.items[start..]);
        }
    }
};

fn findStatement(module: *const ast.Module, span: ast.Span) ?*const ast.Statement {
    if (findStatementInList(module.document_statements.items, span)) |statement| return statement;
    for (module.functions.items) |*function| {
        if (findStatementInList(function.statements.items, span)) |statement| return statement;
    }
    for (module.pages.items) |*page| {
        if (findStatementInList(page.statements.items, span)) |statement| return statement;
    }
    return null;
}

fn findStatementInList(statements: []const ast.Statement, span: ast.Span) ?*const ast.Statement {
    for (statements) |*statement| {
        if (statement.span.start == span.start and statement.span.end == span.end) return statement;
        var blocks = statement.blocks();
        while (blocks.next()) |block| if (findStatementInList(block, span)) |nested| return nested;
    }
    return null;
}
