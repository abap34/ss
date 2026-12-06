pub const Module = struct { spec: []const u8, path: []const u8, source: []const u8 };

pub const modules = [_]Module{
    .{ .spec = "std:assets", .path = "stdlib/assets.ss", .source = @embedFile("assets.ss") },
    .{ .spec = "std:code", .path = "stdlib/code.ss", .source = @embedFile("code.ss") },
    .{ .spec = "std:document", .path = "stdlib/document.ss", .source = @embedFile("document.ss") },
    .{ .spec = "std:graphics", .path = "stdlib/graphics.ss", .source = @embedFile("graphics.ss") },
    .{ .spec = "std:internal/content", .path = "stdlib/internal/content.ss", .source = @embedFile("internal/content.ss") },
    .{ .spec = "std:internal/kernel", .path = "stdlib/internal/kernel.ss", .source = @embedFile("internal/kernel.ss") },
    .{ .spec = "std:internal/numbering", .path = "stdlib/internal/numbering.ss", .source = @embedFile("internal/numbering.ss") },
    .{ .spec = "std:internal/settings", .path = "stdlib/internal/settings.ss", .source = @embedFile("internal/settings.ss") },
    .{ .spec = "std:internal/style", .path = "stdlib/internal/style.ss", .source = @embedFile("internal/style.ss") },
    .{ .spec = "std:latex", .path = "stdlib/latex.ss", .source = @embedFile("latex.ss") },
    .{ .spec = "std:layout", .path = "stdlib/layout.ss", .source = @embedFile("layout.ss") },
    .{ .spec = "std:prelude", .path = "stdlib/prelude.ss", .source = @embedFile("prelude.ss") },
    .{ .spec = "std:query", .path = "stdlib/query.ss", .source = @embedFile("query.ss") },
    .{ .spec = "std:string", .path = "stdlib/string.ss", .source = @embedFile("string.ss") },
    .{ .spec = "std:text", .path = "stdlib/text.ss", .source = @embedFile("text.ss") },
    .{ .spec = "std:theme", .path = "stdlib/theme.ss", .source = @embedFile("theme.ss") },
    .{ .spec = "std:themes/default", .path = "stdlib/themes/default.ss", .source = @embedFile("themes/default.ss") },
    .{ .spec = "std:toc", .path = "stdlib/toc.ss", .source = @embedFile("toc.ss") },
};
