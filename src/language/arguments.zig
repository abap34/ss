//! Static semantics of call arguments. A call to a declaration binds its
//! source-ordered arguments to the declared parameters:
//!
//! 1. Positional arguments fill the first parameters in order. More
//!    positional arguments than parameters are too many.
//! 2. Each named argument fills the parameter of that name. An unknown name
//!    or a parameter that is already filled is an error.
//! 3. Every remaining parameter takes its default; one without a default is
//!    missing.
//! 4. A variadic tail of a kernel primitive is filled positionally only.
//!
//! The checker binds each call once and records the resulting sources;
//! evaluation, the abstract interpretation and editor queries read that
//! record instead of resolving names again.
const std = @import("std");
const ast = @import("ast");

pub const ParamSource = ast.ParamSource;

pub const Parameter = struct {
    name: []const u8,
    has_default: bool = false,
};

pub const Failure = union(enum) {
    /// The first argument beyond the parameters.
    too_many: struct { argument: usize, limit: usize },
    unknown: struct { argument: usize, suggestion: ?[]const u8 },
    /// A named argument for a parameter that an earlier argument fills.
    duplicate: struct { argument: usize, parameter: usize, previous: usize },
    missing: struct { parameter: usize },
    variadic_by_name: struct { argument: usize },
};

pub const Binding = union(enum) {
    /// The source of each parameter, in parameter order.
    sources: []ParamSource,
    failure: Failure,
};

/// Binds `count` arguments with the given names to `parameters`. A
/// variadic declaration accepts any number of trailing positional
/// arguments for its last parameter; its sources are then the positional
/// identity and are not materialized.
pub fn bind(allocator: std.mem.Allocator, parameters: []const Parameter, variadic: bool, names: ast.ArgumentNames, count: usize) !Binding {
    if (variadic) {
        if (names.first()) |index| {
            const name = names.get(index).?.name;
            for (parameters) |parameter| if (std.mem.eql(u8, parameter.name, name)) return .{ .failure = .{ .variadic_by_name = .{ .argument = index } } };
            return .{ .failure = .{ .unknown = .{ .argument = index, .suggestion = suggest(parameters, name) } } };
        }
        return .{ .sources = &.{} };
    }
    const positional = names.first() orelse count;
    if (positional > parameters.len) return .{ .failure = .{ .too_many = .{ .argument = parameters.len, .limit = parameters.len } } };
    const filled = try allocator.alloc(?u16, parameters.len);
    defer allocator.free(filled);
    @memset(filled, null);
    for (0..positional) |index| filled[index] = @intCast(index);
    for (positional..count) |index| {
        // Recovery may leave a positional hole after a named argument.
        const name = (names.get(index) orelse continue).name;
        const parameter = for (parameters, 0..) |parameter, position| {
            if (std.mem.eql(u8, parameter.name, name)) break position;
        } else return .{ .failure = .{ .unknown = .{ .argument = index, .suggestion = suggest(parameters, name) } } };
        if (filled[parameter]) |previous| return .{ .failure = .{ .duplicate = .{ .argument = index, .parameter = parameter, .previous = previous } } };
        filled[parameter] = @intCast(index);
    }
    const sources = try allocator.alloc(ParamSource, parameters.len);
    errdefer allocator.free(sources);
    for (parameters, filled, sources, 0..) |parameter, argument, *source, index| {
        if (argument) |position| {
            source.* = .{ .argument = position };
        } else if (parameter.has_default) {
            source.* = .default;
        } else {
            allocator.free(sources);
            return .{ .failure = .{ .missing = .{ .parameter = index } } };
        }
    }
    return .{ .sources = sources };
}

/// The parameter that argument `index` of a call fills by the rules above,
/// without checking the call as a whole: a positional argument fills its
/// position, a named one the parameter of its name. Null when it fills
/// none. Queries over calls that the checker has not bound, such as
/// unfinished calls in the editor, use it. `parameters` is a slice of
/// parameter names or of values with a `name` field.
pub fn parameterOfArgument(names: ast.ArgumentNames, index: usize, parameters: anytype) ?usize {
    const name = (names.get(index) orelse return if (index < parameters.len) index else null).name;
    for (parameters, 0..) |parameter, position| {
        if (std.mem.eql(u8, parameterName(parameter), name)) return position;
    }
    return null;
}

fn parameterName(parameter: anytype) []const u8 {
    return if (@TypeOf(parameter) == []const u8) parameter else parameter.name;
}

/// The parameter an argument fills.
pub fn parameterOf(sources: []const ParamSource, argument: usize) ?usize {
    for (sources, 0..) |source, index| switch (source) {
        .argument => |position| if (position == argument) return index,
        .default => {},
    };
    return null;
}

/// The argument that fills a parameter: from the recorded sources of a call
/// with named arguments, or by position when every argument is positional.
pub fn argumentFor(sources: ?[]const ParamSource, parameter: usize, count: usize) ?usize {
    if (sources) |known| {
        if (parameter >= known.len) return null;
        return switch (known[parameter]) {
            .argument => |position| position,
            .default => null,
        };
    }
    return if (parameter < count) parameter else null;
}

/// The parameter name closest to an unknown one, when it is plausibly a typo.
pub fn suggest(parameters: []const Parameter, name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: usize = @max(@as(usize, 1), name.len / 3) + 1;
    for (parameters) |parameter| {
        const distance = editDistance(parameter.name, name, best_distance) orelse continue;
        if (distance < best_distance) {
            best = parameter.name;
            best_distance = distance;
        }
    }
    return best;
}

/// The Levenshtein distance between two short names, or null when it is at
/// least `limit`.
fn editDistance(a: []const u8, b: []const u8, limit: usize) ?usize {
    const max_len = 64;
    if (a.len > max_len or b.len > max_len) return null;
    if ((if (a.len > b.len) a.len - b.len else b.len - a.len) >= limit) return null;
    var previous: [max_len + 1]usize = undefined;
    var current: [max_len + 1]usize = undefined;
    for (0..b.len + 1) |j| previous[j] = j;
    for (a, 0..) |ca, i| {
        current[0] = i + 1;
        for (b, 0..) |cb, j| {
            const substitution = previous[j] + @intFromBool(ca != cb);
            current[j + 1] = @min(substitution, @min(previous[j + 1] + 1, current[j] + 1));
        }
        @memcpy(previous[0 .. b.len + 1], current[0 .. b.len + 1]);
    }
    return if (previous[b.len] < limit) previous[b.len] else null;
}
