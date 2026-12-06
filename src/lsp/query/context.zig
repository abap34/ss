const std = @import("std");
const ast = @import("ast");

const scanner = @import("../../syntax/scanner.zig");
const cursor = @import("cursor.zig");
const source_query = @import("source.zig");
const types = @import("types.zig");

pub const Context = struct {
    target: []u8,
    target_kind: ?cursor.SourceNameKind = null,
    qualifier: ?[]u8 = null,
    construction: ?ast.RecordExpr = null,
    patch: ?ast.PatchExpr = null,
    parsed: source_query.ParsedSource = .{},
    offset: usize,
    semantic_offset: usize,
    reference_offset: ?usize = null,
    budget: ?types.QueryBudget = null,

    pub fn init(allocator: std.mem.Allocator, req: types.SourceRequest) !Context {
        return initWithBudget(allocator, req, null);
    }

    pub fn initWithBudget(allocator: std.mem.Allocator, req: types.SourceRequest, budget: ?types.QueryBudget) !Context {
        return initWithParsed(allocator, req, try source_query.ParsedSource.parse(allocator, req, budget), budget);
    }

    pub fn initFromSnapshot(allocator: std.mem.Allocator, snapshot: anytype, req: types.SourceRequest, budget: ?types.QueryBudget) !Context {
        var result = try initWithParsed(allocator, req, try source_query.ParsedSource.init(allocator, snapshot, req, budget), budget);
        if (snapshot.moduleForPath(req.path)) |fact| result.semantic_offset = fact.offset(req.offset);
        return result;
    }

    fn initWithParsed(allocator: std.mem.Allocator, req: types.SourceRequest, source: source_query.ParsedSource, budget: ?types.QueryBudget) !Context {
        var parsed = source;
        errdefer parsed.deinit(allocator);
        const parsed_module = parsed.module();
        const target = try targetAtOffset(allocator, req.source, req.offset, parsed_module, budget) orelse return error.NoQueryTarget;
        return .{
            .target = target.text,
            .target_kind = target.kind,
            .qualifier = target.qualifier,
            .construction = target.construction,
            .patch = target.patch,
            .reference_offset = target.reference_offset,
            .parsed = parsed,
            .offset = req.offset,
            .semantic_offset = req.offset,
            .budget = budget,
        };
    }

    pub fn deinit(self: *Context, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        if (self.qualifier) |qualifier| allocator.free(qualifier);
        self.parsed.deinit(allocator);
    }

    pub fn expired(self: *const Context) bool {
        return if (self.budget) |value| value.expired() else false;
    }

    pub fn module(self: *const Context) ?*const ast.Module {
        return self.parsed.module();
    }

    pub fn qualifiedCallableAlias(self: *const Context) ?[]const u8 {
        if (self.kindIs(.callable_name)) return self.qualifier;
        const parsed = self.module() orelse return null;
        return cursor.qualifiedCallableQualifierForName(self.budget, parsed, self.offset);
    }

    pub fn isQualifiedCallableQualifier(self: *const Context) bool {
        if (self.kindIs(.callable_qualifier)) return true;
        const parsed = self.module() orelse return false;
        return cursor.isQualifiedCallableQualifierAt(self.budget, parsed, self.offset);
    }

    pub fn isImportAlias(self: *const Context) bool {
        if (self.kindIs(.import_alias)) return true;
        const parsed = self.module() orelse return false;
        return cursor.isImportAliasAt(self.budget, parsed, self.offset);
    }

    pub fn importSpecAtOffset(self: *const Context) bool {
        if (self.kindIs(.import_spec)) return true;
        const parsed = self.module() orelse return false;
        return cursor.importSpecAt(self.budget, parsed, self.offset) != null;
    }

    pub fn targetKindIs(self: *const Context, kind: cursor.SourceNameKind) bool {
        return self.kindIs(kind);
    }

    pub fn typeParameter(self: *const Context) ?ast.TypeParameter {
        if (!self.kindIs(.type_name) and !self.kindIs(.type_parameter)) return null;
        const parsed = self.module() orelse return null;
        return cursor.visibleTypeParameter(self.budget, parsed, self.offset, self.target);
    }

    pub fn isValueName(self: *const Context) bool {
        return self.target_kind == null or self.kindIs(.identifier) or self.kindIs(.callable_name);
    }

    fn kindIs(self: *const Context, kind: cursor.SourceNameKind) bool {
        return if (self.target_kind) |target_kind| target_kind == kind else false;
    }
};

const TargetAtOffset = struct {
    text: []u8,
    kind: ?cursor.SourceNameKind = null,
    qualifier: ?[]u8 = null,
    construction: ?ast.RecordExpr = null,
    patch: ?ast.PatchExpr = null,
    reference_offset: ?usize = null,
};

fn targetAtOffset(allocator: std.mem.Allocator, text: []const u8, offset: usize, program: ?*const ast.Module, budget: ?types.QueryBudget) !?TargetAtOffset {
    if (program) |parsed| {
        if (cursor.sourceNameAt(budget, parsed, offset)) |target| {
            const name = try allocator.dupe(u8, target.text);
            errdefer allocator.free(name);
            return .{
                .text = name,
                .kind = target.kind,
                .qualifier = if (target.qualifier) |qualifier| try allocator.dupe(u8, qualifier) else null,
                .construction = target.construction,
                .patch = target.patch,
                .reference_offset = target.reference_offset,
            };
        }
    }
    // Use the same lexer as the bounded fallback. Skipped comments and block
    // strings cannot turn into names just because they contain identifier bytes.
    var tokens = scanner.tokens(text);
    while (true) {
        if (budget) |value| if (value.expired()) return null;
        const token = tokens.next() orelse return null;
        if (token.span.start > offset) return null;
        if (token.span.end < offset) continue;
        if (token.kind != .identifier) return null;
        return .{ .text = try allocator.dupe(u8, text[token.span.start..token.span.end]) };
    }
}
