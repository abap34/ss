const std = @import("std");
const project = @import("../modules.zig");
const Suite = @import("support.zig").Suite;
const Module = std.Build.Module;
const createModule = project.createModule;
const import = project.import;

pub fn register(suite: Suite, modules: project.ProjectModules, compiler_mod: *Module) void {
    const ctx = suite.ctx;
    const include_spec_mod = createModule(ctx, "tests/modules/include/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(include_spec_mod, .{ .name = "test-include", .description = "Check source inclusion and shared syntax expansion" });
    const value_contracts_spec_mod = createModule(ctx, "tests/eval/contracts/spec_tests.zig", &.{
        import("core", modules.core),
        import("ast", modules.ast),
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(value_contracts_spec_mod, .{ .name = "test-value-contracts", .description = "Check runtime value type contracts" });
    const display_spec_mod = createModule(ctx, "tests/eval/display/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(display_spec_mod, .{ .layout_fixture = true, .name = "test-display", .description = "Check typed display instantiation and evaluation" });

    const staging_spec_mod = createModule(ctx, "tests/eval/staging/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(staging_spec_mod, .{ .layout_fixture = true, .name = "test-staging", .description = "Check stage expansion and deferred drawing predicates" });

    const dump_spec_mod = createModule(ctx, "tests/compiler/dump/spec_tests.zig", &.{
        import("compiler", compiler_mod),
        import("utils", modules.utils),
    }, true);
    _ = suite.add(dump_spec_mod, .{ .layout_fixture = true, .name = "test-dump", .description = "Check typed placement inputs and display metadata in dumps" });

    const query_spec_mod = createModule(ctx, "tests/eval/query/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(query_spec_mod, .{ .layout_fixture = true, .name = "test-eval-query", .description = "Check placement queries and execution dependencies" });
    const execution_spec_mod = createModule(ctx, "tests/analysis/execution/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(execution_spec_mod, .{ .name = "test-execution-graph", .description = "Check execution graph state effects and diagnostics" });
    const eval_cancellation_spec_mod = createModule(ctx, "tests/eval/cancellation/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(eval_cancellation_spec_mod, .{ .name = "test-eval-cancellation", .description = "Run focused document evaluation cancellation tests" });
    const stdlib_cache_spec_mod = createModule(ctx, "tests/modules/stdlib_cache/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(stdlib_cache_spec_mod, .{ .name = "test-stdlib-cache", .description = "Run focused standard-library cache tests" });
    const module_exports_spec_mod = createModule(ctx, "tests/modules/exports/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(module_exports_spec_mod, .{ .name = "test-module-exports", .description = "Run focused selected import and re-export tests" });
    const kernel_modules_spec_mod = createModule(ctx, "tests/modules/kernel/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(kernel_modules_spec_mod, .{ .name = "test-kernel-modules", .description = "Check the kernel namespace and the public modules that re-export it" });
    const module_visibility_spec_mod = createModule(ctx, "tests/modules/visibility/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(module_visibility_spec_mod, .{ .name = "test-module-visibility", .description = "Check that internal modules are importable only from their own package" });
    const stdlib_source_spec_mod = createModule(ctx, "tests/modules/stdlib_source/spec_tests.zig", &.{
        import("compiler", compiler_mod),
        import("stdlib_assets", modules.stdlib_assets),
        import("stdlib_build", modules.stdlib_build),
        import("utils", modules.utils),
    }, true);
    _ = suite.add(stdlib_source_spec_mod, .{ .name = "test-stdlib-source", .description = "Check standard-library source files for definitions and their std: specifications", .working_directory = ".test-tmp/stdlib-source" });
    const module_loader_spec_mod = createModule(ctx, "tests/modules/loader/spec_tests.zig", &.{
        import("compiler", compiler_mod),
        import("utils", modules.utils),
    }, true);
    _ = suite.add(module_loader_spec_mod, .{ .name = "test-module-loader", .description = "Run focused module loader tests" });
    const declaration_spec_mod = createModule(ctx, "tests/compiler/declarations/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(declaration_spec_mod, .{ .name = "test-declarations", .description = "Run focused shared declaration index tests" });

    const nominal_spec_mod = createModule(ctx, "tests/compiler/nominal/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(nominal_spec_mod, .{ .name = "test-nominal-types", .description = "Run focused nominal type identity tests" });

    const operators_spec_mod = createModule(ctx, "tests/analysis/operators/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(operators_spec_mod, .{ .name = "test-operators", .description = "Check the operator overload table and the overloads and references the checker records" });
    const marker_spec_mod = createModule(ctx, "tests/analysis/placement_marker/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(marker_spec_mod, .{ .name = "test-placement-marker", .description = "Check that function names end in '!' exactly when they place objects" });
    const settings_spec_mod = createModule(ctx, "tests/analysis/settings/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(settings_spec_mod, .{ .name = "test-settings-scope", .description = "Check Scope, current_scope, settings setters and effective page settings" });
    const patches_spec_mod = createModule(ctx, "tests/analysis/patches/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(patches_spec_mod, .{ .name = "test-patches", .description = "Check Patch<T> checking positions, application, composition and diagnostics" });
    const arguments_spec_mod = createModule(ctx, "tests/analysis/arguments/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(arguments_spec_mod, .{ .name = "test-named-arguments", .description = "Check named argument binding, diagnostics, recorded parameter sources and evaluation order" });
    const return_facts_mod = createModule(ctx, "tests/analysis/return_facts/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(return_facts_mod, .{ .name = "test-return-facts", .description = "Run focused inference cost and dependency return fact tests" });
    const ownership_spec_mod = createModule(ctx, "tests/analysis/ownership/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(ownership_spec_mod, .{ .name = "test-analysis-ownership", .description = "Check analysis ownership under allocation failure" });
    const captures_spec_mod = createModule(ctx, "tests/analysis/captures/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(captures_spec_mod, .{ .name = "test-captures", .description = "Run focused lambda capture analysis tests" });
    const frames_spec_mod = createModule(ctx, "tests/eval/frames/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(frames_spec_mod, .{ .name = "test-eval-frames", .description = "Check evaluation call frame ownership and resource limits" });
    const environment_spec_mod = createModule(ctx, "tests/eval/environment/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(environment_spec_mod, .{ .name = "test-eval-environment", .description = "Run focused evaluation environment tests" });
    const resources_spec_mod = createModule(ctx, "tests/analysis/resources/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(resources_spec_mod, .{ .name = "test-resource-index", .description = "Run focused dependency resource index tests" });
    const binding_types_mod = createModule(ctx, "tests/compiler/bindings/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(binding_types_mod, .{ .name = "test-binding-types", .description = "Run focused checked binding type tests" });

    const constraints_spec_mod = createModule(ctx, "tests/compiler/constraints/spec_tests.zig", &.{
        import("compiler", compiler_mod),
    }, true);
    _ = suite.add(constraints_spec_mod, .{ .layout_fixture = true, .name = "test-constraint-registration", .description = "Check constraint values, registration and solved relations" });

    const compiler_semantics_support_mod = createModule(ctx, "tests/compiler/semantics/support.zig", &.{
        import("utils", modules.utils),
        import("diagnostic", modules.diagnostic),
        import("compiler", compiler_mod),
        import("layout_testing", suite.layout_testing),
    }, true);
    const compiler_semantics_mod = createModule(ctx, "tests/compiler/semantics/spec_tests.zig", &.{
        import("compiler_semantics", compiler_semantics_support_mod),
    }, true);
    _ = suite.add(compiler_semantics_mod, .{ .name = "test-compiler-semantics", .description = "Run focused compiler semantic tests" });
}
