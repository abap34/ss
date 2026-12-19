const std = @import("std");
const ast = @import("ast");
const core = @import("core");

const json = @import("utils").json;

pub fn writeModulesField(allocator: std.mem.Allocator, root: *json.Object, modules: []const core.SourceModule) !void {
    var array = try root.arrayField("modules");
    for (modules) |module| try writeModule(allocator, &array, module, modules);
    try array.end();
}

fn writeModule(allocator: std.mem.Allocator, modules: *json.Array, module: core.SourceModule, all_modules: []const core.SourceModule) !void {
    var item = try modules.objectItem();
    try item.intField("id", module.id);
    try item.enumTagField("kind", module.kind);
    try item.stringField("spec", module.spec);
    try item.optionalStringField("path", module.path);
    var implicit_imports = try item.arrayField("implicit_imports");
    for (module.implicit_import_ids.items) |module_id| {
        var import_item = try implicit_imports.objectItem();
        try import_item.intField("module_id", module_id);
        if (moduleSpecById(all_modules, module_id)) |spec| {
            try import_item.stringField("spec", spec);
        } else {
            try import_item.nullField("spec");
        }
        try import_item.end();
    }
    try implicit_imports.end();
    var imports = try item.arrayField("imports");
    for (module.syntax.imports.items, 0..) |import_decl, index| {
        var import_item = try imports.objectItem();
        try import_item.stringField("spec", import_decl.spec);
        try writeImportMode(&import_item, import_decl.mode);
        try writeSpan(&import_item, import_decl.span);
        if (index < module.resolved_import_ids.items.len) {
            try import_item.intField("module_id", module.resolved_import_ids.items[index]);
        } else {
            try import_item.nullField("module_id");
        }
        try import_item.end();
    }
    try imports.end();
    try item.stringField("source", module.source);
    var source_files = try item.arrayField("source_files");
    for (module.syntax.source_files.items) |file| {
        var physical = try source_files.objectItem();
        try physical.stringField("path", file.path);
        try physical.stringField("source", file.source);
        try physical.intField("offset", file.offset);
        try physical.intField("included_at", file.included_at);
        try physical.end();
    }
    try source_files.end();
    try writeModuleSyntax(allocator, &item, module.syntax);
    try item.end();
}

fn moduleSpecById(modules: []const core.SourceModule, module_id: core.SourceModuleId) ?[]const u8 {
    for (modules) |module| {
        if (module.id == module_id) return module.spec;
    }
    return null;
}

fn writeModuleSyntax(allocator: std.mem.Allocator, object: *json.Object, program: ast.Module) !void {
    var program_object = try object.objectField("program");

    var imports = try program_object.arrayField("imports");
    for (program.imports.items) |import_decl| {
        var item = try imports.objectItem();
        try item.stringField("spec", import_decl.spec);
        try writeImportMode(&item, import_decl.mode);
        try writeSpan(&item, import_decl.span);
        try item.end();
    }
    try imports.end();

    var top_level_items = try program_object.arrayField("top_level_items");
    for (program.top_level_items.items) |top_level_item| {
        var item = try top_level_items.objectItem();
        switch (top_level_item) {
            .import => |index| {
                try item.stringField("kind", "import");
                try item.intField("index", index);
            },
            .document => |index| {
                try item.stringField("kind", "document");
                try item.intField("index", index);
            },
            .page => |index| {
                try item.stringField("kind", "page");
                try item.intField("index", index);
            },
        }
        try item.end();
    }
    try top_level_items.end();

    var enums = try program_object.arrayField("enums");
    for (program.enums.items) |enum_decl| {
        var item = try enums.objectItem();
        try item.stringField("name", enum_decl.name);
        try writeEnumCasesField(&item, "cases", enum_decl.cases.items);
        try writeSpan(&item, enum_decl.span);
        try item.end();
    }
    try enums.end();

    var types = try program_object.arrayField("types");
    for (program.types.items) |type_decl| try writeTypeDeclaration(allocator, &types, type_decl);
    try types.end();

    var constants = try program_object.arrayField("constants");
    for (program.constants.items) |constant_decl| {
        var item = try constants.objectItem();
        try item.stringField("name", constant_decl.name);
        try writeSpan(&item, constant_decl.span);
        const value_label = try constant_decl.value_type.formatAlloc(allocator);
        defer allocator.free(value_label);
        try item.stringField("type", value_label);
        try writeExpr(allocator, &item, "value", constant_decl.value);
        try item.end();
    }
    try constants.end();

    var functions = try program_object.arrayField("functions");
    for (program.functions.items) |func| {
        var item = try functions.objectItem();
        try item.stringField("name", func.name);
        try writeSpan(&item, func.span);
        const result_label = try func.result_type.formatAlloc(allocator);
        defer allocator.free(result_label);
        try item.stringField("result_type", result_label);
        var params = try item.arrayField("params");
        for (func.params.items) |param| {
            var param_item = try params.objectItem();
            try param_item.stringField("name", param.name);
            const param_label = try param.ty.formatAlloc(allocator);
            defer allocator.free(param_label);
            try param_item.stringField("type", param_label);
            try param_item.end();
        }
        try params.end();
        var statements = try item.arrayField("statements");
        for (func.statements.items) |stmt| try writeStatement(allocator, &statements, stmt);
        try statements.end();
        try item.end();
    }
    try functions.end();

    var document_statements = try program_object.arrayField("document_statements");
    for (program.document_statements.items) |stmt| try writeStatement(allocator, &document_statements, stmt);
    try document_statements.end();

    var document_blocks = try program_object.arrayField("document_blocks");
    for (program.document_blocks.items) |block| {
        var item = try document_blocks.objectItem();
        try item.intField("statement_start", block.statement_start);
        try item.intField("statement_count", block.statement_count);
        try writeSpan(&item, block.span);
        try item.end();
    }
    try document_blocks.end();

    var pages = try program_object.arrayField("pages");
    for (program.pages.items) |page| {
        var item = try pages.objectItem();
        try item.stringField("name", page.name);
        try item.optionalStringField("source_name", page.source_name);
        try item.optionalIntField("stage_index", page.stage_index);
        try item.optionalStringField("stage_name", if (page.stage_index) |index| page.stages.?.stageName(index) else null);
        try item.optionalFloatField("stage_value", @as(?f32, if (page.stage_index) |index| page.stages.?.value(index) else null));
        try writeSpan(&item, page.span);
        var statements = try item.arrayField("statements");
        for (page.statements.items) |stmt| try writeStatement(allocator, &statements, stmt);
        try statements.end();
        try item.end();
    }
    try pages.end();
    try program_object.end();
}

fn writeImportMode(object: *json.Object, mode: ast.ImportDecl.Mode) !void {
    try object.optionalStringField("alias", mode.alias);
    try object.boolField("unqualified", mode.unqualified);
    var selected = try object.arrayField("selected");
    for (mode.selected) |item| {
        var entry = try selected.objectItem();
        try entry.stringField("name", item.name);
        try entry.optionalStringField("alias", item.alias);
        try entry.end();
    }
    try selected.end();
}

fn writeTypeDeclaration(allocator: std.mem.Allocator, types: *json.Array, type_decl: ast.TypeDecl) !void {
    var item = try types.objectItem();
    try item.stringField("name", type_decl.name);
    try writeFieldsField(allocator, &item, type_decl.fields.items);
    try writeSpan(&item, type_decl.span);
    try item.end();
}

fn writeFieldsField(allocator: std.mem.Allocator, object: *json.Object, fields: []const ast.FieldDecl) !void {
    var array = try object.arrayField("fields");
    for (fields) |field| {
        var item = try array.objectItem();
        const type_label = try field.value_type.formatAlloc(allocator);
        defer allocator.free(type_label);
        try item.stringField("name", field.name);
        try item.stringField("type", type_label);
        if (field.default_value) |default_value| {
            var default_object = try item.objectField("default");
            try writeExprValue(&default_object, default_value.*);
            try default_object.end();
        } else {
            try item.nullField("default");
        }
        try writeSpan(&item, field.span);
        try item.end();
    }
    try array.end();
}

fn writeEnumCasesField(object: *json.Object, name: []const u8, values: anytype) !void {
    var array = try object.arrayField(name);
    for (values) |value| try array.stringItem(value.name);
    try array.end();
}

fn writeExprValue(object: *json.Object, expr: ast.Expr) !void {
    switch (expr) {
        .hole => |id| {
            try object.stringField("expr_kind", "hole");
            try object.intField("hole_id", id);
        },
        .ident => |ident| {
            try object.stringField("expr_kind", "ident");
            try object.stringField("value", ident.name);
        },
        .string => |literal| {
            try object.stringField("expr_kind", "string");
            try object.stringField("value", literal.text);
        },
        .color => |text| {
            try object.stringField("expr_kind", "color");
            try object.stringField("value", text);
        },
        .number => |number| {
            try object.stringField("expr_kind", "number");
            try object.floatField("value", number);
        },
        .boolean => |boolean| {
            try object.stringField("expr_kind", "boolean");
            try object.boolField("value", boolean);
        },
        .none => {
            try object.stringField("expr_kind", "none");
        },
        .call => |call| {
            try object.stringField("expr_kind", "call");
            try object.stringField("name", call.callee.name);
            try object.optionalStringField("qualifier", call.callee.qualifier);
            try object.optionalEnumTagField("composition", call.callee.composition);
            if (call.callee.name_hole) |id| try object.intField("name_hole_id", id);
        },
        .apply => |apply| {
            try object.stringField("expr_kind", "apply");
            var callee = try object.objectField("callee");
            try writeExprValue(&callee, apply.callee.*);
            try callee.end();
        },
        .lambda => |lambda| {
            try object.stringField("expr_kind", "lambda");
            try object.intField("param_count", lambda.params.items.len);
        },
        .record => |record| {
            try object.stringField("expr_kind", "record");
            try object.stringField("type", record.type_name);
            try object.intField("field_count", record.fields.items.len);
        },
        .record_update => |update| {
            try object.stringField("expr_kind", "record_update");
            try object.intField("field_count", update.fields.items.len);
        },
        .patch => |literal| {
            try object.stringField("expr_kind", "patch");
            try object.intField("field_count", literal.fields.items.len);
        },
        .member => |member| {
            try object.stringField("expr_kind", "member");
            try object.stringField("name", member.name);
            try object.boolField("optional", member.optional);
        },
        .enum_case => |case| {
            try object.stringField("expr_kind", "enum_case");
            try object.stringField("enum", case.enum_name);
            try object.stringField("case", case.case_name);
        },
        .binding_ref => |ref| {
            try object.stringField("expr_kind", "binding_ref");
            try object.stringField("name", ref.ident.name);
        },
        .dereference => try object.stringField("expr_kind", "dereference"),
        .optional_check => {
            try object.stringField("expr_kind", "optional_check");
        },
        .coalesce => {
            try object.stringField("expr_kind", "coalesce");
        },
    }
}

/// The parameter name of each argument, null for positional ones. Omitted
/// when every argument is positional.
fn writeArgumentNames(item: *json.Object, names: ast.ArgumentNames, count: usize) !void {
    if (!names.any()) return;
    var list = try item.arrayField("arg_names");
    for (0..count) |index| {
        if (names.get(index)) |name| try list.stringItem(name.name) else try list.nullItem();
    }
    try list.end();
}

fn writeSpan(object: *json.Object, span: ast.Span) !void {
    var span_object = try object.objectField("span");
    try span_object.intField("start", span.start);
    try span_object.intField("end", span.end);
    try span_object.end();
}

fn writeStatement(allocator: std.mem.Allocator, statements: *json.Array, stmt: ast.Statement) !void {
    var item = try statements.objectItem();
    try writeSpan(&item, stmt.span);
    switch (stmt.kind) {
        .hole => |id| {
            try item.stringField("kind", "hole");
            try item.intField("hole_id", id);
        },
        .let_binding => |binding| {
            try item.stringField("kind", "let_binding");
            try item.stringField("name", binding.name);
            if (binding.type_annotation) |annotation| {
                const label = try annotation.formatAlloc(allocator);
                defer allocator.free(label);
                try item.stringField("type", label);
            }
            try writeExpr(allocator, &item, "expr", binding.expr);
        },
        .return_expr => |expr| {
            try item.stringField("kind", "return_expr");
            try writeExpr(allocator, &item, "expr", expr);
        },
        .return_void => {
            try item.stringField("kind", "return_void");
        },
        .expr_stmt => |expr| {
            try item.stringField("kind", "expr_stmt");
            try writeExpr(allocator, &item, "expr", expr);
        },
        .constrain => |decl| {
            try item.stringField("kind", "constrain");
            try item.enumTagField("action", decl.action);
            try writeExpr(allocator, &item, "expr", decl.expr);
            if (decl.replacement) |replacement| {
                try writeExpr(allocator, &item, "replacement", replacement);
            } else {
                try item.nullField("replacement");
            }
        },
        .property_set => |property_set| {
            try item.stringField("kind", "property_set");
            try writeExpr(allocator, &item, "target", property_set.target);
            const property_path = try ast.formatRecordPath(allocator, property_set.path.items);
            defer allocator.free(property_path);
            try item.stringField("property_path", property_path);
            try writeExpr(allocator, &item, "value", property_set.value);
        },
        .if_stmt => |if_stmt| {
            try item.stringField("kind", "if_stmt");
            try writeExpr(allocator, &item, "condition", if_stmt.condition);
            var then_items = try item.arrayField("then");
            for (if_stmt.then_statements.items) |nested| try writeStatement(allocator, &then_items, nested);
            try then_items.end();
            var else_items = try item.arrayField("else");
            for (if_stmt.else_statements.items) |nested| try writeStatement(allocator, &else_items, nested);
            try else_items.end();
        },
    }
    try item.end();
}

fn writeExpr(allocator: std.mem.Allocator, object: *json.Object, key: []const u8, expr: ast.Expr) anyerror!void {
    var item = try object.objectField(key);
    try writeExprFields(allocator, &item, expr);
    try item.end();
}

fn writeExprItem(allocator: std.mem.Allocator, items: *json.Array, expr: ast.Expr) anyerror!void {
    var item = try items.objectItem();
    try writeExprFields(allocator, &item, expr);
    try item.end();
}

fn writePatchEntries(allocator: std.mem.Allocator, item: *json.Object, entries: []const ast.RecordUpdateFieldExpr) anyerror!void {
    var fields = try item.arrayField("fields");
    for (entries) |field| {
        var field_item = try fields.objectItem();
        var path = try field_item.arrayField("path");
        for (field.path.items) |segment| try path.stringItem(segment.name);
        try path.end();
        try field_item.stringField("op", @tagName(field.op));
        try writeExpr(allocator, &field_item, "value", field.value);
        try field_item.end();
    }
    try fields.end();
}

fn writeExprFields(allocator: std.mem.Allocator, item: *json.Object, expr: ast.Expr) anyerror!void {
    switch (expr) {
        .hole => |id| {
            try item.stringField("kind", "hole");
            try item.intField("hole_id", id);
        },
        .ident => |ident| {
            try item.stringField("kind", "ident");
            try item.stringField("name", ident.name);
        },
        .string => |literal| {
            try item.stringField("kind", "string");
            try item.stringField("value", literal.text);
        },
        .color => |text| {
            try item.stringField("kind", "color");
            try item.stringField("value", text);
        },
        .number => |value| {
            try item.stringField("kind", "number");
            try item.floatField("value", value);
        },
        .boolean => |value| {
            try item.stringField("kind", "boolean");
            try item.boolField("value", value);
        },
        .none => {
            try item.stringField("kind", "none");
        },
        .call => |call| {
            try item.stringField("kind", "call");
            try item.stringField("name", call.callee.name);
            try item.optionalStringField("qualifier", call.callee.qualifier);
            try item.optionalEnumTagField("composition", call.callee.composition);
            if (call.callee.name_hole) |id| try item.intField("name_hole_id", id);
            var args = try item.arrayField("args");
            for (call.args.items) |arg| try writeExprItem(allocator, &args, arg);
            try args.end();
            try writeArgumentNames(item, call.arg_names, call.args.items.len);
        },
        .apply => |apply| {
            try item.stringField("kind", "apply");
            try writeExpr(allocator, item, "callee", apply.callee.*);
            var args = try item.arrayField("args");
            for (apply.args.items) |arg| try writeExprItem(allocator, &args, arg);
            try args.end();
            try writeArgumentNames(item, apply.arg_names, apply.args.items.len);
        },
        .lambda => |lambda| {
            try item.stringField("kind", "lambda");
            var params = try item.arrayField("params");
            for (lambda.params.items) |param| {
                var param_item = try params.objectItem();
                try param_item.stringField("name", param.name);
                const label = try param.ty.formatAlloc(allocator);
                defer allocator.free(label);
                try param_item.stringField("type", label);
                try param_item.end();
            }
            try params.end();
            try writeExpr(allocator, item, "body", lambda.body.*);
        },
        .record => |record| {
            try item.stringField("kind", "record");
            try item.stringField("type", record.type_name);
            var fields = try item.arrayField("fields");
            for (record.fields.items) |field| {
                var field_item = try fields.objectItem();
                try field_item.stringField("name", field.name);
                try writeExpr(allocator, &field_item, "value", field.value);
                try field_item.end();
            }
            try fields.end();
        },
        .record_update => |update| {
            try item.stringField("kind", "record_update");
            try writeExpr(allocator, item, "target", update.target.*);
            if (update.operand) |operand| try writeExpr(allocator, item, "patch", operand.*);
            try writePatchEntries(allocator, item, update.fields.items);
        },
        .patch => |literal| {
            try item.stringField("kind", "patch");
            try writePatchEntries(allocator, item, literal.fields.items);
        },
        .member => |member| {
            try item.stringField("kind", "member");
            try item.stringField("name", member.name);
            try item.boolField("optional", member.optional);
            try writeExpr(allocator, item, "target", member.target.*);
        },
        .enum_case => |case| {
            try item.stringField("kind", "enum_case");
            try item.stringField("enum", case.enum_name);
            try item.stringField("case", case.case_name);
        },
        .binding_ref => |ref| {
            try item.stringField("kind", "binding_ref");
            try item.stringField("name", ref.ident.name);
        },
        .dereference => |operand| {
            try item.stringField("kind", "dereference");
            try writeExpr(allocator, item, "target", operand.target.*);
        },
        .optional_check => |check| {
            try item.stringField("kind", "optional_check");
            try writeExpr(allocator, item, "target", check.target.*);
        },
        .coalesce => |coalesce| {
            try item.stringField("kind", "coalesce");
            try writeExpr(allocator, item, "target", coalesce.target.*);
            try writeExpr(allocator, item, "fallback", coalesce.fallback.*);
        },
    }
}
