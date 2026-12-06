const std = @import("std");
const types = @import("language_type");

const Type = types.Type;

pub const PrimitiveCall = enum {
    pagectx,
    docctx,
    current_scope,
    select,
    selection,
    previous_page,
    pages,
    anchor,
    page_anchor,
    min,
    max,
    str,
    replace,
    str_contains,
    str_before,
    str_after,
    readlines,
    asset_path,
    foreach,
    selection_filter,
    foreach_enumerate,
    fold,
    join,
    first,
    page_index,
    page_count,
    selection_empty,
    selection_count,
    group,
    group_placed,
    new_page,
    place_on,
    draw_when,
    constraints,
    report_error,
    report_warning,
    path,
};

/// How a primitive reads the document's page collection.
pub const PageRead = enum {
    none,
    /// Positions or neighbours of pages: a read of the collection.
    order,
    /// The members as a snapshot Selection: a selection read.
    members,
};

/// How a primitive registers placements.
pub const Placement = enum {
    none,
    /// Registers its presentation argument on a page.
    register,
    /// Groups existing placements under a new parent.
    adopt,
    /// Registers what its operand creates and defers a drawing predicate.
    defer_drawing,
};

/// The effects of a primitive beyond computing its result from its
/// arguments. Type checking, the abstract interpretation of execution and
/// evaluation all derive their primitive-specific rules from this record.
pub const Effects = struct {
    reads_pages: PageRead = .none,
    /// Reads the placements of the type argument within the scope argument.
    reads_placements: bool = false,
    /// Reads external files.
    reads_files: bool = false,
    /// Depends on whether the caller runs in a document or a page unit.
    reads_caller_scope: bool = false,
    /// Requires the current page; only page units provide one.
    requires_current_page: bool = false,
    creates_page: bool = false,
    placement: Placement = .none,
    reports_diagnostics: bool = false,

    pub fn placesObjects(self: Effects) bool {
        return self.placement != .none;
    }

    /// Display functions read their input and the document but change
    /// nothing and read no external input.
    pub fn usableInDisplay(self: Effects) bool {
        return self.placement == .none and !self.creates_page and !self.reads_files and !self.reports_diagnostics;
    }

    /// Writes that change the document a layout is computed from.
    pub fn writesLayoutInput(self: Effects) bool {
        return self.placement != .none or self.creates_page;
    }
};

/// The `max_arity` of a primitive whose last parameter takes any number of
/// trailing positional arguments.
pub const variadic_arity = 255;

pub const PrimitiveDescriptor = struct {
    op: PrimitiveCall,
    name: []const u8,
    min_arity: u8,
    max_arity: u8,
    arg_names: []const []const u8,
    arg_types: []const Type,
    type_module: ?[]const u8 = null,
    type_parameter_count: u8 = 0,
    result_type: ?Type,
    result_policy: PrimitiveResultPolicy = .declared,
    result_arg_index: usize = 0,
    callback: ?PrimitiveCallbackSpec = null,
    effects: Effects = .{},
    summary: []const u8,
};

pub const PrimitiveResultPolicy = enum {
    declared,
    first_selection_item,
    first_arg,
    // Callback results preserve this type, not the argument value or its facts.
    argument_type,
    // `select<T>(scope)` searches placements whose input type is `T`.
    typed_search,
    // A one-element selection of the placement argument, preserving its type.
    singleton_selection,
    placement,
};

pub const PrimitiveCallbackSpec = struct {
    function_arg_index: usize,
    supplied_arg_count: usize,
    expected_result_type: ?Type = null,
};

const primitive_descriptors = [_]PrimitiveDescriptor{
    .{ .op = .pagectx, .name = "pagectx", .min_arity = 0, .max_arity = 0, .arg_names = &.{}, .arg_types = &.{}, .result_type = Type.page, .effects = .{ .reads_caller_scope = true, .requires_current_page = true }, .summary = "Return the current page context" },
    .{ .op = .docctx, .name = "docctx", .min_arity = 0, .max_arity = 0, .arg_names = &.{}, .arg_types = &.{}, .result_type = Type.document, .summary = "Return the current document context" },
    .{ .op = .current_scope, .name = "current_scope", .min_arity = 0, .max_arity = 0, .arg_names = &.{}, .arg_types = &.{}, .result_type = Type.scope, .effects = .{ .reads_caller_scope = true }, .summary = "Return the page of the enclosing page block, or the document in a document block" },
    .{ .op = .select, .name = "select", .min_arity = 1, .max_arity = 1, .arg_names = &.{"scope"}, .arg_types = &.{Type.any}, .type_parameter_count = 1, .result_type = Type.selection(.any), .result_policy = .typed_search, .effects = .{ .reads_placements = true }, .summary = "Select typed placements within a document, page, or placement subtree" },
    .{ .op = .selection, .name = "selection", .min_arity = 1, .max_arity = 1, .arg_names = &.{"placement"}, .arg_types = &.{Type.any}, .result_type = Type.selection(.any), .result_policy = .singleton_selection, .summary = "Return a placement as a one-element Selection of its own type" },
    .{ .op = .previous_page, .name = "previous_page", .min_arity = 1, .max_arity = 1, .arg_names = &.{"page"}, .arg_types = &.{Type.page}, .result_type = .{ .kind = .optional, .optional_child = @constCast(&Type.page) }, .effects = .{ .reads_pages = .order }, .summary = "Return the previous page, or none for the first page" },
    .{ .op = .pages, .name = "pages", .min_arity = 0, .max_arity = 0, .arg_names = &.{}, .arg_types = &.{}, .result_type = Type.selection(.page), .effects = .{ .reads_pages = .members }, .summary = "Select all pages of the document in page order" },
    .{ .op = .anchor, .name = "anchor", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "placement", "anchor_name" }, .arg_types = &.{ Type.any, Type.string }, .result_type = Type.anchor, .summary = "Return a placement anchor" },
    .{ .op = .page_anchor, .name = "page_anchor", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "page", "anchor_name" }, .arg_types = &.{ Type.page, Type.string }, .result_type = Type.anchor, .summary = "Return a page anchor" },
    .{ .op = .min, .name = "min", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "left", "right" }, .arg_types = &.{ Type.number, Type.number }, .result_type = Type.number, .summary = "Return the smaller number" },
    .{ .op = .max, .name = "max", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "left", "right" }, .arg_types = &.{ Type.number, Type.number }, .result_type = Type.number, .summary = "Return the larger number" },
    .{ .op = .str, .name = "str", .min_arity = 1, .max_arity = 1, .arg_names = &.{"value"}, .arg_types = &.{Type.number}, .result_type = Type.string, .summary = "Convert a number to string" },
    .{ .op = .replace, .name = "replace", .min_arity = 3, .max_arity = 3, .arg_names = &.{ "text", "old", "new" }, .arg_types = &.{ Type.string, Type.string, Type.string }, .result_type = Type.string, .summary = "Replace all string occurrences" },
    .{ .op = .str_contains, .name = "str_contains", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "text", "needle" }, .arg_types = &.{ Type.string, Type.string }, .result_type = Type.boolean, .summary = "Return whether a string contains another string" },
    .{ .op = .str_before, .name = "str_before", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "text", "needle" }, .arg_types = &.{ Type.string, Type.string }, .result_type = Type.string, .summary = "Return the text before the first occurrence of a string" },
    .{ .op = .str_after, .name = "str_after", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "text", "needle" }, .arg_types = &.{ Type.string, Type.string }, .result_type = Type.string, .summary = "Return the text after the first occurrence of a string" },
    .{ .op = .readlines, .name = "readlines", .min_arity = 1, .max_arity = 1, .arg_names = &.{"path"}, .arg_types = &.{Type.string}, .result_type = Type.string, .effects = .{ .reads_files = true }, .summary = "Read a text file from the asset base directory" },
    .{ .op = .asset_path, .name = "asset_path", .min_arity = 1, .max_arity = 1, .arg_names = &.{"path"}, .arg_types = &.{Type.string}, .result_type = Type.string, .summary = "Resolve an asset path relative to the current source module" },
    .{ .op = .foreach, .name = "foreach", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "selection", "callback" }, .arg_types = &.{ Type.selection(.any), Type.function }, .result_type = Type.selection(.any), .result_policy = .first_arg, .callback = .{ .function_arg_index = 1, .supplied_arg_count = 1 }, .summary = "Call a callback once for every item in a finite Selection snapshot" },
    .{ .op = .selection_filter, .name = "selection_filter", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "selection", "predicate" }, .arg_types = &.{ Type.selection(.any), Type.function }, .result_type = Type.selection(.any), .result_policy = .first_arg, .callback = .{ .function_arg_index = 1, .supplied_arg_count = 1, .expected_result_type = Type.boolean }, .summary = "Retain items satisfying a predicate in finite selection order" },
    .{ .op = .foreach_enumerate, .name = "foreach_enumerate", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "selection", "callback" }, .arg_types = &.{ Type.selection(.any), Type.function }, .result_type = Type.selection(.any), .result_policy = .first_arg, .callback = .{ .function_arg_index = 1, .supplied_arg_count = 2 }, .summary = "Call a callback once for every item in a finite Selection snapshot with a one-based index" },
    .{ .op = .fold, .name = "fold", .min_arity = 3, .max_arity = 3, .arg_names = &.{ "selection", "initial", "callback" }, .arg_types = &.{ Type.selection(.any), Type.any, Type.function }, .result_type = null, .result_policy = .argument_type, .result_arg_index = 1, .callback = .{ .function_arg_index = 2, .supplied_arg_count = 2 }, .summary = "Fold a finite Selection snapshot while preserving the initial accumulator type" },
    .{ .op = .join, .name = "join", .min_arity = 3, .max_arity = 3, .arg_names = &.{ "selection", "separator", "callback" }, .arg_types = &.{ Type.selection(.any), Type.string, Type.function }, .result_type = Type.string, .callback = .{ .function_arg_index = 2, .supplied_arg_count = 1, .expected_result_type = Type.string }, .summary = "Map a finite Selection snapshot to strings and join them" },
    .{ .op = .first, .name = "first", .min_arity = 1, .max_arity = 1, .arg_names = &.{"selection"}, .arg_types = &.{Type.selection(.any)}, .result_type = null, .result_policy = .first_selection_item, .summary = "Get the first element of a Selection" },
    .{ .op = .page_index, .name = "page_index", .min_arity = 1, .max_arity = 1, .arg_names = &.{"page"}, .arg_types = &.{Type.page}, .result_type = Type.number, .effects = .{ .reads_pages = .order }, .summary = "Return a page's one-based document index" },
    .{ .op = .page_count, .name = "page_count", .min_arity = 1, .max_arity = 1, .arg_names = &.{"document"}, .arg_types = &.{Type.document}, .result_type = Type.number, .effects = .{ .reads_pages = .order }, .summary = "Return the number of pages in a document" },
    .{ .op = .selection_empty, .name = "selection_empty", .min_arity = 1, .max_arity = 1, .arg_names = &.{"selection"}, .arg_types = &.{Type.selection(.any)}, .result_type = Type.boolean, .summary = "Return whether a Selection has no members" },
    .{ .op = .selection_count, .name = "selection_count", .min_arity = 1, .max_arity = 1, .arg_names = &.{"selection"}, .arg_types = &.{Type.selection(.any)}, .result_type = Type.number, .summary = "Return the number of members in a Selection" },
    .{ .op = .group, .name = "group", .min_arity = 1, .max_arity = 255, .arg_names = &.{"child"}, .arg_types = &.{Type.any}, .result_type = .{ .kind = .group }, .summary = "Combine unplaced presentation values, preserving each child type and position" },
    .{ .op = .group_placed, .name = "group!", .min_arity = 0, .max_arity = 255, .arg_names = &.{"child"}, .arg_types = &.{Type.any}, .result_type = null, .effects = .{ .placement = .adopt }, .summary = "Group existing same-page roots without copying their identities or constraints" },
    .{ .op = .new_page, .name = "new_page", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "document", "title" }, .arg_types = &.{ Type.document, Type.string }, .result_type = Type.page, .effects = .{ .creates_page = true }, .summary = "Create a page in the scheduled document graph" },
    .{ .op = .place_on, .name = "place_on!", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "page", "value" }, .arg_types = &.{ Type.page, Type.any }, .result_type = null, .result_policy = .placement, .result_arg_index = 1, .effects = .{ .placement = .register }, .summary = "Place an immutable presentation value on a page" },
    .{ .op = .constraints, .name = "constraints", .min_arity = 0, .max_arity = 255, .arg_names = &.{"constraint_set"}, .arg_types = &.{Type.constraints}, .result_type = Type.constraints, .summary = "Bundle a ConstraintSet" },
    .{ .op = .report_error, .name = "report_error", .min_arity = 1, .max_arity = 1, .arg_names = &.{"message"}, .arg_types = &.{Type.string}, .result_type = Type.string, .effects = .{ .reports_diagnostics = true }, .summary = "Report error diagnostics from user-defined checks" },
    .{ .op = .report_warning, .name = "report_warning", .min_arity = 1, .max_arity = 1, .arg_names = &.{"message"}, .arg_types = &.{Type.string}, .result_type = Type.string, .effects = .{ .reports_diagnostics = true }, .summary = "Report warning diagnostics from user-defined checks" },
    .{ .op = .path, .name = "path", .min_arity = 1, .max_arity = 255, .arg_names = &.{"command"}, .arg_types = &.{Type.recordType("PathCommand")}, .type_module = "std:graphics/types", .result_type = Type.path, .summary = "Build an immutable vector path from path commands" },
};

// These operations are reached only through elaborated syntax, never value names.
const syntax_descriptors = [_]PrimitiveDescriptor{
    .{ .op = .draw_when, .name = "draw_when!", .min_arity = 2, .max_arity = 2, .arg_names = &.{ "operand", "predicate" }, .arg_types = &.{ Type.any, Type.function }, .result_type = null, .result_policy = .first_arg, .callback = .{ .function_arg_index = 1, .supplied_arg_count = 0, .expected_result_type = Type.boolean }, .effects = .{ .placement = .defer_drawing }, .summary = "Evaluate an operand once and defer a read-only drawing predicate for placements created during that evaluation" },
};

comptime {
    validateDescriptors(PrimitiveCall, &(primitive_descriptors ++ syntax_descriptors));
    for (primitive_descriptors ++ syntax_descriptors) |descriptor| {
        // `arg_names` are the public parameter names of named arguments.
        if (descriptor.max_arity != variadic_arity and (descriptor.arg_names.len != descriptor.max_arity or descriptor.min_arity != descriptor.max_arity))
            @compileError("a fixed-arity primitive names each of its parameters and has no defaults: " ++ descriptor.name);
        if (descriptor.max_arity == variadic_arity and descriptor.arg_names.len != 1)
            @compileError("a variadic primitive names its one repeated parameter: " ++ descriptor.name);
        if (descriptor.effects.requires_current_page and !descriptor.effects.reads_caller_scope)
            @compileError("a current-page requirement depends on the caller scope: " ++ descriptor.name);
        // A name ends in '!' exactly when the operation places objects.
        if (descriptor.effects.placesObjects() != std.mem.endsWith(u8, descriptor.name, "!"))
            @compileError("a primitive name ends in '!' if and only if it places objects: " ++ descriptor.name);
    }
}

fn validateDescriptors(comptime Op: type, comptime descriptors: anytype) void {
    @setEvalBranchQuota(20000);
    const field_names = std.meta.fieldNames(Op);
    var seen: [field_names.len]bool = undefined;
    @memset(&seen, false);
    for (descriptors, 0..) |descriptor, index| {
        const op_index = std.meta.fieldIndex(Op, @tagName(descriptor.op)).?;
        if (seen[op_index]) @compileError("duplicate descriptor for " ++ @tagName(descriptor.op));
        seen[op_index] = true;
        for (descriptors[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, descriptor.name))
                @compileError("duplicate descriptor name: " ++ descriptor.name);
        }
    }
    for (field_names, 0..) |field_name, index| {
        if (!seen[index]) @compileError("missing descriptor for " ++ field_name);
    }
}

pub fn primitiveDescriptors() []const PrimitiveDescriptor {
    return &primitive_descriptors;
}

/// The descriptor of a resolved primitive operation.
pub fn descriptorFor(op: PrimitiveCall) PrimitiveDescriptor {
    inline for (primitive_descriptors ++ syntax_descriptors) |descriptor| {
        if (descriptor.op == op) return descriptor;
    }
    unreachable;
}

pub fn lookupPrimitiveCall(name: []const u8) ?PrimitiveDescriptor {
    inline for (primitive_descriptors) |descriptor| {
        if (std.mem.eql(u8, name, descriptor.name)) return descriptor;
    }
    return null;
}

/// The intrinsic name of the contextual keyword `page` as an expression.
pub const contextual_page_name = "page";

pub fn lookupSyntaxCall(name: []const u8) ?PrimitiveDescriptor {
    inline for (syntax_descriptors) |descriptor| {
        if (std.mem.eql(u8, name, descriptor.name)) return descriptor;
    }
    if (std.mem.eql(u8, name, contextual_page_name)) {
        var current = lookupPrimitiveCall("pagectx").?;
        current.name = contextual_page_name;
        current.summary = "The current page";
        return current;
    }
    var descriptor = lookupPrimitiveCall(name) orelse return null;
    // The core constructor also builds the empty immutable settings value.
    if (descriptor.op == .group) descriptor.min_arity = 0;
    return descriptor;
}

pub fn primitiveArgType(descriptor: PrimitiveDescriptor, index: usize) ?Type {
    if (descriptor.arg_types.len == 0)
        return null
    else if (index < descriptor.arg_types.len)
        return descriptor.arg_types[index]
    else
        return descriptor.arg_types[descriptor.arg_types.len - 1];
}

pub fn primitiveResultType(descriptor: PrimitiveDescriptor) ?Type {
    return descriptor.result_type;
}
