const std = @import("std");
const common = @import("common.zig");
const traversal = @import("traversal.zig");
const Allocator = std.mem.Allocator;

// The surface tree retains sugar; the expanded tree cannot represent it.
pub fn Tree(comptime surface: bool) type {
    return struct {
        pub const types = common.types;
        pub const Type = common.Type;
        pub const GroupComposition = common.GroupComposition;
        pub const HoleId = common.HoleId;
        pub const TopLevelItem = if (surface) union(enum) {
            import: usize,
            document: usize,
            page: usize,
            include: usize,
        } else common.TopLevelItem;
        pub const IncludeDecl = common.IncludeDecl;
        pub const SourceFile = common.SourceFile;
        pub const ArgumentName = common.ArgumentName;
        pub const ArgumentNames = common.ArgumentNames;
        pub const ParamSource = common.ParamSource;
        pub const ImportDecl = common.ImportDecl;
        pub const EnumDecl = common.EnumDecl;
        pub const EnumCaseDecl = common.EnumCaseDecl;
        pub const TypeParameter = common.TypeParameter;
        pub const StagesDecl = common.StagesDecl;
        pub const DocumentBlockDecl = common.DocumentBlockDecl;
        pub const CallableName = common.CallableName;
        pub const RecordPathSegment = common.RecordPathSegment;
        pub const EnumCaseExpr = common.EnumCaseExpr;
        pub const Span = common.Span;
        pub const StringLiteral = common.StringLiteral;
        pub const IdentifierExpr = common.IdentifierExpr;
        pub const BindingRefExpr = common.BindingRefExpr;
        pub const formatRecordPath = common.formatRecordPath;
        pub const recordPathsOverlap = common.recordPathsOverlap;
        const cloneTypeParameters = common.cloneTypeParameters;
        const cloneTypeArguments = common.cloneTypeArguments;
        pub const Traversal = traversal.Traversal(@This());

        pub const Operator = enum {
            add,
            sub,
            mul,
            div,
            concat,
            eq,
            ne,
            lt,
            le,
            gt,
            ge,
            logical_not,
            logical_and,
            logical_or,
            neg,
            selection_union,
            selection_intersection,
            horizontal,
            vertical,
            equal_horizontal,
            equal_vertical,
        };

        pub const OperationExpr = struct {
            operator: Operator,
            args: std.ArrayList(Expr),
            arg_spans: std.ArrayList(Span) = .empty,
            span: ?Span = null,

            pub fn deinit(self: *OperationExpr, allocator: Allocator) void {
                for (self.args.items) |*arg| arg.deinit(allocator);
                self.args.deinit(allocator);
                self.arg_spans.deinit(allocator);
            }

            pub fn clone(self: OperationExpr, allocator: Allocator) anyerror!OperationExpr {
                var result = OperationExpr{ .operator = self.operator, .args = .empty, .span = self.span };
                errdefer result.deinit(allocator);
                try result.args.ensureTotalCapacity(allocator, self.args.items.len);
                for (self.args.items) |arg| result.args.appendAssumeCapacity(try arg.clone(allocator));
                try result.arg_spans.appendSlice(allocator, self.arg_spans.items);
                return result;
            }
        };

        pub const ShowBlock = struct {
            condition: Expr,
            condition_span: Span,
            statements: std.ArrayList(Statement),

            pub fn deinit(self: *ShowBlock, allocator: Allocator) void {
                self.condition.deinit(allocator);
                for (self.statements.items) |*statement| statement.deinit(allocator);
                self.statements.deinit(allocator);
            }

            pub fn clone(self: ShowBlock, allocator: Allocator) anyerror!ShowBlock {
                var result = ShowBlock{ .condition = try self.condition.clone(allocator), .condition_span = self.condition_span, .statements = .empty };
                errdefer result.deinit(allocator);
                try result.statements.ensureTotalCapacity(allocator, self.statements.items.len);
                for (self.statements.items) |statement| result.statements.appendAssumeCapacity(try statement.clone(allocator));
                return result;
            }
        };

        pub const Module = struct {
            includes: if (surface) std.ArrayList(IncludeDecl) else void = if (surface) .empty else {},
            source_files: std.ArrayList(SourceFile) = .empty,
            imports: std.ArrayList(ImportDecl),
            top_level_items: std.ArrayList(TopLevelItem),
            enums: std.ArrayList(EnumDecl),
            types: std.ArrayList(TypeDecl),
            constants: std.ArrayList(ConstDecl),
            functions: std.ArrayList(FunctionDecl),
            document_blocks: std.ArrayList(DocumentBlockDecl),
            document_statements: std.ArrayList(Statement),
            pages: std.ArrayList(PageDecl),

            pub fn init() Module {
                return .{ .imports = .empty, .top_level_items = .empty, .enums = .empty, .types = .empty, .constants = .empty, .functions = .empty, .document_blocks = .empty, .document_statements = .empty, .pages = .empty };
            }

            pub fn deinit(self: *Module, allocator: Allocator) void {
                if (surface) {
                    for (self.includes.items) |*value| value.deinit(allocator);
                    self.includes.deinit(allocator);
                }
                for (self.imports.items) |*import_decl| import_decl.deinit(allocator);
                self.imports.deinit(allocator);
                self.top_level_items.deinit(allocator);
                for (self.enums.items) |*enum_decl| enum_decl.deinit(allocator);
                self.enums.deinit(allocator);
                for (self.types.items) |*type_decl| type_decl.deinit(allocator);
                self.types.deinit(allocator);
                for (self.constants.items) |*constant| constant.deinit(allocator);
                self.constants.deinit(allocator);
                for (self.functions.items) |*func| func.deinit(allocator);
                self.functions.deinit(allocator);
                self.document_blocks.deinit(allocator);
                for (self.document_statements.items) |*stmt| stmt.deinit(allocator);
                self.document_statements.deinit(allocator);
                for (self.pages.items) |*page| page.deinit(allocator);
                self.pages.deinit(allocator);
                for (self.source_files.items) |*value| value.deinit(allocator);
                self.source_files.deinit(allocator);
            }

            pub fn clone(self: Module, allocator: Allocator) anyerror!Module {
                var result = Module.init();
                errdefer result.deinit(allocator);

                if (surface) {
                    try result.includes.ensureTotalCapacity(allocator, self.includes.items.len);
                    for (self.includes.items) |value| result.includes.appendAssumeCapacity(try value.clone(allocator));
                }
                try result.source_files.ensureTotalCapacity(allocator, self.source_files.items.len);
                for (self.source_files.items) |value| result.source_files.appendAssumeCapacity(try value.clone(allocator));

                try result.imports.ensureTotalCapacity(allocator, self.imports.items.len);
                for (self.imports.items) |value| result.imports.appendAssumeCapacity(try value.clone(allocator));
                try result.top_level_items.appendSlice(allocator, self.top_level_items.items);
                try result.enums.ensureTotalCapacity(allocator, self.enums.items.len);
                for (self.enums.items) |value| result.enums.appendAssumeCapacity(try value.clone(allocator));
                try result.types.ensureTotalCapacity(allocator, self.types.items.len);
                for (self.types.items) |value| result.types.appendAssumeCapacity(try value.clone(allocator));
                try result.constants.ensureTotalCapacity(allocator, self.constants.items.len);
                for (self.constants.items) |value| result.constants.appendAssumeCapacity(try value.clone(allocator));
                try result.functions.ensureTotalCapacity(allocator, self.functions.items.len);
                for (self.functions.items) |value| result.functions.appendAssumeCapacity(try value.clone(allocator));
                try result.document_blocks.appendSlice(allocator, self.document_blocks.items);
                try result.document_statements.ensureTotalCapacity(allocator, self.document_statements.items.len);
                for (self.document_statements.items) |value| result.document_statements.appendAssumeCapacity(try value.clone(allocator));
                try result.pages.ensureTotalCapacity(allocator, self.pages.items.len);
                for (self.pages.items) |value| result.pages.appendAssumeCapacity(try value.clone(allocator));
                if (self.source_files.items.len != 0) common.rebindSources(&result, self.source_files.items, result.source_files.items);
                return result;
            }
        };

        pub const FieldDecl = struct {
            name: []const u8,
            name_span: ?Span = null,
            value_type: Type,
            default_value: ?*Expr = null,
            span: Span,

            pub fn deinit(self: *FieldDecl, allocator: Allocator) void {
                allocator.free(self.name);
                self.value_type.deinit(allocator);
                if (self.default_value) |expr| {
                    expr.deinit(allocator);
                    allocator.destroy(expr);
                }
            }

            pub fn clone(self: FieldDecl, allocator: Allocator) anyerror!FieldDecl {
                const name = try allocator.dupe(u8, self.name);
                errdefer allocator.free(name);
                var value_type = try self.value_type.clone(allocator);
                errdefer value_type.deinit(allocator);
                var default_value: ?*Expr = null;
                errdefer if (default_value) |expr| {
                    expr.deinit(allocator);
                    allocator.destroy(expr);
                };
                if (self.default_value) |value| {
                    const copy = try allocator.create(Expr);
                    errdefer allocator.destroy(copy);
                    copy.* = try value.clone(allocator);
                    default_value = copy;
                }
                return .{
                    .name = name,
                    .name_span = self.name_span,
                    .value_type = value_type,
                    .default_value = default_value,
                    .span = self.span,
                };
            }
        };

        pub const TypeDecl = struct {
            type_params: std.ArrayList(TypeParameter) = .empty,
            name: []const u8,
            name_span: ?Span = null,
            fields: std.ArrayList(FieldDecl),
            span: Span,

            pub fn deinit(self: *TypeDecl, allocator: Allocator) void {
                self.type_params.deinit(allocator);
                allocator.free(self.name);
                for (self.fields.items) |*field| field.deinit(allocator);
                self.fields.deinit(allocator);
            }

            pub fn clone(self: TypeDecl, allocator: Allocator) anyerror!TypeDecl {
                var result = TypeDecl{
                    .name = try allocator.dupe(u8, self.name),
                    .name_span = self.name_span,
                    .fields = .empty,
                    .span = self.span,
                };
                errdefer result.deinit(allocator);
                result.type_params = try cloneTypeParameters(allocator, self.type_params.items);
                try result.fields.ensureTotalCapacity(allocator, self.fields.items.len);
                for (self.fields.items) |value| result.fields.appendAssumeCapacity(try value.clone(allocator));
                return result;
            }
        };

        pub const PageDecl = struct {
            name: []const u8,
            name_span: ?Span = null,
            statements: std.ArrayList(Statement),
            stages: ?StagesDecl = null,
            stage_index: ?usize = null,
            source_name: ?[]const u8 = null,
            span: Span,

            pub fn deinit(self: *PageDecl, allocator: Allocator) void {
                allocator.free(self.name);
                if (self.source_name) |name| allocator.free(name);
                if (self.stages) |*stages| stages.deinit(allocator);
                for (self.statements.items) |*statement| statement.deinit(allocator);
                self.statements.deinit(allocator);
            }

            pub fn clone(self: PageDecl, allocator: Allocator) anyerror!PageDecl {
                var statements = std.ArrayList(Statement).empty;
                errdefer {
                    for (statements.items) |*value| value.deinit(allocator);
                    statements.deinit(allocator);
                }
                try statements.ensureTotalCapacity(allocator, self.statements.items.len);
                for (self.statements.items) |value| statements.appendAssumeCapacity(try value.clone(allocator));
                const name = try allocator.dupe(u8, self.name);
                errdefer allocator.free(name);
                var stages = if (self.stages) |value| try value.clone(allocator) else null;
                errdefer if (stages) |*value| value.deinit(allocator);
                return .{
                    .name = name,
                    .name_span = self.name_span,
                    .statements = statements,
                    .stages = stages,
                    .source_name = if (self.source_name) |source_name| try allocator.dupe(u8, source_name) else null,
                    .stage_index = self.stage_index,
                    .span = self.span,
                };
            }
        };

        pub const ConstDecl = struct {
            name: []const u8,
            name_span: ?Span = null,
            span: Span,
            value_type: Type,
            value: Expr,

            pub fn deinit(self: *ConstDecl, allocator: Allocator) void {
                allocator.free(self.name);
                self.value_type.deinit(allocator);
                self.value.deinit(allocator);
            }

            pub fn clone(self: ConstDecl, allocator: Allocator) anyerror!ConstDecl {
                const name = try allocator.dupe(u8, self.name);
                errdefer allocator.free(name);
                var value_type = try self.value_type.clone(allocator);
                errdefer value_type.deinit(allocator);
                return .{
                    .name = name,
                    .name_span = self.name_span,
                    .span = self.span,
                    .value_type = value_type,
                    .value = try self.value.clone(allocator),
                };
            }
        };

        pub const FunctionDecl = struct {
            pub fn isDisplay(self: FunctionDecl) bool {
                return std.mem.eql(u8, self.name, "display");
            }

            instance_id: ?u32 = null,
            type_params: std.ArrayList(TypeParameter) = .empty,
            name: []const u8,
            name_span: ?Span = null,
            span: Span,
            params: std.ArrayList(ParamDecl),
            result_type: Type,
            statements: std.ArrayList(Statement),
            paired: if (surface) bool else void = if (surface) false else {},
            expression_body: if (surface) bool else void = if (surface) false else {},

            pub fn deinit(self: *FunctionDecl, allocator: Allocator) void {
                self.type_params.deinit(allocator);
                allocator.free(self.name);
                for (self.params.items) |*param| param.deinit(allocator);
                self.params.deinit(allocator);
                self.result_type.deinit(allocator);
                for (self.statements.items) |*stmt| stmt.deinit(allocator);
                self.statements.deinit(allocator);
            }

            pub fn cloneSignature(self: FunctionDecl, allocator: Allocator, name: []const u8, span: Span) anyerror!FunctionDecl {
                const copied_name = try allocator.dupe(u8, name);
                errdefer allocator.free(copied_name);
                var result_type = try self.result_type.clone(allocator);
                errdefer result_type.deinit(allocator);
                var params = std.ArrayList(ParamDecl).empty;
                errdefer {
                    for (params.items) |*param| param.deinit(allocator);
                    params.deinit(allocator);
                }
                try params.ensureTotalCapacity(allocator, self.params.items.len);
                for (self.params.items) |param| {
                    params.appendAssumeCapacity(try param.clone(allocator));
                }

                const type_params = try cloneTypeParameters(allocator, self.type_params.items);
                return .{
                    .type_params = type_params,
                    .instance_id = self.instance_id,
                    .name = copied_name,
                    .name_span = self.name_span,
                    .span = span,
                    .params = params,
                    .result_type = result_type,
                    .statements = .empty,
                };
            }

            pub fn clone(self: FunctionDecl, allocator: Allocator) anyerror!FunctionDecl {
                var result = try self.cloneSignature(allocator, self.name, self.span);
                result.paired = self.paired;
                result.expression_body = self.expression_body;
                errdefer result.deinit(allocator);
                try result.statements.ensureTotalCapacity(allocator, self.statements.items.len);
                for (self.statements.items) |statement| result.statements.appendAssumeCapacity(try statement.clone(allocator));
                return result;
            }
        };

        pub const ParamDecl = struct {
            name: []const u8,
            name_span: ?Span = null,
            ty: Type,
            default_value: ?*Expr = null,

            pub fn deinit(self: *ParamDecl, allocator: Allocator) void {
                allocator.free(self.name);
                self.ty.deinit(allocator);
                if (self.default_value) |expr| {
                    expr.deinit(allocator);
                    allocator.destroy(expr);
                }
            }

            pub fn clone(self: ParamDecl, allocator: Allocator) anyerror!ParamDecl {
                const name = try allocator.dupe(u8, self.name);
                errdefer allocator.free(name);
                var ty = try self.ty.clone(allocator);
                errdefer ty.deinit(allocator);
                var default_value: ?*Expr = null;
                errdefer if (default_value) |expr| {
                    expr.deinit(allocator);
                    allocator.destroy(expr);
                };
                if (self.default_value) |expr| {
                    const copied = try allocator.create(Expr);
                    errdefer allocator.destroy(copied);
                    copied.* = try expr.clone(allocator);
                    default_value = copied;
                }
                return .{
                    .name = name,
                    .name_span = self.name_span,
                    .ty = ty,
                    .default_value = default_value,
                };
            }
        };

        pub const CallExpr = struct {
            type_args: std.ArrayList(Type) = .empty,
            callee: CallableName,
            /// Arguments in source order: positional arguments, then named ones.
            args: std.ArrayList(Expr),
            /// The value span of each argument.
            arg_spans: std.ArrayList(Span) = .empty,
            arg_names: ArgumentNames = .{},

            pub fn deinit(self: *CallExpr, allocator: Allocator) void {
                for (self.type_args.items) |*argument| argument.deinit(allocator);
                self.type_args.deinit(allocator);
                self.callee.deinit(allocator);
                for (self.args.items) |*arg| arg.deinit(allocator);
                self.args.deinit(allocator);
                self.arg_spans.deinit(allocator);
                self.arg_names.deinit(allocator);
            }

            pub fn clone(self: CallExpr, allocator: Allocator) anyerror!CallExpr {
                var callee = try self.callee.clone(allocator);
                errdefer callee.deinit(allocator);
                var args = std.ArrayList(Expr).empty;
                errdefer {
                    for (args.items) |*arg| arg.deinit(allocator);
                    args.deinit(allocator);
                }
                try args.ensureTotalCapacity(allocator, self.args.items.len);
                for (self.args.items) |arg| args.appendAssumeCapacity(try arg.clone(allocator));
                var arg_spans = std.ArrayList(Span).empty;
                errdefer arg_spans.deinit(allocator);
                try arg_spans.appendSlice(allocator, self.arg_spans.items);
                var type_args = try cloneTypeArguments(allocator, self.type_args.items);
                errdefer {
                    for (type_args.items) |*argument| argument.deinit(allocator);
                    type_args.deinit(allocator);
                }
                return .{
                    .type_args = type_args,
                    .callee = callee,
                    .args = args,
                    .arg_spans = arg_spans,
                    .arg_names = try self.arg_names.clone(allocator),
                };
            }
        };

        pub const ApplyExpr = struct {
            callee: *Expr,
            args: std.ArrayList(Expr),
            arg_spans: std.ArrayList(Span) = .empty,
            /// Function values have no parameter names; checking rejects these.
            arg_names: ArgumentNames = .{},

            pub fn deinit(self: *ApplyExpr, allocator: Allocator) void {
                self.callee.deinit(allocator);
                allocator.destroy(self.callee);
                for (self.args.items) |*arg| arg.deinit(allocator);
                self.args.deinit(allocator);
                self.arg_spans.deinit(allocator);
                self.arg_names.deinit(allocator);
            }

            pub fn clone(self: ApplyExpr, allocator: Allocator) anyerror!ApplyExpr {
                const callee = try allocator.create(Expr);
                errdefer allocator.destroy(callee);
                callee.* = try self.callee.clone(allocator);
                errdefer callee.deinit(allocator);

                var args = std.ArrayList(Expr).empty;
                errdefer {
                    for (args.items) |*arg| arg.deinit(allocator);
                    args.deinit(allocator);
                }
                try args.ensureTotalCapacity(allocator, self.args.items.len);
                for (self.args.items) |arg| args.appendAssumeCapacity(try arg.clone(allocator));
                var arg_spans = std.ArrayList(Span).empty;
                errdefer arg_spans.deinit(allocator);
                try arg_spans.appendSlice(allocator, self.arg_spans.items);

                return .{
                    .callee = callee,
                    .args = args,
                    .arg_spans = arg_spans,
                    .arg_names = try self.arg_names.clone(allocator),
                };
            }
        };

        pub const LambdaExpr = struct {
            analysis_id: ?u64 = null,
            params: std.ArrayList(ParamDecl),
            body: *Expr,
            span: Span,

            pub fn deinit(self: *LambdaExpr, allocator: Allocator) void {
                for (self.params.items) |*param| param.deinit(allocator);
                self.params.deinit(allocator);
                self.body.deinit(allocator);
                allocator.destroy(self.body);
            }

            pub fn clone(self: LambdaExpr, allocator: Allocator) anyerror!LambdaExpr {
                var params = std.ArrayList(ParamDecl).empty;
                errdefer {
                    for (params.items) |*param| param.deinit(allocator);
                    params.deinit(allocator);
                }
                try params.ensureTotalCapacity(allocator, self.params.items.len);
                for (self.params.items) |param| params.appendAssumeCapacity(try param.clone(allocator));

                const body = try allocator.create(Expr);
                errdefer allocator.destroy(body);
                body.* = try self.body.clone(allocator);
                errdefer body.deinit(allocator);

                return .{
                    .analysis_id = self.analysis_id,
                    .params = params,
                    .body = body,
                    .span = self.span,
                };
            }
        };

        pub const MemberExpr = struct {
            target: *Expr,
            optional: bool = false,
            name: []const u8,
            name_span: ?Span = null,
            name_hole: ?HoleId = null,

            pub fn deinit(self: *MemberExpr, allocator: Allocator) void {
                self.target.deinit(allocator);
                allocator.destroy(self.target);
                allocator.free(self.name);
            }

            pub fn clone(self: MemberExpr, allocator: Allocator) anyerror!MemberExpr {
                const target = try allocator.create(Expr);
                errdefer allocator.destroy(target);
                target.* = try self.target.clone(allocator);
                errdefer target.deinit(allocator);
                return .{
                    .target = target,
                    .optional = self.optional,
                    .name = try allocator.dupe(u8, self.name),
                    .name_span = self.name_span,
                    .name_hole = self.name_hole,
                };
            }
        };

        pub const RecordFieldExpr = struct {
            name: []const u8,
            name_span: ?Span = null,
            value: Expr,

            pub fn deinit(self: *RecordFieldExpr, allocator: Allocator) void {
                allocator.free(self.name);
                self.value.deinit(allocator);
            }

            pub fn clone(self: RecordFieldExpr, allocator: Allocator) anyerror!RecordFieldExpr {
                const name = try allocator.dupe(u8, self.name);
                errdefer allocator.free(name);
                return .{
                    .name = name,
                    .name_span = self.name_span,
                    .value = try self.value.clone(allocator),
                };
            }
        };

        pub const RecordExpr = struct {
            analysis_id: ?u64 = null,
            type_args: std.ArrayList(Type) = .empty,
            module_id: ?u32 = null,
            type_name: []const u8,
            type_name_span: ?Span = null,
            fields: std.ArrayList(RecordFieldExpr),

            pub fn hasField(self: RecordExpr, name: []const u8) bool {
                for (self.fields.items) |field| if (std.mem.eql(u8, field.name, name)) return true;
                return false;
            }

            pub fn deinit(self: *RecordExpr, allocator: Allocator) void {
                for (self.type_args.items) |*argument| argument.deinit(allocator);
                self.type_args.deinit(allocator);
                allocator.free(self.type_name);
                for (self.fields.items) |*field| field.deinit(allocator);
                self.fields.deinit(allocator);
            }

            pub fn clone(self: RecordExpr, allocator: Allocator) anyerror!RecordExpr {
                var fields = std.ArrayList(RecordFieldExpr).empty;
                errdefer {
                    for (fields.items) |*field| field.deinit(allocator);
                    fields.deinit(allocator);
                }
                try fields.ensureTotalCapacity(allocator, self.fields.items.len);
                for (self.fields.items) |field| fields.appendAssumeCapacity(try field.clone(allocator));
                var type_args = try cloneTypeArguments(allocator, self.type_args.items);
                errdefer {
                    for (type_args.items) |*argument| argument.deinit(allocator);
                    type_args.deinit(allocator);
                }
                return .{
                    .analysis_id = self.analysis_id,
                    .type_args = type_args,
                    .type_name = try allocator.dupe(u8, self.type_name),
                    .type_name_span = self.type_name_span,
                    .module_id = self.module_id,
                    .fields = fields,
                };
            }
        };

        /// An entry of a `with` body: `path = value` sets the field at the
        /// path, and `path with value` applies the patch `value` to it.
        pub const RecordUpdateFieldExpr = struct {
            pub const Op = enum { set, apply };

            path: std.ArrayList(RecordPathSegment),
            path_span: Span,
            op: Op = .set,
            value: Expr,
            value_span: Span,
            value_unfinished: bool = false,

            pub fn deinit(self: *RecordUpdateFieldExpr, allocator: Allocator) void {
                for (self.path.items) |*segment| segment.deinit(allocator);
                self.path.deinit(allocator);
                self.value.deinit(allocator);
            }

            pub fn clone(self: RecordUpdateFieldExpr, allocator: Allocator) anyerror!RecordUpdateFieldExpr {
                var path = std.ArrayList(RecordPathSegment).empty;
                errdefer {
                    for (path.items) |*segment| segment.deinit(allocator);
                    path.deinit(allocator);
                }
                try path.ensureTotalCapacity(allocator, self.path.items.len);
                for (self.path.items) |segment| path.appendAssumeCapacity(try segment.clone(allocator));
                return .{
                    .path = path,
                    .path_span = self.path_span,
                    .op = self.op,
                    .value = try self.value.clone(allocator),
                    .value_span = self.value_span,
                    .value_unfinished = self.value_unfinished,
                };
            }
        };

        fn cloneUpdateFields(allocator: Allocator, fields: []const RecordUpdateFieldExpr) !std.ArrayList(RecordUpdateFieldExpr) {
            var result = std.ArrayList(RecordUpdateFieldExpr).empty;
            errdefer {
                for (result.items) |*field| field.deinit(allocator);
                result.deinit(allocator);
            }
            try result.ensureTotalCapacity(allocator, fields.len);
            for (fields) |field| result.appendAssumeCapacity(try field.clone(allocator));
            return result;
        }

        /// `target with { entries }`, or `target with operand` when the
        /// patch is an expression rather than a body of entries.
        pub const RecordUpdateExpr = struct {
            analysis_id: ?u64 = null,
            target: *Expr,
            fields: std.ArrayList(RecordUpdateFieldExpr),
            body_span: Span,
            /// The patch expression of `target with operand`; `fields` is then empty.
            operand: ?*Expr = null,

            pub fn deinit(self: *RecordUpdateExpr, allocator: Allocator) void {
                self.target.deinit(allocator);
                allocator.destroy(self.target);
                for (self.fields.items) |*field| field.deinit(allocator);
                self.fields.deinit(allocator);
                if (self.operand) |operand| {
                    operand.deinit(allocator);
                    allocator.destroy(operand);
                }
            }

            pub fn clone(self: RecordUpdateExpr, allocator: Allocator) anyerror!RecordUpdateExpr {
                const target = try allocator.create(Expr);
                errdefer allocator.destroy(target);
                target.* = try self.target.clone(allocator);
                errdefer target.deinit(allocator);

                var fields = try cloneUpdateFields(allocator, self.fields.items);
                errdefer {
                    for (fields.items) |*field| field.deinit(allocator);
                    fields.deinit(allocator);
                }
                const operand: ?*Expr = if (self.operand) |source| blk: {
                    const copy = try allocator.create(Expr);
                    errdefer allocator.destroy(copy);
                    copy.* = try source.clone(allocator);
                    break :blk copy;
                } else null;
                return .{
                    .analysis_id = self.analysis_id,
                    .target = target,
                    .fields = fields,
                    .body_span = self.body_span,
                    .operand = operand,
                };
            }
        };

        /// A base-less `with { entries }`: a patch of the record type its
        /// expected type names.
        pub const PatchExpr = struct {
            analysis_id: ?u64 = null,
            /// The `with` keyword; editor queries identify the literal by it.
            keyword_span: Span,
            fields: std.ArrayList(RecordUpdateFieldExpr),
            body_span: Span,

            pub fn deinit(self: *PatchExpr, allocator: Allocator) void {
                for (self.fields.items) |*field| field.deinit(allocator);
                self.fields.deinit(allocator);
            }

            pub fn clone(self: PatchExpr, allocator: Allocator) anyerror!PatchExpr {
                return .{
                    .analysis_id = self.analysis_id,
                    .keyword_span = self.keyword_span,
                    .fields = try cloneUpdateFields(allocator, self.fields.items),
                    .body_span = self.body_span,
                };
            }
        };

        pub const UnaryExpr = struct {
            target: *Expr,

            pub fn deinit(self: *UnaryExpr, allocator: Allocator) void {
                self.target.deinit(allocator);
                allocator.destroy(self.target);
            }

            pub fn clone(self: UnaryExpr, allocator: Allocator) anyerror!UnaryExpr {
                const target = try allocator.create(Expr);
                errdefer allocator.destroy(target);
                target.* = try self.target.clone(allocator);
                return .{ .target = target };
            }
        };

        pub const CoalesceExpr = struct {
            target: *Expr,
            fallback: *Expr,

            pub fn deinit(self: *CoalesceExpr, allocator: Allocator) void {
                self.target.deinit(allocator);
                allocator.destroy(self.target);
                self.fallback.deinit(allocator);
                allocator.destroy(self.fallback);
            }

            pub fn clone(self: CoalesceExpr, allocator: Allocator) anyerror!CoalesceExpr {
                const target = try allocator.create(Expr);
                errdefer allocator.destroy(target);
                target.* = try self.target.clone(allocator);
                errdefer target.deinit(allocator);

                const fallback = try allocator.create(Expr);
                errdefer allocator.destroy(fallback);
                fallback.* = try self.fallback.clone(allocator);
                errdefer fallback.deinit(allocator);

                return .{
                    .target = target,
                    .fallback = fallback,
                };
            }
        };

        pub const Expr = if (surface) SurfaceExpr else ExpandedExpr;

        const ExpandedExpr = union(enum) {
            ident: IdentifierExpr,
            binding_ref: BindingRefExpr,
            dereference: UnaryExpr,
            hole: HoleId,
            string: StringLiteral,
            color: []const u8,
            number: f32,
            boolean: bool,
            none,
            call: CallExpr,
            apply: ApplyExpr,
            lambda: LambdaExpr,
            member: MemberExpr,
            record: RecordExpr,
            record_update: RecordUpdateExpr,
            patch: PatchExpr,
            enum_case: EnumCaseExpr,
            optional_check: UnaryExpr,
            coalesce: CoalesceExpr,

            pub fn deinit(self: *Expr, allocator: Allocator) void {
                deinitExpr(self, allocator);
            }

            pub fn clone(self: Expr, allocator: Allocator) anyerror!Expr {
                return cloneExpr(self, allocator);
            }

            pub const children = exprChildren;
            pub const childrenMut = exprChildrenMut;
            pub const walk = Traversal.walk;
            pub const walkMut = Traversal.walkMut;
        };

        const SurfaceExpr = union(enum) {
            ident: IdentifierExpr,
            binding_ref: BindingRefExpr,
            dereference: UnaryExpr,
            hole: HoleId,
            string: StringLiteral,
            color: []const u8,
            number: f32,
            boolean: bool,
            none,
            call: CallExpr,
            apply: ApplyExpr,
            lambda: LambdaExpr,
            member: MemberExpr,
            record: RecordExpr,
            record_update: RecordUpdateExpr,
            patch: PatchExpr,
            enum_case: EnumCaseExpr,
            optional_check: UnaryExpr,
            coalesce: CoalesceExpr,

            operation: OperationExpr,

            pub fn deinit(self: *Expr, allocator: Allocator) void {
                deinitExpr(self, allocator);
            }

            pub fn clone(self: Expr, allocator: Allocator) anyerror!Expr {
                return cloneExpr(self, allocator);
            }

            pub const children = exprChildren;
            pub const childrenMut = exprChildrenMut;
            pub const walk = Traversal.walk;
            pub const walkMut = Traversal.walkMut;
        };

        /// Direct child expressions in source order.
        fn exprChildren(self: *const Expr) Traversal.ExprChildren(*const Expr) {
            return .{ .expr = self };
        }

        fn exprChildrenMut(self: *Expr) Traversal.ExprChildren(*Expr) {
            return .{ .expr = self };
        }

        fn deinitExpr(self: *Expr, allocator: Allocator) void {
            switch (self.*) {
                .ident => |*ident| ident.deinit(allocator),
                .binding_ref => |*ref| ref.ident.deinit(allocator),
                .color => |text| allocator.free(text),
                .string => |*literal| literal.deinit(allocator),
                .call => |*call| call.deinit(allocator),
                .apply => |*apply| apply.deinit(allocator),
                .lambda => |*lambda| lambda.deinit(allocator),
                .member => |*member| member.deinit(allocator),
                .record => |*record| record.deinit(allocator),
                .record_update => |*update| update.deinit(allocator),
                .patch => |*literal| literal.deinit(allocator),
                .enum_case => |*enum_case| enum_case.deinit(allocator),
                .optional_check, .dereference => |*check| check.deinit(allocator),
                .coalesce => |*coalesce| coalesce.deinit(allocator),
                else => if (surface) {
                    if (self.* == .operation) self.operation.deinit(allocator);
                },
            }
        }

        fn cloneExpr(self: Expr, allocator: Allocator) anyerror!Expr {
            return switch (self) {
                .ident => |ident| .{ .ident = try ident.clone(allocator) },
                .hole => |id| .{ .hole = id },
                .string => |literal| .{ .string = try literal.clone(allocator) },
                .color => |text| .{ .color = try allocator.dupe(u8, text) },
                .number => |value| .{ .number = value },
                .boolean => |value| .{ .boolean = value },
                .call => |call| .{ .call = try call.clone(allocator) },
                .apply => |apply| .{ .apply = try apply.clone(allocator) },
                .lambda => |lambda| .{ .lambda = try lambda.clone(allocator) },
                .member => |member| .{ .member = try member.clone(allocator) },
                .record => |record| .{ .record = try record.clone(allocator) },
                .record_update => |update| .{ .record_update = try update.clone(allocator) },
                .patch => |literal| .{ .patch = try literal.clone(allocator) },
                .enum_case => |enum_case| .{ .enum_case = try enum_case.clone(allocator) },
                .binding_ref => |ident| .{ .binding_ref = try ident.clone(allocator) },
                .dereference => |value| .{ .dereference = try value.clone(allocator) },
                .optional_check => |check| .{ .optional_check = try check.clone(allocator) },
                .coalesce => |coalesce| .{ .coalesce = try coalesce.clone(allocator) },
                else => if (surface and self == .operation) .{ .operation = try self.operation.clone(allocator) } else .none,
            };
        }

        /// `~ e` registers the `Constraints` value of `e`. `~!~ m` releases
        /// the update slot of the anchor or dimension member `m`, and
        /// `~!~ m == e` also registers the replacement relation `m == e`.
        pub const ConstraintDecl = struct {
            pub const Action = enum {
                add,
                update,
            };

            /// Source spans of a relation written as `target == source`,
            /// `target == source + offset` (any additive tail), or
            /// `target == offset`. Endpoints are member paths rooted at an
            /// identifier that name an anchor or a dimension. Source edits use
            /// these spans; evaluation uses only the expressions.
            pub const Syntax = struct {
                target: Span,
                source: ?Span = null,
                offset: ?Span = null,

                pub const Endpoint = struct {
                    object: []const u8,
                    member: []const u8,
                };

                /// Split an endpoint span such as `item.left` into its object
                /// path and member name.
                pub fn endpoint(source: []const u8, span: Span) ?Endpoint {
                    if (span.start > span.end or span.end > source.len) return null;
                    const text = source[span.start..span.end];
                    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return null;
                    const object = std.mem.trim(u8, text[0..dot], " \t\r\n");
                    const member = std.mem.trim(u8, text[dot + 1 ..], " \t\r\n");
                    if (object.len == 0 or member.len == 0) return null;
                    return .{ .object = object, .member = member };
                }
            };

            action: Action = .add,
            /// `~`: the registered `Constraints` expression. `~!~`: the member.
            expr: Expr,
            /// `~!~ m == e`: the replacement right-hand side `e`.
            replacement: ?Expr = null,
            syntax: ?Syntax = null,

            pub fn deinit(self: *ConstraintDecl, allocator: Allocator) void {
                self.expr.deinit(allocator);
                if (self.replacement) |*replacement| replacement.deinit(allocator);
            }

            pub fn clone(self: ConstraintDecl, allocator: Allocator) anyerror!ConstraintDecl {
                var expr = try self.expr.clone(allocator);
                errdefer expr.deinit(allocator);
                return .{
                    .action = self.action,
                    .expr = expr,
                    .replacement = if (self.replacement) |value| try value.clone(allocator) else null,
                    .syntax = self.syntax,
                };
            }
        };

        pub const ControlBlock = struct {
            condition: Expr,
            then_statements: std.ArrayList(Statement),
            else_statements: std.ArrayList(Statement) = .empty,
        };

        pub const Statement = struct {
            span: Span,
            kind: Kind,

            pub const Kind = if (surface) union(enum) {
                hole: HoleId,
                let_binding: struct {
                    name: []const u8,
                    name_span: ?Span = null,
                    type_annotation: ?Type = null,
                    binding_id: ?u32 = null,
                    expr: Expr,
                },
                return_expr: Expr,
                return_void,
                constrain: ConstraintDecl,
                property_set: struct {
                    target: Expr,
                    path: std.ArrayList(RecordPathSegment),
                    value: Expr,
                },
                if_stmt: ControlBlock,
                expr_stmt: Expr,
                show: ShowBlock,
            } else union(enum) {
                hole: HoleId,
                let_binding: struct {
                    name: []const u8,
                    name_span: ?Span = null,
                    type_annotation: ?Type = null,
                    binding_id: ?u32 = null,
                    expr: Expr,
                },
                return_expr: Expr,
                return_void,
                constrain: ConstraintDecl,
                property_set: struct {
                    target: Expr,
                    path: std.ArrayList(RecordPathSegment),
                    value: Expr,
                },
                if_stmt: ControlBlock,
                expr_stmt: Expr,
            };

            /// Direct child expressions; nested statement lists are `blocks`.
            pub fn exprs(self: *const Statement) Traversal.StatementExprs(*const Statement) {
                return .{ .statement = self };
            }

            pub fn exprsMut(self: *Statement) Traversal.StatementExprs(*Statement) {
                return .{ .statement = self };
            }

            /// Nested statement lists in source order.
            pub fn blocks(self: *const Statement) Traversal.StatementBlocks(*const Statement) {
                return .{ .statement = self };
            }

            pub fn blocksMut(self: *Statement) Traversal.StatementBlocks(*Statement) {
                return .{ .statement = self };
            }

            pub fn deinit(self: *Statement, allocator: Allocator) void {
                switch (self.kind) {
                    .let_binding => |*binding| {
                        allocator.free(binding.name);
                        if (binding.type_annotation) |*annotation| annotation.deinit(allocator);
                        binding.expr.deinit(allocator);
                    },
                    .return_expr => |*expr| expr.deinit(allocator),
                    .return_void => {},
                    .constrain => |*decl| decl.deinit(allocator),
                    .property_set => |*property_set| {
                        property_set.target.deinit(allocator);
                        for (property_set.path.items) |*segment| segment.deinit(allocator);
                        property_set.path.deinit(allocator);
                        property_set.value.deinit(allocator);
                    },
                    .if_stmt => |*if_stmt| {
                        if_stmt.condition.deinit(allocator);
                        for (if_stmt.then_statements.items) |*stmt| stmt.deinit(allocator);
                        if_stmt.then_statements.deinit(allocator);
                        for (if_stmt.else_statements.items) |*stmt| stmt.deinit(allocator);
                        if_stmt.else_statements.deinit(allocator);
                    },
                    .expr_stmt => |*expr| expr.deinit(allocator),
                    else => if (surface) {
                        if (self.kind == .show) self.kind.show.deinit(allocator);
                    },
                }
            }

            pub fn clone(self: Statement, allocator: Allocator) anyerror!Statement {
                return .{
                    .span = self.span,
                    .kind = switch (self.kind) {
                        .hole => |value| .{ .hole = value },
                        .let_binding => |value| blk: {
                            const name = try allocator.dupe(u8, value.name);
                            errdefer allocator.free(name);
                            var annotation: ?Type = if (value.type_annotation) |ty| try ty.clone(allocator) else null;
                            errdefer if (annotation) |*ty| ty.deinit(allocator);
                            break :blk .{ .let_binding = .{
                                .name = name,
                                .name_span = value.name_span,
                                .binding_id = value.binding_id,
                                .type_annotation = annotation,
                                .expr = try value.expr.clone(allocator),
                            } };
                        },
                        .return_expr => |value| .{ .return_expr = try value.clone(allocator) },
                        .constrain => |value| .{ .constrain = try value.clone(allocator) },
                        .property_set => |value| blk: {
                            var target = try value.target.clone(allocator);
                            errdefer target.deinit(allocator);
                            var path = std.ArrayList(RecordPathSegment).empty;
                            errdefer {
                                for (path.items) |*segment| segment.deinit(allocator);
                                path.deinit(allocator);
                            }
                            try path.ensureTotalCapacity(allocator, value.path.items.len);
                            for (value.path.items) |segment| path.appendAssumeCapacity(try segment.clone(allocator));
                            break :blk .{ .property_set = .{
                                .target = target,
                                .path = path,
                                .value = try value.value.clone(allocator),
                            } };
                        },
                        .if_stmt => |value| blk: {
                            var condition = try value.condition.clone(allocator);
                            errdefer condition.deinit(allocator);
                            var then_statements = std.ArrayList(Statement).empty;
                            errdefer {
                                for (then_statements.items) |*statement| statement.deinit(allocator);
                                then_statements.deinit(allocator);
                            }
                            try then_statements.ensureTotalCapacity(allocator, value.then_statements.items.len);
                            for (value.then_statements.items) |statement| then_statements.appendAssumeCapacity(try statement.clone(allocator));
                            var else_statements = std.ArrayList(Statement).empty;
                            errdefer {
                                for (else_statements.items) |*statement| statement.deinit(allocator);
                                else_statements.deinit(allocator);
                            }
                            try else_statements.ensureTotalCapacity(allocator, value.else_statements.items.len);
                            for (value.else_statements.items) |statement| else_statements.appendAssumeCapacity(try statement.clone(allocator));
                            const block = ControlBlock{
                                .condition = condition,
                                .then_statements = then_statements,
                                .else_statements = else_statements,
                            };
                            break :blk .{ .if_stmt = block };
                        },
                        .expr_stmt => |value| .{ .expr_stmt = try value.clone(allocator) },
                        else => if (surface and self.kind == .show) .{ .show = try self.kind.show.clone(allocator) } else .return_void,
                    },
                };
            }
        };
    };
}
