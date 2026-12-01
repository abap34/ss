const std = @import("std");
const ast = @import("ast");

// Keys and names borrow one syntax generation. Nested lambdas contribute their
// free references to the enclosing lambda, excluding that lambda's parameters.
pub const Index = struct {
    allocator: std.mem.Allocator,
    lambdas: std.AutoHashMap(*const ast.Expr, []const []const u8),

    pub fn init(allocator: std.mem.Allocator) Index {
        return .{ .allocator = allocator, .lambdas = .init(allocator) };
    }

    pub fn deinit(self: *Index) void {
        var values = self.lambdas.valueIterator();
        while (values.next()) |captured| self.allocator.free(captured.*);
        self.lambdas.deinit();
    }

    pub fn names(self: *const Index, lambda: ast.LambdaExpr) ?[]const []const u8 {
        return self.lambdas.get(lambda.body);
    }

    pub fn collectModule(self: *Index, module: ast.Module) !void {
        for (module.constants.items) |constant| try self.expr(constant.value, null);
        for (module.functions.items) |function| try self.collectFunction(function);
        for (module.types.items) |record| try self.fields(record.fields.items);
        try self.statements(module.document_statements.items);
        for (module.pages.items) |page| try self.statements(page.statements.items);
    }

    pub fn collectFunction(self: *Index, function: ast.FunctionDecl) !void {
        for (function.params.items) |param| {
            if (param.default_value) |value| try self.expr(value.*, null);
        }
        try self.statements(function.statements.items);
    }

    pub fn collectRecord(self: *Index, record: ast.TypeDecl) !void {
        try self.fields(record.fields.items);
    }

    fn fields(self: *Index, items: []const ast.FieldDecl) !void {
        for (items) |field| {
            if (field.default_value) |value| try self.expr(value.*, null);
        }
    }

    fn statements(self: *Index, items: []const ast.Statement) anyerror!void {
        try ast.walkStatements(items, &Collector{ .index = self, .references = null });
    }

    pub fn lambdaNames(self: *Index, lambda: ast.LambdaExpr) anyerror![]const []const u8 {
        if (self.names(lambda)) |existing| return existing;
        const result = try self.expressionNames(lambda.body.*, lambda.params.items);
        errdefer self.allocator.free(result);
        try self.lambdas.put(lambda.body, result);
        return result;
    }

    pub fn expressionNames(self: *Index, value: ast.Expr, parameters: []const ast.ParamDecl) anyerror![]const []const u8 {
        var references = References{
            .allocator = self.allocator,
            .parameters = .init(self.allocator),
            .free = .{},
        };
        defer references.parameters.deinit();
        defer references.free.deinit(self.allocator);
        for (parameters) |param| try references.parameters.put(param.name, {});
        try self.expr(value, &references);
        return self.allocator.dupe([]const u8, references.free.keys());
    }

    fn expr(self: *Index, value: ast.Expr, references: ?*References) anyerror!void {
        try value.walk(&Collector{ .index = self, .references = references });
    }
};

const Collector = struct {
    index: *Index,
    references: ?*References,

    pub fn enter(self: *const Collector, value: *const ast.Expr) !bool {
        switch (value.*) {
            .ident => |ident| if (self.references) |refs| try refs.add(ident.name),
            .lambda => |lambda| {
                // A nested lambda contributes its own free names, not its body.
                const nested = try self.index.lambdaNames(lambda);
                if (self.references) |refs| for (nested) |name| try refs.add(name);
                return false;
            },
            .call => |call| if (!call.callee.isQualified() and call.callee.resolution == .lexical) {
                if (self.references) |refs| try refs.add(call.callee.name);
            },
            else => {},
        }
        return true;
    }
};

const References = struct {
    allocator: std.mem.Allocator,
    parameters: std.StringHashMap(void),
    free: std.array_hash_map.String(void),

    fn add(self: *References, name: []const u8) !void {
        if (!self.parameters.contains(name)) try self.free.put(self.allocator, name, {});
    }
};
