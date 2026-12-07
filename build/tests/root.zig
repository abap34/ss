const std = @import("std");
const project = @import("../modules.zig");
const dependencies = @import("../dependencies.zig");
const qpdf = @import("../qpdf.zig");
const steps = @import("../steps.zig");
const Suite = @import("support.zig").Suite;
const Step = std.Build.Step;

pub fn register(ctx: project.Context, modules: project.ProjectModules, build_options: *Step.Options, exe: std.Build.LazyPath, parser_check: *Step, tree_sitter_cache: []const u8, checks: dependencies.Checks, bridge: qpdf.Bridge, editor_build: *Step, license_tree: std.Build.LazyPath) void {
    const b = ctx.b;
    const all = b.step("test", "Run ss test targets");
    all.dependOn(parser_check);
    const suite = Suite{
        .ctx = ctx,
        .all = all,
        .checks = checks,
        .editor_build = editor_build,
        .bridge = bridge,
        .document_testing = project.createModule(ctx, "tests/support/document.zig", &.{ project.import("core", modules.core), project.import("ast", modules.ast) }, null),
        .allocation_testing = project.createModule(ctx, "tests/support/allocation.zig", &.{}, null),
        .layout_testing = project.createModule(ctx, "tests/support/layout.zig", &.{project.import("core", modules.core)}, null),
    };
    _ = suite.add(project.createModule(ctx, "tests/support/allocation_spec.zig", &.{}, null), .{
        .name = "test-allocation-failures",
        .description = "Check deterministic allocation failure coverage",
    });
    const compiler = project.createCompilerModule(ctx, modules);
    @import("language.zig").register(suite, modules);
    @import("layout.zig").register(suite, modules);
    @import("compiler.zig").register(suite, modules, compiler);
    @import("render.zig").register(suite, modules, build_options);
    @import("editor.zig").register(suite, modules, compiler);
    @import("system.zig").register(suite, modules, build_options, exe);
    @import("runtime.zig").register(suite, exe);

    const diagnostics = steps.node(b, &checks.node.step, "tests/build/dependencies/spec.mjs", checks.executable.getEmittedBin());
    diagnostics.addFileArg(.zig_exe);
    // The spec's builds see the run's own XDG_CACHE_HOME; name the shared
    // tree-sitter cache so they do not prepare sources again.
    diagnostics.setEnvironmentVariable("SS_TEST_TREE_SITTER_CACHE", tree_sitter_cache);
    steps.focused(b, "test-build-dependencies", "Check friendly build dependency diagnostics", &diagnostics.step);

    const layering = steps.node(b, &checks.node.step, "tests/build/layering/spec.mjs", null);
    all.dependOn(&layering.step);
    steps.focused(b, "test-layering", "Check that utils, layout and core import only lower layers", &layering.step);

    const notices = steps.node(b, &checks.node.step, "tests/build/licenses/spec.mjs", null);
    notices.addDirectoryArg(license_tree);
    all.dependOn(&notices.step);
    steps.focused(b, "test-licenses", "Check NOTICE against third_party/ and the license files that install puts beside ss", &notices.step);

    const diagnostic_codes = steps.node(b, &checks.node.step, "tests/core/diagnostic_catalog/codes_spec.mjs", null);
    all.dependOn(&diagnostic_codes.step);
    steps.focused(b, "test-diagnostic-codes", "Check that every diagnostic code in the source is a catalog code", &diagnostic_codes.step);
}
