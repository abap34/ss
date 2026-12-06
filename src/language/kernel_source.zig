//! Writes the generated source of `std:internal/kernel` to the path given
//! as the only argument. `zig build kernel-source` runs it on
//! stdlib/internal/kernel.ss.

const std = @import("std");
const kernel = @import("kernel.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.InvalidArguments;
    var out = std.ArrayList(u8).empty;
    try kernel.writeSource(allocator, &out);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.items, .flags = .{ .truncate = true } });
}
