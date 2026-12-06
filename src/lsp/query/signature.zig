//! Signature help: the declaration a call at the cursor resolves to and the
//! parameter the argument at the cursor fills.
const std = @import("std");
const resolve_query = @import("resolve.zig");
const call_site = @import("call_site.zig");
const types = @import("types.zig");

pub fn at(
    allocator: std.mem.Allocator,
    snapshot: anytype,
    req: types.SourceRequest,
    opts: types.QueryOptions,
) !?types.SignatureHelp {
    const budget = types.QueryBudget.start(opts);
    var site = (try call_site.at(allocator, req.source, req.offset, budget)) orelse return null;
    defer site.deinit(allocator);
    const binding = (try declaration(budget, snapshot, req, site)) orelse return null;
    if (budget.expired()) return null;
    return try help(allocator, binding, site);
}

/// The declared function or primitive a call site names.
pub fn declaration(budget: types.QueryBudget, snapshot: anytype, req: types.SourceRequest, site: call_site.CallSite) !?resolve_query.ValueBinding {
    const module = snapshot.moduleForPath(req.path) orelse return null;
    const offset = module.offset(site.open);
    return switch (try resolve_query.selectedValue(budget, snapshot, module.id, offset, site.callee)) {
        .function => |binding| binding,
        .primitive => resolve_query.valueBinding(budget, snapshot, module.id, site.callee.name, site.callee.qualifier, .function),
        .local, .constant, .operator, .unknown => null,
    };
}

fn help(allocator: std.mem.Allocator, binding: resolve_query.ValueBinding, site: call_site.CallSite) !types.SignatureHelp {
    const label = try allocator.dupe(u8, binding.signature);
    errdefer allocator.free(label);
    const documentation = try allocator.dupe(u8, binding.documentation);
    errdefer allocator.free(documentation);
    const parameters = try allocator.alloc([2]usize, binding.parameters.len);
    errdefer allocator.free(parameters);
    // Parameter labels occur in order after the opening parenthesis.
    var cursor = std.mem.indexOfScalar(u8, label, '(') orelse label.len;
    var found: usize = 0;
    for (binding.parameters) |parameter| {
        const start = std.mem.indexOfPos(u8, label, cursor, parameter.label) orelse break;
        cursor = start + parameter.label.len;
        parameters[found] = .{ utf16Length(label[0..start]), utf16Length(label[0..cursor]) };
        found += 1;
    }
    const active = site.activeParameter(binding.parameters, binding.variadic);
    return .{
        .label = label,
        .documentation = documentation,
        .parameters = if (found == parameters.len) parameters else try allocator.realloc(parameters, found),
        .active_parameter = if (active) |index| if (index < found) index else null else null,
    };
}

fn utf16Length(text: []const u8) usize {
    return std.unicode.calcUtf16LeLen(text) catch text.len;
}
