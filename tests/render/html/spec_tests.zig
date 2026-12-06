const std = @import("std");
const c = @import("pdf_ffi").c;
const render = @import("render");
const html = @import("render_html");
const render_support = @import("render_test_support");
const render_resources = @import("render_resources");

const testing = std.testing;

fn addDocumentSemantics(ir: *render.Ir) !void {
    const nodes = try testing.allocator.alloc(render.SemanticNode, ir.pages.len + 1);
    errdefer testing.allocator.free(nodes);
    const page_ids = try testing.allocator.alloc(render.SemanticId, ir.pages.len);
    for (ir.pages, 0..) |_, index| {
        const id: render.SemanticId = @intCast(index + 2);
        page_ids[index] = id;
        nodes[index + 1] = .{ .id = id, .role = .page };
    }
    nodes[0] = .{ .id = 1, .role = .document, .children = page_ids };
    ir.semantics = .{ .root = 1, .nodes = nodes };
}

fn deleteOutput(path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(testing.io, path) catch {};
    cwd.deleteTree(testing.io, path) catch {};
}

fn prepareOutput(path: []const u8) !void {
    deleteOutput(path);
    const parent = std.fs.path.dirname(path) orelse return;
    try std.Io.Dir.cwd().createDirPath(testing.io, parent);
}

fn embeddedStyleSheet(document: []const u8) ![]u8 {
    const prefix = "<script type=\"text/plain\" data-ss-stylesheet>data:text/css;charset=utf-8;base64,";
    const start = (std.mem.indexOf(u8, document, prefix) orelse return error.MissingEmbeddedStyleSheet) + prefix.len;
    const end_offset = std.mem.indexOf(u8, document[start..], "</script>") orelse return error.InvalidEmbeddedStyleSheet;
    const encoded = document[start .. start + end_offset];
    const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    const decoded = try testing.allocator.alloc(u8, size);
    errdefer testing.allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, encoded);
    return decoded;
}

fn firstEmbeddedResource(document: []const u8) ![]u8 {
    const prefix = "<script type=\"application/octet-stream\" data-ss-resource=\"";
    const tag_start = std.mem.indexOf(u8, document, prefix) orelse return error.MissingEmbeddedResource;
    const body_offset = std.mem.indexOfScalar(u8, document[tag_start..], '>') orelse return error.InvalidEmbeddedResource;
    const start = tag_start + body_offset + 1;
    const end_offset = std.mem.indexOf(u8, document[start..], "</script>") orelse return error.InvalidEmbeddedResource;
    const encoded = document[start .. start + end_offset];
    const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    const decoded = try testing.allocator.alloc(u8, size);
    errdefer testing.allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, encoded);
    return decoded;
}

fn pdfItemOpeningTag(document: []const u8, copy_annotations: bool) ![]const u8 {
    const policy = if (copy_annotations) "data-copy-annotations=\"true\"" else "data-copy-annotations=\"false\"";
    const policy_index = std.mem.indexOf(u8, document, policy) orelse return error.MissingPdfItem;
    const start = std.mem.lastIndexOf(u8, document[0..policy_index], "<div class=\"ss-item ss-pdf\"") orelse return error.MissingPdfItem;
    const end_offset = std.mem.indexOfScalar(u8, document[policy_index..], '>') orelse return error.InvalidPdfItem;
    return document[start .. policy_index + end_offset + 1];
}

test "HTML renderer writes deterministic normal elements with escaped text" {
    const output = ".test-tmp/render-html/basic.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 8, .index = 0, .width = 1280, .height = 720 };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        null,
        .{ .x = 0, .y = 0, .width = 1280, .height = 720 },
        .{ .r = 1, .g = 1, .b = 1 },
    );
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try render_support.appendText(
        testing.allocator,
        testing.io,
        &pages[0],
        &resources,
        &fonts,
        42,
        72,
        120,
        500,
        "<selectable & text>",
        .{ .family = "sans", .weight = 400, .style = .normal, .stretch = .normal },
        24,
        .{ .r = 0, .g = 0, .b = 0 },
    );
    const catalogs = try render_support.takeCatalogs(testing.allocator, &resources, &fonts);
    ir.resources = catalogs.resources;
    ir.fonts = catalogs.fonts;

    try html.write(testing.allocator, testing.io, &ir, output);
    const first = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "<section class=\"ss-page\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "data-ss-page-index=\"1\" data-ss-active=\"true\" aria-hidden=\"false\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "<span class=\"ss-item ss-text\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "<span class=\"ss-text-select\">&lt;selectable &amp; text&gt;</span>") != null);
    try testing.expect(std.mem.indexOf(u8, first, "&lt;") != null);
    try testing.expect(std.mem.indexOf(u8, first, "&amp;") != null);
    try testing.expect(std.mem.indexOf(u8, first, "&gt;") != null);
    // The background is a vector path; text stays HTML rather than SVG text.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, first, "<svg class=\"ss-item ss-vector-path\""));
    try testing.expect(std.mem.indexOf(u8, first, "<defs>") == null);
    try testing.expect(std.mem.indexOf(u8, first, "<text") == null);
    try testing.expect(std.mem.indexOf(u8, first, "foreignObject") == null);
    try testing.expect(std.mem.indexOf(u8, first, "application/pdf") == null);
    try testing.expect(std.mem.indexOf(u8, first, "ss.js") == null);
    try testing.expect(std.mem.indexOf(u8, first, "data-pango-baseline") == null);
    try testing.expect(std.mem.indexOf(u8, first, "data-ss-baseline-y=\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "data:text/css;charset=utf-8;base64,") != null);
    try testing.expect(std.mem.indexOf(u8, first, "html:not([data-ss-ready]):not([data-ss-error]) body{visibility:hidden}") != null);
    const first_css = try embeddedStyleSheet(first);
    defer testing.allocator.free(first_css);
    try testing.expect(std.mem.indexOf(u8, first_css, ".ss-page") != null);
    try testing.expect(std.mem.indexOf(u8, first_css, "ss-resource:font:") != null);
    try testing.expect(std.mem.indexOf(u8, first_css, "ascent-override") == null);
    try testing.expect(std.mem.indexOf(u8, first_css, "descent-override") == null);
    try testing.expect(std.mem.indexOf(u8, first_css, "line-gap-override") == null);
    try testing.expect(std.mem.indexOf(u8, first, "data-ss-resource=\"ss-resource:font:") != null);
    const first_resource = try firstEmbeddedResource(first);
    defer testing.allocator.free(first_resource);
    try testing.expect(first_resource.len > 48 * 1024);

    try html.write(testing.allocator, testing.io, &ir, output);
    const second = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);
}

test "HTML renderer leaves a directory destination intact" {
    const output = ".test-tmp/render-html/directory-output";
    try prepareOutput(output);
    try std.Io.Dir.cwd().createDirPath(testing.io, output);
    defer deleteOutput(output);

    const pages = try testing.allocator.alloc(render.Page, 0);
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    var failure = html.WriteFailure{};
    try testing.expectError(error.OutputPathNotFile, html.writeWithFailure(testing.allocator, testing.io, &ir, output, .{}, &failure));
    try testing.expectEqual(html.WriteFailureKind.output, failure.kind);
    try testing.expectEqual(error.OutputPathNotFile, failure.cause.?);
    var directory = try std.Io.Dir.cwd().openDir(testing.io, output, .{});
    directory.close(testing.io);
}

test "HTML renderer reports a non-directory output path component" {
    const blocker = ".test-tmp/render-html/output-blocker";
    const output = ".test-tmp/render-html/output-blocker/document.html";
    try prepareOutput(blocker);
    defer deleteOutput(blocker);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = blocker, .data = "blocker" });

    const pages = try testing.allocator.alloc(render.Page, 0);
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    var failure = html.WriteFailure{};
    try testing.expectError(error.NotDir, html.writeWithFailure(testing.allocator, testing.io, &ir, output, .{}, &failure));
    try testing.expectEqual(html.WriteFailureKind.output, failure.kind);
    try testing.expectEqualStrings("create HTML output file", failure.operation);
    try testing.expectEqual(error.NotDir, failure.cause.?);
}

test "HTML renderer distinguishes input materialization from output writes" {
    const output = ".test-tmp/render-html/invalid-input.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    const pages = try testing.allocator.alloc(render.Page, 0);
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    var failure = html.WriteFailure{};
    html.writeWithFailure(testing.allocator, testing.io, &ir, output, .{}, &failure) catch |err| {
        try testing.expectEqual(html.WriteFailureKind.materialization, failure.kind);
        try testing.expectEqualStrings("validate HTML render input", failure.operation);
        try testing.expectEqual(err, failure.cause.?);
        return;
    };
    return error.ExpectedHtmlValidationFailure;
}

test "HTML fragment cache reuses display text and invalidates visual changes" {
    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .{ .r = 1, .g = 0, .b = 0 },
    );
    try ir.validate();

    var cache = html.Cache.init(testing.allocator);
    defer cache.deinit();
    var first = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
    defer first.deinit(testing.allocator);
    var second = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
    defer second.deinit(testing.allocator);
    try testing.expectEqual(@intFromPtr(first.html.ptr), @intFromPtr(second.html.ptr));
    try testing.expectEqual(@intFromPtr(first.css.ptr), @intFromPtr(second.css.ptr));
    const first_html = try testing.allocator.dupe(u8, first.html);
    defer testing.allocator.free(first_html);

    pages[0].items.items[0].vector_path.fill.base = .{ .solid = .{ .r = 0, .g = 0, .b = 1 } };
    var changed = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
    defer changed.deinit(testing.allocator);
    try testing.expect(@intFromPtr(first.html.ptr) != @intFromPtr(changed.html.ptr));
    for (0..3) |index| {
        pages[0].items.items[0].vector_path.fill.base = .{ .solid = .{
            .r = @as(f32, @floatFromInt(index + 1)) / 10,
            .g = 0.25,
            .b = 0.75,
        } };
        var replacement = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
        replacement.deinit(testing.allocator);
    }
    try testing.expectEqualStrings(first_html, first.html);
}

test "HTML fragment asset digest matches the published bytes" {
    const resources = blk: {
        const bytes = try testing.allocator.dupe(u8, "raster resource bytes");
        errdefer testing.allocator.free(bytes);
        const entries = try testing.allocator.alloc(render.Resource, 1);
        errdefer testing.allocator.free(entries);
        const name = try testing.allocator.dupe(u8, "resource.bin");
        errdefer testing.allocator.free(name);
        entries[0] = .{
            .id = render.identifyResource(.raster, bytes),
            .kind = .raster,
            .name = name,
            .bytes = bytes,
            .metadata = .{ .raster = .{
                .pixel_width = 1,
                .pixel_height = 1,
                .oriented_width = 1,
                .oriented_height = 1,
                .orientation = .normal,
                .color_space = .unknown,
                .has_alpha = false,
            } },
        };
        break :blk render.ResourceGraph{ .entries = entries };
    };
    const resource_id = resources.entries[0].id;
    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{
        .pages = pages,
        .resources = resources,
    };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try pages[0].appendRaster(
        testing.allocator,
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        resource_id,
    );

    var cache = html.Cache.init(testing.allocator);
    defer cache.deinit();
    var fragment = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
    defer fragment.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), fragment.assets.assets.len);
    const asset = fragment.assets.assets[0];
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(asset.bytes, &expected_digest, .{});
    try testing.expectEqualSlices(u8, &expected_digest, &asset.digest);
    try testing.expectEqual(@intFromPtr(resources.entries[0].bytes.ptr), @intFromPtr(asset.bytes.ptr));
}

test "HTML fragment keeps font assets alive across cache eviction" {
    var source: [32]u8 = @splat(0);
    @memcpy(source[0..4], "\x00\x01\x00\x00");
    std.mem.writeInt(u16, source[4..6], 1, .big);
    @memcpy(source[12..16], "TEST");
    std.mem.writeInt(u32, source[20..24], 28, .big);
    std.mem.writeInt(u32, source[24..28], 1, .big);
    const font_count = 33;
    var ir = blk: {
        const entries = try testing.allocator.alloc(render.Resource, font_count);
        var initialized: usize = 0;
        errdefer {
            for (entries[0..initialized]) |*resource| resource.deinit(testing.allocator);
            testing.allocator.free(entries);
        }
        var font_builder = render.FontBuilder{};
        defer font_builder.deinit(testing.allocator);
        for (entries, 0..) |*entry, index| {
            entry.* = resource: {
                const bytes = try testing.allocator.dupe(u8, &source);
                errdefer testing.allocator.free(bytes);
                bytes[28] = @intCast(index + 1);
                const name = try std.fmt.allocPrint(testing.allocator, "font-{d}.ttf", .{index});
                errdefer testing.allocator.free(name);
                break :resource .{
                    .id = render.identifyResource(.font, bytes),
                    .kind = .font,
                    .name = name,
                    .bytes = bytes,
                    .metadata = .{ .font = .{ .collection = false } },
                    .identity_verified = true,
                };
            };
            initialized += 1;
            _ = try font_builder.add(testing.allocator, testing.io, .{
                .resource = entry.id,
                .face_index = 0,
                .family = "Cache lifetime test",
                .postscript_name = "CacheLifetimeTest",
                .weight = 400,
                .style = .normal,
                .stretch = .normal,
                .ascent_ratio = 0.8,
                .descent_ratio = 0.2,
                .line_gap_ratio = 0,
                .underline_position_ratio = -0.1,
                .underline_thickness_ratio = 0.05,
                .strikethrough_position_ratio = 0.3,
                .strikethrough_thickness_ratio = 0.05,
            });
        }
        std.mem.sort(render.Resource, entries, {}, struct {
            fn lessThan(_: void, lhs: render.Resource, rhs: render.Resource) bool {
                return std.mem.order(u8, &lhs.id, &rhs.id) == .lt;
            }
        }.lessThan);
        var fonts = try font_builder.take(testing.allocator);
        errdefer fonts.deinit(testing.allocator);
        const pages = try testing.allocator.alloc(render.Page, 0);
        errdefer testing.allocator.free(pages);
        break :blk render.Ir{
            .pages = pages,
            .resources = .{ .entries = entries },
            .fonts = fonts,
        };
    };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    var cache = html.Cache.init(testing.allocator);
    defer cache.deinit();
    var fragment = try html.prepareFragment(testing.allocator, &ir, ir.displayFingerprint(), &cache);
    defer fragment.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, font_count), fragment.assets.assets.len);
    for (fragment.assets.assets) |asset| {
        var expected_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(asset.bytes, &expected_digest, .{});
        try testing.expectEqualSlices(u8, &expected_digest, &asset.digest);
    }
}

test "HTML renderer keeps emoji selectable when the resolved font forbids embedding" {
    const output = ".test-tmp/render-html/emoji.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try render_support.appendText(
        testing.allocator,
        testing.io,
        &pages[0],
        &resources,
        &fonts,
        7,
        20,
        60,
        240,
        "selectable 👍 emoji",
        .{ .family = "sans", .weight = 400, .style = .normal, .stretch = .normal },
        24,
        .{ .r = 0, .g = 0, .b = 0 },
    );
    const catalogs = try render_support.takeCatalogs(testing.allocator, &resources, &fonts);
    ir.resources = catalogs.resources;
    ir.fonts = catalogs.fonts;

    try html.write(testing.allocator, testing.io, &ir, output);
    const document = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(document);
    const css = try embeddedStyleSheet(document);
    defer testing.allocator.free(css);
    try testing.expect(std.mem.indexOf(u8, document, "👍") != null);
    if (std.mem.indexOf(u8, css, "Apple Color Emoji") != null) {
        try testing.expect(std.mem.indexOf(u8, css, "local('Apple Color Emoji')") != null);
    }
}

test "HTML renderer applies page labels transforms clips opacity and blending" {
    const output = ".test-tmp/render-html/effects.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{
        .page_id = 8,
        .index = 0,
        .name = try testing.allocator.dupe(u8, "Effects & labels"),
        .width = 320,
        .height = 180,
    };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        42,
        .{ .x = 20, .y = 30, .width = 80, .height = 40 },
        .{ .r = 1, .g = 0, .b = 0 },
    );
    const header = &pages[0].items.items[0].vector_path.header;
    header.transform = .{ .xx = 2, .yy = 1.5, .x0 = 5, .y0 = 7 };
    header.clip = .{ .rect = .{ .x = 30, .y = 35, .width = 50, .height = 20 } };
    header.opacity = 0.5;
    header.blend_mode = .screen;
    var corners: [10]render.PathCommand = undefined;
    try pages[0].appendVectorPath(
        testing.allocator,
        43,
        render.path.roundedRect(&corners, .{ .x = 120, .y = 60, .width = 80, .height = 40 }, 10),
        .{},
        .{ .color = .{ .r = 0, .g = 0, .b = 1 }, .width = 6 },
    );

    try html.write(testing.allocator, testing.io, &ir, output);
    const generated = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(generated);
    try testing.expect(std.mem.indexOf(u8, generated, "aria-label=\"Effects &amp; labels\"") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "opacity:0.500000;mix-blend-mode:screen;") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "transform:translate(25.000000000pt,22.000000000pt) matrix(2.000000000000,0.000000000000,0.000000000000,1.500000000000,0,0);") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "clip-path:polygon(10.000000pt 5.000000pt,60.000000pt 5.000000pt,60.000000pt 25.000000pt,10.000000pt 25.000000pt);") != null);
    // The stroked rounded rectangle is the same path the PDF backend
    // strokes, framed by its ink bounds.
    try testing.expect(std.mem.indexOf(u8, generated, "left:117.000000pt;top:57.000000pt;width:86.000000pt;height:46.000000pt\" viewBox=\"117.000000000 57.000000000 86.000000000 46.000000000\"") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "d=\"M 130.000000000 60.000000000 L 190.000000000 60.000000000 C 195.522847498 60.000000000 200.000000000 64.477152502 200.000000000 70.000000000 ") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "stroke-width=\"6.000000000\"") != null);
    try testing.expect(std.mem.indexOf(u8, generated, "border-radius") == null);
}

test "HTML renderer writes translucent vector strokes" {
    const output = ".test-tmp/render-html/stroke-opacity.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 9, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    const line = [_]render.PathCommand{
        .{ .move_to = .{ .x = 20, .y = 40 } },
        .{ .line_to = .{ .x = 200, .y = 40 } },
    };
    try pages[0].appendVectorPath(testing.allocator, 44, &line, .{}, .{ .color = .{ .r = 0, .g = 0, .b = 1 }, .width = 3, .opacity = 0.4 });
    try pages[0].appendVectorPath(testing.allocator, 45, &line, .{}, .{ .color = .{ .r = 0, .g = 0, .b = 1 }, .width = 3 });

    try html.write(testing.allocator, testing.io, &ir, output);
    const generated = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(generated);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, generated, " stroke-opacity=\"0.400000\""));
}

test "HTML renderer embeds LaTeX PDF with math semantics" {
    const output = ".test-tmp/render-html/latex.html";
    const resource_path = ".test-tmp/render-html/latex-source.pdf";
    try prepareOutput(output);
    defer deleteOutput(output);
    const resource_path_z = try testing.allocator.dupeSentinel(u8, resource_path, 0);
    defer testing.allocator.free(resource_path_z);
    const pdf = c.ss_pdf_create(resource_path_z.ptr, 120, 60) orelse return error.CairoCreateFailed;
    defer c.ss_pdf_destroy(pdf);
    c.ss_pdf_end_page(pdf);
    try testing.expectEqual(@as(c_int, 0), c.ss_pdf_finish(pdf));
    defer std.Io.Dir.cwd().deleteFile(testing.io, resource_path) catch {};

    var resource_builder = render_resources.Builder{};
    defer resource_builder.deinit(testing.allocator);
    const latex_resource = try resource_builder.addPath(testing.allocator, testing.io, .latex_pdf, resource_path);
    var resources = try resource_builder.take(testing.allocator);
    errdefer resources.deinit(testing.allocator);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 9, .index = 0, .width = 1280, .height = 720 };
    var ir = render.Ir{ .resources = resources, .pages = pages };
    resources = .{};
    defer ir.deinit(testing.allocator);
    try pages[0].appendLatexPdf(
        testing.allocator,
        43,
        .{ .x = 80, .y = 100, .width = 120, .height = 60 },
        latex_resource,
        0,
        .crop,
    );
    pages[0].items.items[0].setSemanticId(3);
    pages[0].reading_order = try testing.allocator.dupe(render.SemanticId, &.{3});
    const semantic_nodes = try testing.allocator.alloc(render.SemanticNode, 3);
    semantic_nodes[0] = .{
        .id = 1,
        .role = .document,
        .children = try testing.allocator.dupe(render.SemanticId, &.{2}),
    };
    semantic_nodes[1] = .{
        .id = 2,
        .role = .page,
        .children = try testing.allocator.dupe(render.SemanticId, &.{3}),
    };
    semantic_nodes[2] = .{
        .id = 3,
        .role = .math,
        .items = try testing.allocator.dupe(render.ItemId, &.{pages[0].items.items[0].header().item_id}),
        .text = try testing.allocator.dupe(u8, "$x_1^2 + \\frac{\\alpha}{\\sqrt{y}}$"),
    };
    ir.semantics = .{ .root = 1, .nodes = semantic_nodes };

    try html.write(testing.allocator, testing.io, &ir, output);
    const document = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(document);
    try testing.expect(std.mem.indexOf(u8, document, "class=\"ss-item ss-latex ss-pdf\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-pdf-src=\"ss-resource:latex_pdf:") != null);
    try testing.expect(std.mem.indexOf(u8, document, "class=\"ss-latex-semantic\" role=\"math\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "aria-label=\"$x_1^2 + \\frac{\\alpha}{\\sqrt{y}}$\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "MathML") == null);
}

test "HTML renderer packages PDF.js with explicit page geometry" {
    const output = ".test-tmp/render-html/pdf.html";
    const resource_path = ".test-tmp/render-html/pdf-source.pdf";
    try prepareOutput(output);
    defer deleteOutput(output);
    const resource_path_z = try testing.allocator.dupeSentinel(u8, resource_path, 0);
    defer testing.allocator.free(resource_path_z);
    const pdf = c.ss_pdf_create(resource_path_z.ptr, 120, 60) orelse return error.CairoCreateFailed;
    defer c.ss_pdf_destroy(pdf);
    c.ss_pdf_end_page(pdf);
    try testing.expectEqual(@as(c_int, 0), c.ss_pdf_finish(pdf));
    defer std.Io.Dir.cwd().deleteFile(testing.io, resource_path) catch {};

    var resource_builder = render_resources.Builder{};
    defer resource_builder.deinit(testing.allocator);
    const pdf_resource = try resource_builder.addPath(testing.allocator, testing.io, .pdf, resource_path);
    var resources = try resource_builder.take(testing.allocator);
    errdefer resources.deinit(testing.allocator);
    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 10, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{ .resources = resources, .pages = pages };
    resources = .{};
    defer ir.deinit(testing.allocator);
    ir.resources.entries[0].metadata.pdf.pages[0].user_unit = 2;
    try addDocumentSemantics(&ir);
    try pages[0].appendPdfPage(
        testing.allocator,
        44,
        .{ .x = 20, .y = 30, .width = 240, .height = 120 },
        pdf_resource,
        0,
        .crop,
        true,
    );
    try pages[0].appendPdfPage(
        testing.allocator,
        45,
        .{ .x = 20, .y = 30, .width = 240, .height = 120 },
        pdf_resource,
        0,
        .crop,
        false,
    );

    try html.write(testing.allocator, testing.io, &ir, output);
    const document = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(document);
    try testing.expect(std.mem.indexOf(u8, document, "class=\"ss-item ss-pdf\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-view-box=\"0.000000000,0.000000000,120.000000000,60.000000000\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-rotation=\"0\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-canvas-background=\"transparent\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-copy-annotations=\"true\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "<canvas") == null);
    const css = try embeddedStyleSheet(document);
    defer testing.allocator.free(css);
    try testing.expect(std.mem.indexOf(u8, css, ".ss-pdf .textLayer { overflow: visible;") != null);
    try testing.expect(std.mem.indexOf(u8, css, ".ss-pdf [data-main-rotation=\"90\"]") != null);
    try testing.expect(std.mem.indexOf(u8, css, "html[data-ss-print-layout] .ss-document > .ss-page") != null);
    const interactive_pdf = try pdfItemOpeningTag(document, true);
    try testing.expect(std.mem.indexOf(u8, interactive_pdf, "aria-hidden") == null);
    const decorative_pdf = try pdfItemOpeningTag(document, false);
    try testing.expect(std.mem.indexOf(u8, decorative_pdf, "aria-hidden=\"true\"") != null);
    try testing.expect(std.mem.count(u8, document, "class=\"ss-pdf-layer ss-pdf-text\" aria-hidden=\"true\"") == 2);
    try testing.expect(std.mem.indexOf(u8, document, "class=\"ss-pdf-layer ss-pdf-annotations\" aria-hidden") == null);
    try testing.expect(std.mem.indexOf(u8, document, "data-pdf-src=\"ss-resource:pdf:") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-media-type=\"application/pdf\"") != null);
    try testing.expect(std.mem.count(u8, document, "data:text/javascript;charset=utf-8;base64,") >= 5);
    try testing.expect(std.mem.indexOf(u8, document, "<script type=\"importmap\">") != null);
    try testing.expect(std.mem.indexOf(u8, document, "\"@ss/pdf/controller\":\"data:text/javascript;charset=utf-8;base64,") != null);
    try testing.expect(std.mem.indexOf(u8, document, "<script type=\"module\">") != null);
    try testing.expect(std.mem.indexOf(u8, document, "globalThis.ssDocument=Object.freeze({prepareForPrint,finishPrint,print:printDocument})") != null);
    try testing.expect(std.mem.indexOf(u8, document, "data-ss-third-party-license=\"pdf.js\"") != null);
    try testing.expect(std.mem.indexOf(u8, document, "Apache License") != null);
    try testing.expect(std.mem.indexOf(u8, document, "pdfjs/") == null);
}

test "HTML renderer separates link targets from clickable rectangle styles" {
    const output = ".test-tmp/render-html/links.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    const pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(testing.allocator, &pages[0], null, .{
        .x = 0,
        .y = 0,
        .width = 320,
        .height = 180,
    }, .{ .r = 1, .g = 1, .b = 1 });
    try pages[0].appendLink(testing.allocator, .uri, "https://example.com/?a=1&b=\"two\"", .{
        .x = 12,
        .y = 24,
        .width = 100,
        .height = 20,
    });
    try pages[0].appendDestination(testing.allocator, "target", .{ .x = 20, .y = 80 });
    try pages[0].appendLink(testing.allocator, .destination, "target", .{
        .x = 12,
        .y = 48,
        .width = 80,
        .height = 20,
    });

    try html.write(testing.allocator, testing.io, &ir, output);
    const document = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(document);
    try testing.expect(std.mem.indexOf(u8, document, "<a class=\"ss-link\" href=\"https://example.com/?a=1&amp;b=&quot;two&quot;\" style=\"left:12.000000pt;top:24.000000pt;width:100.000000pt;height:20.000000pt;z-index:1;\" aria-label=\"Link\"></a>") != null);
    try testing.expect(std.mem.indexOf(u8, document, "<a class=\"ss-link\" href=\"#target\" style=\"left:12.000000pt;top:48.000000pt;width:80.000000pt;height:20.000000pt;z-index:1;\" aria-label=\"Link\"></a>") != null);
}

test "HTML renderer preserves semantic headings zero-based ordered lists and links" {
    const output = ".test-tmp/render-html/semantics.html";
    try prepareOutput(output);
    defer deleteOutput(output);

    var pages = try testing.allocator.alloc(render.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    pages[0].reading_order = try testing.allocator.dupe(render.SemanticId, &.{ 3, 5 });
    var ir = render.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);

    const nodes = try testing.allocator.alloc(render.SemanticNode, 9);
    nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render.SemanticId, &.{2}) };
    nodes[1] = .{ .id = 2, .role = .page, .children = try testing.allocator.dupe(render.SemanticId, &.{ 3, 5 }) };
    nodes[2] = .{ .id = 3, .role = .heading, .heading_level = 2, .children = try testing.allocator.dupe(render.SemanticId, &.{4}) };
    nodes[3] = .{ .id = 4, .role = .text, .text = try testing.allocator.dupe(u8, "Overview") };
    nodes[4] = .{ .id = 5, .role = .list, .list_ordered = true, .list_start = 0, .children = try testing.allocator.dupe(render.SemanticId, &.{6}) };
    nodes[5] = .{ .id = 6, .role = .list_item, .children = try testing.allocator.dupe(render.SemanticId, &.{7}) };
    nodes[6] = .{ .id = 7, .role = .paragraph, .children = try testing.allocator.dupe(render.SemanticId, &.{ 8, 9 }) };
    nodes[7] = .{ .id = 8, .role = .text, .text = try testing.allocator.dupe(u8, "Read ") };
    nodes[8] = .{
        .id = 9,
        .role = .link,
        .text = try testing.allocator.dupe(u8, "the reference"),
        .link_kind = .uri,
        .link_target = try testing.allocator.dupe(u8, "https://example.com/reference"),
    };
    ir.semantics = .{ .root = 1, .nodes = nodes };

    try html.write(testing.allocator, testing.io, &ir, output);
    const document = try std.Io.Dir.cwd().readFileAlloc(testing.io, output, testing.allocator, .unlimited);
    defer testing.allocator.free(document);
    try testing.expect(std.mem.indexOf(u8, document, "<h2 data-ss-semantic-id=\"3\"><span data-ss-semantic-id=\"4\">Overview</span></h2>") != null);
    try testing.expect(std.mem.indexOf(u8, document, "<ol data-ss-semantic-id=\"5\" start=\"0\">") != null);
    try testing.expect(std.mem.indexOf(u8, document, "<a data-ss-semantic-id=\"9\" href=\"https://example.com/reference\">the reference</a>") != null);
}
