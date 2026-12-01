const std = @import("std");
const compiler = @import("compiler");
const analysis = compiler.analysis;
const lsp_snapshot = compiler.lsp_snapshot;
const testing = std.testing;

test "inferred types and facts are released with successful and failed generations" {
    const prefix =
        \\type Payload { amount: Number? = none }
        \\fn identity(value: Number?) -> Number? = value
        \\fn choose(flag: Bool) -> Number -> Number
        \\  if flag
        \\    return (x: Number) |-> x + 1
        \\  else
        \\    return (x: Number) |-> x + 2
        \\  end
        \\end
        \\page sample
        \\  let callback = choose(true)
        \\  let named = identity
        \\  let data = Payload {}
        \\  let value = identity(data.amount)
        \\
    ;
    for (0..4) |generation| {
        for ([_]bool{ false, true }) |invalid| {
            for ([_]bool{ false, true }) |retain| {
                const source = try std.mem.concat(testing.allocator, u8, &.{ prefix, if (invalid) "let bad: Number = \"wrong\"\nend\n" else "end\n" });
                defer testing.allocator.free(source);
                var sources = lsp_snapshot.SourceSet.init(testing.allocator, testing.io);
                defer sources.deinit();
                const path = "stdlib/internal/inference-ownership-test.ss";
                try sources.put(path, source);
                var snapshot = try lsp_snapshot.build(testing.allocator, &sources, path, ".", .{
                    .generation = generation,
                    .retain_layout_inputs = retain,
                });
                defer snapshot.deinit();
                try testing.expectEqual(invalid, snapshot.diagnostics.hasErrors());
                if (!invalid and retain) {
                    var inputs = snapshot.retained_layout_inputs.?;
                    snapshot.retained_layout_inputs = null;
                    var retained = lsp_snapshot.RetainedLayoutState{ .state = inputs.state };
                    defer retained.deinit();
                    defer inputs.graph.deinit();
                    const offset = std.mem.indexOf(u8, source, "let callback").? + "let ".len;
                    const info = retained.state.bindingTypeAt(0, offset).?;
                    try testing.expectEqual(.function, info.ty.kind);
                    try testing.expectEqual(.number, info.ty.fn_result.?.kind);
                    const buffer = try retained.state.inferenceAllocator().dupe(u8, "moved state");
                    try testing.expectEqualStrings("moved state", buffer);
                }
            }
        }
    }
}

test "generic instances retain owned declarations across snapshot generations" {
    for ([_]bool{ false, true }) |invalid| {
        const source = if (invalid)
            "fn identity<T>(value: T) -> T = value + 1\npage main\nlet value = identity(\"Text\")\nend\n"
        else
            "fn identity<T>(value: T) -> T\nlet copy: T = value\nreturn copy\nend\npage main\nlet number = identity(3)\nlet text = identity(\"Text\")\nend\n";
        var sources = lsp_snapshot.SourceSet.init(testing.allocator, testing.io);
        defer sources.deinit();
        const path = "stdlib/internal/generic-ownership-test.ss";
        try sources.put(path, source);
        var snapshot = try lsp_snapshot.build(testing.allocator, &sources, path, ".", .{ .retain_layout_inputs = true });
        defer snapshot.deinit();
        try testing.expectEqual(invalid, snapshot.diagnostics.hasErrors());
        if (!invalid) {
            const state = &snapshot.retained_layout_inputs.?.state;
            var identity_instances: usize = 0;
            var number_instance = false;
            var string_instance = false;
            for (state.instantiations.entries.items) |instance| {
                if (instance.key.definition.module_id != state.modules.project_id or
                    !std.mem.eql(u8, instance.key.definition.name, "identity")) continue;
                identity_instances += 1;
                try testing.expectEqual(@as(usize, 1), instance.key.arguments.len);
                try testing.expectEqual(.checked, instance.status);
                const kind = instance.key.arguments[0].kind;
                try testing.expectEqual(kind, instance.declaration.params.items[0].ty.kind);
                try testing.expectEqual(kind, instance.declaration.result_type.kind);
                if (kind == .number) number_instance = true;
                if (kind == .string) string_instance = true;
            }
            try testing.expectEqual(@as(usize, 2), identity_instances);
            try testing.expect(number_instance and string_instance);
            const parameter_offset = std.mem.indexOf(u8, source, "value: T").?;
            try testing.expectEqual(.parameter, state.bindingTypeAt(0, parameter_offset).?.ty.kind);
            const local_offset = std.mem.indexOf(u8, source, "copy: T").?;
            try testing.expectEqual(.parameter, state.bindingTypeAt(0, local_offset).?.ty.kind);
            const offset = std.mem.indexOf(u8, source, "let number").? + "let ".len;
            try testing.expectEqual(.number, state.bindingTypeAt(0, offset).?.ty.kind);
            const text_offset = std.mem.indexOf(u8, source, "let text").? + "let ".len;
            try testing.expectEqual(.string, state.bindingTypeAt(0, text_offset).?.ty.kind);
        }
    }
}

test "concrete type defaults retain owned syntax across successful and failed generations" {
    for ([_]bool{ false, true }) |invalid| {
        const source = if (invalid)
            "type Handler<T> { apply: (T) -> T = (x: T) |-> x + 1 }\npage main\nlet value = Handler<String> {}\nend\n"
        else
            "fn identity<T>(x: T) -> T = x\ntype Handler<T> { apply: (T) -> T = (x: T) |-> identity<T>(x) }\npage main\nlet number = Handler<Number> {}\nlet text = Handler<String> {}\nend\n";
        var sources = lsp_snapshot.SourceSet.init(testing.allocator, testing.io);
        defer sources.deinit();
        const path = "stdlib/internal/generic-type-ownership-test.ss";
        try sources.put(path, source);
        var snapshot = try lsp_snapshot.build(testing.allocator, &sources, path, ".", .{ .retain_layout_inputs = true });
        defer snapshot.deinit();
        try testing.expectEqual(invalid, snapshot.diagnostics.hasErrors());
        if (!invalid) {
            const state = &snapshot.retained_layout_inputs.?.state;
            try testing.expectEqual(@as(usize, 2), state.type_instances.entries.items.len);
            const number = state.type_instances.entries.items[0];
            const text = state.type_instances.entries.items[1];
            try testing.expectEqual(.number, number.ty.arguments[0].kind);
            try testing.expectEqual(.string, text.ty.arguments[0].kind);
            try testing.expect(number.declaration.fields.items[0].default_value != text.declaration.fields.items[0].default_value);
        }
    }
}
