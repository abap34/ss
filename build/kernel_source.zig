const std = @import("std");
const project = @import("modules.zig");

/// `zig build kernel-source` regenerates stdlib/internal/kernel.ss, the
/// source shown for the kernel namespace, from the primitive registry.
pub fn register(ctx: project.Context, modules: project.ProjectModules) void {
    const b = ctx.b;
    const exe = b.addExecutable(.{
        .name = "kernel-source",
        .root_module = project.createModule(ctx, "src/language/kernel_source.zig", &.{
            project.import("ast", modules.ast),
            project.import("language_type", modules.language_type),
        }, null),
    });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addArg("stdlib/internal/kernel.ss");
    b.step("kernel-source", "Regenerate stdlib/internal/kernel.ss from the primitive registry").dependOn(&run.step);
}
