const std = @import("std");
const syntax = @import("../syntax.zig");
const utils = @import("utils");
const diagnostic_report = @import("diagnostic").report;
const loader = @import("../modules/loader.zig");

pub fn run(io: std.Io, allocator: std.mem.Allocator, input: []const u8, output: ?[]const u8) !void {
    const path = try utils.fs.absolutePath(io, allocator, input);
    defer allocator.free(path);
    const source = utils.fs.readFileAlloc(io, allocator, path) catch |err| {
        var reason_buf: [256]u8 = undefined;
        diagnostic_report.printFileFormat(path, .InputReadFailed, .{ path, utils.err.formatErrorReason(&reason_buf, err) });
        return error.Reported;
    };
    defer allocator.free(source);
    var failure: syntax.ParseFailure = .{};
    var diagnostics = loader.LoadDiagnostics.init(allocator);
    defer diagnostics.deinit();
    var includes = loader.IncludeLoader{ .io = io, .diagnostics = &diagnostics };
    var module = syntax.parseWithOptions(allocator, source, path, .{ .failure = &failure, .include_resolver = includes.resolver() }) catch |err| {
        if (err == error.OutOfMemory) return err;
        @import("../app/diagnostics.zig").printLoadDiagnostics(&diagnostics);
        diagnostic_report.printParseError(path, source, err, failure.diagnostic);
        return error.Reported;
    };
    defer module.deinit(allocator);
    const text = try syntax.printExpandedAlloc(allocator, module);
    defer allocator.free(text);
    if (output) |target| {
        utils.fs.writeFile(io, target, text) catch |err| {
            var reason_buf: [256]u8 = undefined;
            diagnostic_report.printFileFormat(target, .OutputWriteFailed, .{ "expanded source", target, utils.err.formatErrorReason(&reason_buf, err) });
            return error.Reported;
        };
    } else try utils.io.writeStdoutAll(io, text);
}
