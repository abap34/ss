const std = @import("std");
const ast = @import("ast");
const model = @import("model");
const utils = @import("utils");

const json = utils.json;
const type_json = @import("type_json.zig");

pub fn propertyString(allocator: std.mem.Allocator, value: model.Value) ![]const u8 {
    return switch (value) {
        .string => |text| text,
        .enum_case => |case| case.case_name,
        .object, .record, .patch, .path => try taggedPropertyString(allocator, value),
        .number => |number_value| std.fmt.allocPrint(allocator, "{d}", .{number_value}),
        .boolean => |boolean_value| if (boolean_value) "true" else "false",
        else => error.ExpectedStringArgument,
    };
}

pub fn propertyStringNeedsFree(value: model.Value) bool {
    return switch (value) {
        .number, .object, .record, .patch, .path => true,
        .boolean => false,
        else => false,
    };
}

fn taggedPropertyString(allocator: std.mem.Allocator, value: model.Value) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try appendTaggedValueJson(allocator, &out, value);
    return out.toOwnedSlice(allocator);
}

fn appendTaggedValueJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: model.Value) !void {
    switch (value) {
        .none => {
            try out.appendSlice(allocator, "{\"kind\":\"none\"}");
        },
        .string => |text| {
            try out.appendSlice(allocator, "{\"kind\":\"string\",\"value\":");
            try json.appendString(allocator, out, text);
            try out.append(allocator, '}');
        },
        .object => |id| {
            try out.appendSlice(allocator, "{\"kind\":\"object\",\"value\":");
            const text = try std.fmt.allocPrint(allocator, "{d}", .{id});
            defer allocator.free(text);
            try out.appendSlice(allocator, text);
            try out.append(allocator, '}');
        },
        .enum_case => |case| {
            try out.appendSlice(allocator, "{\"kind\":\"enum\",\"type\":");
            try json.appendString(allocator, out, case.enum_name);
            try appendModuleId(allocator, out, case.module_id);
            try out.appendSlice(allocator, ",\"case\":");
            try json.appendString(allocator, out, case.case_name);
            try out.append(allocator, '}');
        },
        .record => |record| {
            try out.appendSlice(allocator, "{\"kind\":\"record\",\"type\":");
            try type_json.append(allocator, out, record.ty);
            try out.appendSlice(allocator, ",\"fields\":[");
            for (record.fields.items, 0..) |field, index| {
                if (index > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"name\":");
                try json.appendString(allocator, out, field.name);
                try out.appendSlice(allocator, ",\"explicit\":");
                try out.appendSlice(allocator, if (field.explicit) "true" else "false");
                try out.appendSlice(allocator, ",\"value\":");
                try appendTaggedValueJson(allocator, out, field.value);
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "]}");
        },
        // As in the dump: set entries flattened to dotted paths.
        .patch => |patch| {
            try out.appendSlice(allocator, "{\"kind\":\"patch\",\"type\":");
            try type_json.append(allocator, out, patch.ty);
            try out.appendSlice(allocator, ",\"entries\":[");
            const entries = try model.patch.flatten(allocator, patch.trie);
            defer model.patch.freeFlat(allocator, entries);
            for (entries, 0..) |entry, index| {
                if (index > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"path\":");
                try json.appendString(allocator, out, entry.path);
                try out.appendSlice(allocator, ",\"value\":");
                try appendTaggedValueJson(allocator, out, entry.value.*);
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "]}");
        },
        .path => |path| {
            try out.appendSlice(allocator, "{\"kind\":\"path\",\"commands\":[");
            for (path.commands, 0..) |command, index| {
                if (index > 0) try out.append(allocator, ',');
                switch (command) {
                    .move_to => |point| try appendPathPointJson(allocator, out, "move", point),
                    .line_to => |point| try appendPathPointJson(allocator, out, "line", point),
                    .cubic_to => |cubic| {
                        try out.appendSlice(allocator, "{\"verb\":\"cubic\",\"control1_x\":");
                        try appendFloatJson(allocator, out, cubic.control1.x);
                        try out.appendSlice(allocator, ",\"control1_y\":");
                        try appendFloatJson(allocator, out, cubic.control1.y);
                        try out.appendSlice(allocator, ",\"control2_x\":");
                        try appendFloatJson(allocator, out, cubic.control2.x);
                        try out.appendSlice(allocator, ",\"control2_y\":");
                        try appendFloatJson(allocator, out, cubic.control2.y);
                        try out.appendSlice(allocator, ",\"x\":");
                        try appendFloatJson(allocator, out, cubic.end.x);
                        try out.appendSlice(allocator, ",\"y\":");
                        try appendFloatJson(allocator, out, cubic.end.y);
                        try out.append(allocator, '}');
                    },
                    .close => try out.appendSlice(allocator, "{\"verb\":\"close\"}"),
                }
            }
            try out.appendSlice(allocator, "]}");
        },
        .number => |number_value| {
            try out.appendSlice(allocator, "{\"kind\":\"number\",\"value\":");
            const text = try std.fmt.allocPrint(allocator, "{d}", .{number_value});
            defer allocator.free(text);
            try out.appendSlice(allocator, text);
            try out.append(allocator, '}');
        },
        .boolean => |boolean_value| {
            try out.appendSlice(allocator, if (boolean_value) "{\"kind\":\"bool\",\"value\":true}" else "{\"kind\":\"bool\",\"value\":false}");
        },
        else => return error.ExpectedStringArgument,
    }
}

fn appendModuleId(allocator: std.mem.Allocator, out: *std.ArrayList(u8), module_id: ?u32) !void {
    if (module_id) |id| {
        const text = try std.fmt.allocPrint(allocator, ",\"module\":{d}", .{id});
        defer allocator.free(text);
        try out.appendSlice(allocator, text);
    }
}

fn appendPathPointJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), verb: []const u8, point: model.PathPoint) !void {
    try out.appendSlice(allocator, "{\"verb\":");
    try json.appendString(allocator, out, verb);
    try out.appendSlice(allocator, ",\"x\":");
    try appendFloatJson(allocator, out, point.x);
    try out.appendSlice(allocator, ",\"y\":");
    try appendFloatJson(allocator, out, point.y);
    try out.append(allocator, '}');
}

fn appendFloatJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: f32) !void {
    if (!std.math.isFinite(value)) return error.InvalidValueTag;
    const text = try std.fmt.allocPrint(allocator, "{d}", .{value});
    defer allocator.free(text);
    try out.appendSlice(allocator, text);
}
