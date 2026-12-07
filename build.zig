const builtin = @import("builtin");
const std = blk: {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 17 or
        builtin.zig_version.order(.{ .major = 0, .minor = 17, .patch = 0 }) == .lt)
    {
        @compileError("ss requires Zig 0.17.x (minimum 0.17.0); found " ++ builtin.zig_version_string);
    }
    break :blk @import("std");
};
const options = @import("build/options.zig");
const project = @import("build/modules.zig");
const dependencies = @import("build/dependencies.zig");
const native_pdf = @import("build/native_pdf.zig");
const cairo = @import("build/cairo.zig");
const qpdf = @import("build/qpdf.zig");
const tree_sitter = @import("build/tree_sitter.zig");
const steps = @import("build/steps.zig");
const tests = @import("build/tests/root.zig");
const visual = @import("build/tests/visual.zig");
const benchmarks = @import("build/benchmarks.zig");
const kernel_source = @import("build/kernel_source.zig");
const licenses = @import("build/licenses.zig");

pub fn build(b: *std.Build) void {
    const ctx = project.Context{
        .b = b,
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    };
    const tree_options = tree_sitter.CompileOptions{
        .b = b,
        .target = ctx.target,
        .optimize = ctx.optimize,
        .ubsan = b.option(bool, "tree-sitter-ubsan", "Compile upstream tree-sitter C sources with UBSan instrumentation") orelse false,
    };
    const created_options = options.create(b);
    const build_options = created_options.build;
    native_pdf.configurePkgConfig(b);
    const qpdf_config = qpdf.config(b);
    const checks = dependencies.create(b, .{
        .pkg_config = qpdf_config.pkg_config,
        .cpp = qpdf_config.cpp,
        .minimum_cairo_version = cairo.minimum_version,
        .maximum_exclusive_cairo_version = cairo.maximum_exclusive_version,
        .minimum_qpdf_version = qpdf.minimum_version,
        .maximum_exclusive_qpdf_version = qpdf.maximum_exclusive_version,
    });
    const bridge = qpdf.create(b, ctx.target, ctx.optimize, qpdf_config, &checks.native_pdf.step);
    const parsers = tree_sitter.create(b);
    b.step("tree-sitter-prepare", "Prepare the pinned tree-sitter runtime and parser sources").dependOn(parsers.step);
    tree_sitter.addOptions(b, build_options, parsers);
    const modules = project.create(ctx, build_options, created_options.stdlib, parsers, tree_options);
    const parser_check = tree_sitter.addAbiCheck(tree_options, parsers);
    b.step("tree-sitter-check", "Check bundled tree-sitter runtime and parsers").dependOn(parser_check);

    const installed_mod = project.createCliModule(ctx, modules, build_options);
    qpdf.link(bridge, b, installed_mod, ctx.target, .installed);
    const installed_exe = b.addExecutable(.{ .name = "ss", .root_module = installed_mod });
    installed_exe.step.dependOn(parser_check);
    b.installArtifact(installed_exe);
    b.getInstallStep().dependOn(&bridge.install.step);
    b.installDirectory(.{
        .source_dir = b.path("stdlib"),
        .install_dir = .prefix,
        .install_subdir = options.installed_stdlib_subdir,
        .include_extensions = &.{".ss"},
    });
    const license_tree = licenses.tree(b, parsers.languages);
    b.installDirectory(.{
        .source_dir = license_tree,
        .install_dir = .prefix,
        .install_subdir = licenses.install_subdir,
    });
    const exe = qpdf.runnable(b, bridge, installed_exe);
    const run = steps.runExecutable(b, exe);
    run.addPassthruArgs();
    b.step("run", "Run the ss CLI").dependOn(&run.step);

    const editor_build = steps.node(b, &checks.node.step, "editor/vscode/scripts/build.js", null);
    editor_build.step.dependOn(&checks.vscode_packages.step);
    tests.register(ctx, modules, build_options, exe, parser_check, parsers.cache_root, checks, bridge, &editor_build.step, license_tree);
    visual.register(ctx, modules, build_options, exe, checks, bridge, &editor_build.step);
    benchmarks.register(ctx, exe, checks);
    kernel_source.register(ctx, modules);
}
