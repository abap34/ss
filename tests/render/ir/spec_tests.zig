const std = @import("std");
const allocation_testing = @import("allocation_testing");
const render_ir = @import("render");
const render_support = @import("render_test_support");
const render_resources = @import("render_resources");

const testing = std.testing;

fn sharePageContent(allocator: std.mem.Allocator) !void {
    var page = render_ir.Page{ .page_id = 1, .index = 0, .width = 640, .height = 360 };
    defer page.deinit(allocator);
    try render_support.appendSolidRect(allocator, &page, 2, .{ .x = 10, .y = 20, .width = 30, .height = 40 }, .{ .r = 1, .g = 0, .b = 0 });
    try page.appendLink(allocator, .destination, "section", .{ .x = 10, .y = 20, .width = 30, .height = 40 });
    try page.appendDestination(allocator, "section", .{ .x = 10, .y = 20 });
    const content = try page.takeContent(allocator, allocator);
    var content_owned = true;
    defer if (content_owned) content.release();
    try testing.expectEqual(@as(usize, 0), page.items.items.len);
    try testing.expectEqual(@as(usize, 0), page.links().len);
    var first = try content.materialize(allocator, 1, 0, 640, 360);
    defer first.deinit(allocator);
    var second = try content.materialize(allocator, 1, 0, 640, 360);
    defer second.deinit(allocator);
    content.release();
    content_owned = false;
    first.items.items[0].setSemanticId(7);
    try testing.expectEqual(@as(?render_ir.SemanticId, null), second.items.items[0].header().semantic_id);
    try testing.expect(first.items.items.ptr != second.items.items.ptr);
    try testing.expect(first.links().ptr == second.links().ptr);
    try testing.expectEqualStrings("section", first.links()[0].target);
    try testing.expectEqualStrings("section", second.destinations()[0].name);
    try testing.expectError(error.SharedPageContent, first.appendLink(allocator, .uri, "https://example.com", .{ .x = 0, .y = 0, .width = 1, .height = 1 }));
    try testing.expectError(error.SharedPageContent, render_support.appendSolidRect(allocator, &first, null, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .{ .r = 0, .g = 0, .b = 0 }));
    try testing.expectError(error.SharedPageContent, first.takeContent(allocator, allocator));
}

test "shared page payloads retain immutable annotations and independent headers through allocation failures" {
    try sharePageContent(testing.allocator);
    try allocation_testing.checkAllAllocationFailures(testing.allocator, sharePageContent, .{});
}

fn addDocumentSemantics(ir: *render_ir.Ir) !void {
    const nodes = try testing.allocator.alloc(render_ir.SemanticNode, ir.pages.len + 1);
    const page_ids = try testing.allocator.alloc(render_ir.SemanticId, ir.pages.len);
    for (ir.pages, 0..) |_, index| {
        const id: render_ir.SemanticId = @intCast(index + 2);
        page_ids[index] = id;
        nodes[index + 1] = .{ .id = id, .role = .page };
    }
    nodes[0] = .{ .id = 1, .role = .document, .children = page_ids };
    ir.semantics = .{ .root = 1, .nodes = nodes };
}

test "render IR text links must reference a text item on their page" {
    const pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(testing.allocator, &pages[0], null, .{ .x = 0, .y = 0, .width = 320, .height = 180 }, .{ .r = 1, .g = 1, .b = 1 });
    try pages[0].appendLink(testing.allocator, .uri, "https://example.com", .{ .x = 10, .y = 10, .width = 100, .height = 20 });
    try ir.validate();
    const original = ir.fingerprint();
    const link = &pages[0].content.owned.links.items[0];
    link.text_item = pages[0].items.items[0].header().item_id;
    try testing.expectError(error.InvalidAnnotation, ir.validate());
    try testing.expect(!std.mem.eql(u8, &original, &ir.fingerprint()));
    link.text_item = (@as(u64, 1) << 32) | 100;
    try testing.expectError(error.InvalidAnnotation, ir.validate());
}

test "render IR page owns placed text and references stable resources" {
    var page = render_ir.Page{
        .page_id = 10,
        .index = 2,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render_ir.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var text = [_]u8{ 'i', 't', 'e', 'm' };
    try render_support.appendText(
        testing.allocator,
        testing.io,
        &page,
        &resources,
        &fonts,
        42,
        12,
        34,
        180,
        &text,
        .{ .family = "Sans", .weight = 500, .style = .normal, .stretch = .normal },
        24,
        .{ .r = 0.1, .g = 0.2, .b = 0.3 },
    );
    const resource: render_ir.ResourceId = @splat(1);
    try page.appendSvg(
        testing.allocator,
        42,
        .{ .x = 20, .y = 40, .width = 16, .height = 16 },
        resource,
        .{ .r = 1, .g = 0, .b = 0 },
    );

    text[0] = 'X';

    try testing.expectEqualStrings("item", page.items.items[0].text.layout.source_text);
    try testing.expect(fonts.instances.items.len > 0);
    try testing.expect(fonts.instances.items[0].family.len > 0);
    try testing.expectEqual(resource, page.items.items[1].svg.resource);
    try testing.expectEqual(@as(?u32, 42), page.items.items[0].nodeId());
}

test "shared text layouts survive independent releases" {
    var page = render_ir.Page{
        .page_id = 1,
        .index = 0,
        .width = 320,
        .height = 180,
    };
    defer page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render_ir.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try render_support.appendText(
        testing.allocator,
        testing.io,
        &page,
        &resources,
        &fonts,
        1,
        10,
        40,
        200,
        "shared",
        .{ .family = "Sans", .weight = 400, .style = .normal, .stretch = .normal },
        20,
        .{ .r = 0, .g = 0, .b = 0 },
    );

    var first = try page.items.items[0].text.layout.clone(testing.allocator);
    var first_live = true;
    defer if (first_live) first.deinit(testing.allocator);
    var second = try first.clone(testing.allocator);
    defer second.deinit(testing.allocator);
    try testing.expectEqual(@intFromPtr(first.glyphs.ptr), @intFromPtr(second.glyphs.ptr));

    first.deinit(testing.allocator);
    first_live = false;
    try testing.expectEqualStrings("shared", second.source_text);
}

test "render IR page preserves PDF placement and annotations" {
    var page = render_ir.Page{
        .page_id = 7,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);

    try page.appendPdfPage(
        testing.allocator,
        9,
        .{ .x = 100, .y = 80, .width = 400, .height = 240 },
        @splat(2),
        3,
        .trim,
        true,
    );
    try page.appendDestination(testing.allocator, "section", .{ .x = 100, .y = 80 });
    try page.appendLink(
        testing.allocator,
        .destination,
        "section",
        .{ .x = 100, .y = 80, .width = 120, .height = 24 },
    );

    try testing.expect(page.hasPdfPages());
    const pdf = page.items.items[0].pdf_page;
    try testing.expectEqual(@as(usize, 3), pdf.page_index);
    try testing.expectEqualStrings("section", page.destinations()[0].name);
    try testing.expectEqualStrings("section", page.links()[0].target);
}

test "render IR LaTeX items require LaTeX PDF resources" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    const bytes = try testing.allocator.dupe(u8, "%PDF-test");
    const pdf_pages = try testing.allocator.alloc(render_ir.PdfPageMetadata, 1);
    const box = render_ir.PdfBox{ .left = 0, .bottom = 0, .right = 120, .top = 60 };
    pdf_pages[0] = .{
        .media = box,
        .crop = box,
        .bleed = box,
        .trim = box,
        .art = box,
        .user_unit = 1,
        .rotation = 0,
        .annotation_count = 0,
        .has_unsafe_annotations = false,
    };
    const entries = try testing.allocator.alloc(render_ir.Resource, 1);
    const latex_resource = render_ir.identifyResource(.latex_pdf, bytes);
    entries[0] = .{
        .id = latex_resource,
        .kind = .latex_pdf,
        .name = try testing.allocator.dupe(u8, "latex.pdf"),
        .bytes = bytes,
        .metadata = .{ .latex_pdf = .{
            .pages = pdf_pages,
            .encrypted = false,
            .has_javascript = false,
        } },
    };
    ir.resources = .{ .entries = entries };
    try pages[0].appendLatexPdf(
        testing.allocator,
        7,
        .{ .x = 20, .y = 30, .width = 120, .height = 60 },
        latex_resource,
        0,
        .crop,
    );

    try ir.validate();

    const metadata = switch (entries[0].metadata) {
        .latex_pdf => |value| value,
        else => unreachable,
    };
    const ordinary_pdf_resource = render_ir.identifyResource(.pdf, bytes);
    try testing.expect(!std.mem.eql(u8, &latex_resource, &ordinary_pdf_resource));
    entries[0].id = ordinary_pdf_resource;
    entries[0].kind = .pdf;
    entries[0].metadata = .{ .pdf = metadata };
    pages[0].items.items[0].latex.resource = ordinary_pdf_resource;
    try testing.expectError(error.InvalidResource, ir.validate());
}

fn expectRectApprox(expected: render_ir.Rect, actual: render_ir.Rect) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 1e-9);
    try testing.expectApproxEqAbs(expected.y, actual.y, 1e-9);
    try testing.expectApproxEqAbs(expected.width, actual.width, 1e-9);
    try testing.expectApproxEqAbs(expected.height, actual.height, 1e-9);
}

test "stroke ink bounds follow the line normal without extending butt caps" {
    var page = render_ir.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);

    const black = render_ir.StrokePaint{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 10 };
    const ends = [_][2]render_ir.Point{
        .{ .{ .x = 10, .y = 20 }, .{ .x = 40, .y = 20 } },
        .{ .{ .x = 10, .y = 20 }, .{ .x = 10, .y = 60 } },
        .{ .{ .x = 10, .y = 20 }, .{ .x = 40, .y = 60 } },
    };
    for (ends) |end| {
        const commands = render_ir.path.segment(end[0], end[1]);
        try page.appendVectorPath(testing.allocator, null, &commands, .{}, black);
    }

    try testing.expectEqual(render_ir.Rect{ .x = 10, .y = 15, .width = 30, .height = 10 }, page.items.items[0].header().ink_bounds);
    try testing.expectEqual(render_ir.Rect{ .x = 5, .y = 20, .width = 10, .height = 40 }, page.items.items[1].header().ink_bounds);
    try expectRectApprox(.{ .x = 6, .y = 17, .width = 38, .height = 46 }, page.items.items[2].header().ink_bounds);
    try testing.expectEqual(render_ir.Rect{ .x = 10, .y = 20, .width = 30, .height = 40 }, page.items.items[2].header().bounds);
}

test "vector path ink bounds cover the stroke's joins and caps" {
    const black = render_ir.StrokePaint{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 4 };
    const triangle = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = 100, .y = 100 } },
        .{ .line_to = .{ .x = 140, .y = 100 } },
        .{ .line_to = .{ .x = 140, .y = 140 } },
        .{ .close = {} },
    };
    // The 45 degree corners miter 2 / sin(22.5 degrees) from their vertex,
    // within a limit of 4 but beyond one of 2.
    const miter_reach: f64 = 2.0 / @sin(std.math.pi / 8.0);
    const miter_offset = miter_reach * @cos(std.math.pi / 8.0) - 2;
    var mitered = black;
    mitered.miter_limit = 4;
    try expectRectApprox(
        .{ .x = 100 - 2 - miter_offset, .y = 98, .width = 42 + 2 + miter_offset, .height = 42 + 2 + miter_offset },
        render_ir.path.inkBounds(&triangle, mitered.outline()).?,
    );
    var beveled = black;
    beveled.miter_limit = 2;
    const bevel_inset = 2 * @sqrt(0.5);
    try expectRectApprox(
        .{ .x = 100 - bevel_inset, .y = 98, .width = 42 + bevel_inset, .height = 42 + bevel_inset },
        render_ir.path.inkBounds(&triangle, beveled.outline()).?,
    );
    var rounded = black;
    rounded.join = .round;
    try testing.expectEqual(render_ir.Rect{ .x = 98, .y = 98, .width = 44, .height = 44 }, render_ir.path.inkBounds(&triangle, rounded.outline()).?);

    // A closed path has no caps; an open one has them at both ends.
    var squared = rounded;
    squared.cap = .square;
    try testing.expectEqual(render_ir.Rect{ .x = 98, .y = 98, .width = 44, .height = 44 }, render_ir.path.inkBounds(&triangle, squared.outline()).?);
    const segment = render_ir.path.segment(.{ .x = 10, .y = 20 }, .{ .x = 40, .y = 20 });
    try testing.expectEqual(render_ir.Rect{ .x = 8, .y = 18, .width = 34, .height = 4 }, render_ir.path.inkBounds(&segment, squared.outline()).?);
    var round_capped = black;
    round_capped.cap = .round;
    const diagonal = render_ir.path.segment(.{ .x = 10, .y = 20 }, .{ .x = 40, .y = 60 });
    try testing.expectEqual(render_ir.Rect{ .x = 8, .y = 18, .width = 34, .height = 44 }, render_ir.path.inkBounds(&diagonal, round_capped.outline()).?);
}

test "vector path ink bounds cover curves, dashes and rectangles" {
    const black = render_ir.StrokePaint{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 4 };
    const arch = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = 0, .y = 0 } },
        .{ .cubic_to = .{ .control1 = .{ .x = 0, .y = -40 }, .control2 = .{ .x = 40, .y = -40 }, .end = .{ .x = 40, .y = 0 } } },
    };
    // The curve peaks at three quarters of its control height; its stroke
    // is bounded by the curve's bounds grown by half the width.
    try expectRectApprox(.{ .x = 0, .y = -30, .width = 40, .height = 30 }, render_ir.path.bounds(&arch).?);
    try expectRectApprox(.{ .x = -2, .y = -32, .width = 44, .height = 34 }, render_ir.path.inkBounds(&arch, black.outline()).?);

    // A dash may end anywhere along the curve, and a square dash cap
    // reaches its corner half a width diagonally from there.
    var dashed = black;
    dashed.cap = .square;
    dashed.dash = &.{ 6, 3 };
    const reach = 2 * std.math.sqrt2;
    try expectRectApprox(
        .{ .x = -reach, .y = -30 - reach, .width = 40 + 2 * reach, .height = 30 + 2 * reach },
        render_ir.path.inkBounds(&arch, dashed.outline()).?,
    );

    // A stroked rectangle reaches half the stroke width beyond its sides,
    // whatever its corners.
    var storage: [10]render_ir.PathCommand = undefined;
    const box = render_ir.Rect{ .x = 20, .y = 30, .width = 100, .height = 50 };
    for ([_]f64{ 0, 8 }) |radius| {
        const commands = render_ir.path.roundedRect(&storage, box, radius);
        try testing.expectEqual(box, render_ir.path.bounds(commands).?);
        for ([_]render_ir.LineJoin{ .miter, .round, .bevel }) |join| {
            var stroke = black;
            stroke.join = join;
            try expectRectApprox(.{ .x = 18, .y = 28, .width = 104, .height = 54 }, render_ir.path.inkBounds(commands, stroke.outline()).?);
        }
        try testing.expectEqual(box, render_ir.path.inkBounds(commands, null).?);
    }
    try testing.expectEqual(@as(usize, 5), render_ir.path.roundedRect(&storage, box, 0).len);
    try testing.expectEqual(@as(usize, 10), render_ir.path.roundedRect(&storage, box, 60).len);
}

test "render IR validates stroke opacity" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    const line = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = 10, .y = 20 } },
        .{ .line_to = .{ .x = 110, .y = 20 } },
    };
    try pages[0].appendVectorPath(testing.allocator, 7, &line, .{}, .{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 2, .opacity = 0.4 });
    try ir.validate();
    const stroke = &pages[0].items.items[0].vector_path.stroke.?;
    stroke.opacity = 1.5;
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    stroke.opacity = std.math.nan(f64);
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
}

test "render IR validation accepts deterministic page and item order" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 1280, .height = 720 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        null,
        .{ .x = 0, .y = 0, .width = 1280, .height = 720 },
        .{ .r = 1, .g = 1, .b = 1 },
    );

    try ir.validate();
    try testing.expectEqual(@as(render_ir.ItemId, 1 << 32), pages[0].items.items[0].header().item_id);
}

test "semantic tree lookup uses canonical node ids" {
    const nodes = [_]render_ir.SemanticNode{
        .{ .id = 1, .role = .document },
        .{ .id = 2, .role = .page },
        .{ .id = 3, .role = .text },
    };
    const tree = render_ir.SemanticTree{ .root = 1, .nodes = @constCast(&nodes) };

    try testing.expectEqual(@as(render_ir.SemanticId, 1), tree.find(1).?.id);
    try testing.expectEqual(@as(render_ir.SemanticId, 3), tree.find(3).?.id);
    try testing.expect(tree.find(0) == null);
    try testing.expect(tree.find(4) == null);
}

test "resource graph lookup covers sorted boundaries and misses" {
    const first_id: render_ir.ResourceId = @splat(0x10);
    const middle_id: render_ir.ResourceId = @splat(0x20);
    const last_id: render_ir.ResourceId = @splat(0x30);
    const missing_id: render_ir.ResourceId = @splat(0x28);
    var entries = [_]render_ir.Resource{
        .{ .id = first_id, .kind = .raster, .name = undefined, .bytes = undefined, .metadata = undefined },
        .{ .id = middle_id, .kind = .raster, .name = undefined, .bytes = undefined, .metadata = undefined },
        .{ .id = last_id, .kind = .raster, .name = undefined, .bytes = undefined, .metadata = undefined },
    };
    const graph = render_ir.ResourceGraph{ .entries = &entries };

    try testing.expectEqualSlices(u8, &first_id, &graph.find(first_id).?.id);
    try testing.expectEqualSlices(u8, &middle_id, &graph.find(middle_id).?.id);
    try testing.expectEqualSlices(u8, &last_id, &graph.find(last_id).?.id);
    try testing.expect(graph.find(missing_id) == null);
}

test "render IR validation rejects non-finite geometry and unstable ordering" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 1280, .height = 720 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        null,
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .{ .r = 1, .g = 1, .b = 1 },
    );

    pages[0].items.items[0].vector_path.header.paint_index = 2;
    try testing.expectError(error.InvalidPaintIndex, ir.validate());
    pages[0].items.items[0].vector_path.header.paint_index = 0;
    @constCast(pages[0].items.items[0].vector_path.commands)[1].line_to.x = std.math.nan(f64);
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
}

test "render IR validation rejects invalid colors and page names" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        null,
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .{ .r = 1, .g = 1, .b = 1 },
    );

    try ir.validate();
    pages[0].items.items[0].vector_path.fill.base.solid.r = 1.01;
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    pages[0].items.items[0].vector_path.fill.base.solid.r = 1;
    pages[0].name = try testing.allocator.dupe(u8, &.{0xff});
    try testing.expectError(error.InvalidPageName, ir.validate());
}

test "render IR validates vector paths, gradients, patterns, and strokes" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    const commands = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = 10, .y = 20 } },
        .{ .cubic_to = .{
            .control1 = .{ .x = 40, .y = 0 },
            .control2 = .{ .x = 80, .y = 80 },
            .end = .{ .x = 110, .y = 20 },
        } },
        .{ .line_to = .{ .x = 110, .y = 100 } },
        .{ .close = {} },
    };
    const stops = [_]render_ir.GradientStop{
        .{ .offset = 0, .color = .{ .r = 1, .g = 0, .b = 0 } },
        .{ .offset = 1, .color = .{ .r = 0, .g = 0, .b = 1 } },
    };
    const pattern_commands = [_]render_ir.PathCommand{
        .{ .move_to = .{ .x = 0, .y = 0 } },
        .{ .line_to = .{ .x = 8, .y = 8 } },
    };
    const dash = [_]f64{ 6, 3 };
    try pages[0].appendVectorPath(
        testing.allocator,
        7,
        &commands,
        .{
            .base = .{ .linear = .{
                .start = .{ .x = 10, .y = 20 },
                .end = .{ .x = 110, .y = 100 },
                .stops = &stops,
            } },
            .overlay = .{
                .commands = &pattern_commands,
                .cell_width = 8,
                .cell_height = 8,
                .stroke = .{ .color = .{ .r = 0.25, .g = 0.25, .b = 0.25 }, .width = 1 },
            },
        },
        .{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 2, .cap = .round, .join = .round, .dash = &dash },
    );

    try ir.validate();
    const path = &pages[0].items.items[0].vector_path;
    try testing.expect(path.header.bounds.width > 0);
    try testing.expect(path.header.bounds.height > 0);

    const owned_pattern_commands = @constCast(path.fill.overlay.?.commands);
    owned_pattern_commands[0] = .{ .line_to = .{ .x = 0, .y = 0 } };
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    owned_pattern_commands[0] = .{ .move_to = .{ .x = 0, .y = 0 } };
    const owned_stops = @constCast(path.fill.base.linear.stops);
    owned_stops[0].offset = 0.75;
    owned_stops[1].offset = 0.25;
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
}

test "render IR validation rejects non-basename resource names" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    const bytes = try testing.allocator.dupe(u8, &.{0});
    const entries = try testing.allocator.alloc(render_ir.Resource, 1);
    entries[0] = .{
        .id = render_ir.identifyResource(.raster, bytes),
        .kind = .raster,
        .name = try testing.allocator.dupe(u8, "asset.png"),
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
    ir.resources = .{ .entries = entries };

    try ir.validate();
    testing.allocator.free(entries[0].name);
    entries[0].name = try testing.allocator.dupe(u8, "../asset.png");
    try testing.expectError(error.InvalidResource, ir.validate());
}

test "render IR fingerprints page source and visual effect metadata" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{
        .page_id = 1,
        .index = 0,
        .name = try testing.allocator.dupe(u8, "Overview"),
        .width = 320,
        .height = 180,
    };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .{ .r = 1, .g = 1, .b = 1 },
    );
    const header = &pages[0].items.items[0].vector_path.header;
    header.source = .{ .module_id = 2, .start = 10, .end = 20 };
    header.transform.x0 = 4;
    header.clip = .{ .rect = .{ .x = 12, .y = 22, .width = 20, .height = 30 } };
    header.opacity = 0.75;
    header.blend_mode = .multiply;
    try ir.validate();

    const original = ir.fingerprint();
    const original_display = ir.displayFingerprint();
    const original_page = render_ir.pageFingerprint(&pages[0]);
    header.source.?.end += 1;
    try testing.expect(!std.mem.eql(u8, &original, &ir.fingerprint()));
    try testing.expectEqualSlices(u8, &original_display, &ir.displayFingerprint());
    try testing.expectEqualSlices(u8, &original_page, &render_ir.pageFingerprint(&pages[0]));
    header.source.?.end -= 1;
    pages[0].name[0] = 'o';
    try testing.expect(!std.mem.eql(u8, &original, &ir.fingerprint()));
    try testing.expect(!std.mem.eql(u8, &original_display, &ir.displayFingerprint()));
    try testing.expectEqualSlices(u8, &original_page, &render_ir.pageFingerprint(&pages[0]));

    header.opacity = 0.5;
    try testing.expect(!std.mem.eql(u8, &original_page, &render_ir.pageFingerprint(&pages[0])));
}

/// SHA-256 over the same encoding as the fingerprint hasher, without its
/// write buffer.
const UnbufferedHash = struct {
    state: std.crypto.hash.sha2.Sha256,

    pub fn init(domain: []const u8) UnbufferedHash {
        var result = UnbufferedHash{ .state = std.crypto.hash.sha2.Sha256.init(.{}) };
        result.bytes(domain);
        return result;
    }

    pub fn final(self: *UnbufferedHash) render_ir.Fingerprint {
        var digest: render_ir.Fingerprint = undefined;
        self.state.final(&digest);
        return digest;
    }

    pub fn bytes(self: *UnbufferedHash, value: []const u8) void {
        self.integer(value.len);
        self.state.update(value);
    }

    pub fn boolean(self: *UnbufferedHash, value: bool) void {
        self.state.update(if (value) &.{1} else &.{0});
    }

    pub fn integer(self: *UnbufferedHash, value: anytype) void {
        var buffer: [8]u8 = undefined;
        std.mem.writeInt(u64, &buffer, @intCast(value), .little);
        self.state.update(&buffer);
    }

    pub fn float(self: *UnbufferedHash, value: anytype) void {
        const wide: f64 = @floatCast(value);
        self.integer(@as(u64, @bitCast(wide)));
    }

    pub fn tag(self: *UnbufferedHash, value: anytype) void {
        self.bytes(@tagName(value));
    }
};

test "render IR buffered page fingerprints match the unbuffered reference" {
    var page = render_ir.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);

    for (0..512) |index| {
        const offset: f64 = @floatFromInt(index);
        try render_support.appendSolidRect(
            testing.allocator,
            &page,
            @intCast(index + 1),
            .{ .x = offset, .y = offset / 2, .width = 20, .height = 10 },
            .{ .r = 0.25, .g = 0.5, .b = 0.75 },
        );
    }
    try page.appendDestination(testing.allocator, "section", .{ .x = 100, .y = 80 });
    try page.appendLink(
        testing.allocator,
        .destination,
        "section",
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
    );

    const buffered = render_ir.pageFingerprint(&page);
    const reference = render_ir.pageFingerprintWith(UnbufferedHash, &page, true);
    try testing.expectEqualSlices(u8, &reference, &buffered);
    const content_buffered = render_ir.pageContentFingerprint(&page);
    const content_reference = render_ir.pageFingerprintWith(UnbufferedHash, &page, false);
    try testing.expectEqualSlices(u8, &content_reference, &content_buffered);

    page.content.owned.destinations.items[0].point.x += 1;
    try testing.expect(!std.mem.eql(u8, &buffered, &render_ir.pageFingerprint(&page)));
    try testing.expectEqualSlices(u8, &content_buffered, &render_ir.pageContentFingerprint(&page));
}

test "render IR validation rejects invalid source and clip ranges" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .{ .r = 1, .g = 1, .b = 1 },
    );
    const header = &pages[0].items.items[0].vector_path.header;
    header.source = .{ .module_id = 2, .start = 20, .end = 10 };
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    header.source.?.end = 20;
    header.clip = .{ .rect = .{ .x = 0, .y = 0, .width = -1, .height = 10 } };
    try testing.expectError(error.InvalidBounds, ir.validate());
}

test "render IR validates resolved fonts and bidirectional text partitions" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 1280, .height = 720 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render_ir.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try render_support.appendText(
        testing.allocator,
        testing.io,
        &pages[0],
        &resources,
        &fonts,
        42,
        20,
        80,
        500,
        "office 😀 العربية",
        .{ .family = "Sans", .weight = 400, .style = .normal, .stretch = .normal },
        24,
        .{ .r = 0, .g = 0, .b = 0 },
    );
    const catalogs = try render_support.takeCatalogs(testing.allocator, &resources, &fonts);
    ir.resources = catalogs.resources;
    ir.fonts = catalogs.fonts;

    try ir.validate();
    const layout = pages[0].items.items[0].text.layout;
    try testing.expect(layout.runs.len >= 2);
    try testing.expect(layout.clusters.len > 0);
    var found_right_to_left = false;
    for (layout.runs) |run| {
        try testing.expect(ir.fonts.find(run.font_instance) != null);
        if (run.direction == .right_to_left) found_right_to_left = true;
    }
    for (layout.clusters) |cluster| {
        try testing.expect(cluster.logical_bounds.isValid());
        try testing.expect(cluster.ink_bounds.isValid());
        try testing.expect(cluster.source.start < cluster.source.end);
        try testing.expect(cluster.glyph_range.start < cluster.glyph_range.end);
    }
    try testing.expect(found_right_to_left);

    const line_run_start = layout.lines[0].run_range.start;
    layout.lines[0].run_range.start += 1;
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    layout.lines[0].run_range.start = line_run_start;

    const run_cluster_start = layout.runs[0].cluster_range.start;
    layout.runs[0].cluster_range.start += 1;
    try testing.expectError(error.InvalidItemGeometry, ir.validate());
    layout.runs[0].cluster_range.start = run_cluster_start;

    for (layout.runs) |run| {
        const clusters = layout.clusters[run.cluster_range.start..run.cluster_range.end];
        if (clusters.len < 2) continue;
        const saved_source = clusters[1].source;
        clusters[1].source = clusters[0].source;
        try testing.expectError(error.InvalidItemGeometry, ir.validate());
        clusters[1].source = saved_source;
        const saved_glyphs = clusters[1].glyph_range;
        clusters[1].glyph_range = clusters[0].glyph_range;
        try testing.expectError(error.InvalidItemGeometry, ir.validate());
        clusters[1].glyph_range = saved_glyphs;
    }
    try ir.validate();
}

test "render IR preserves source coverage for long paragraphs and complex scripts" {
    for ([_][]const u8{
        std.mem.asBytes(&@as([4096]["a b c ".len]u8, @splat("a b c ".*))),
        "e\u{301} a\u{308} \u{304b}\u{3099} office",
        "\u{627}\u{644}\u{639}\u{631}\u{628}\u{64a}\u{629} 123 \u{5e9}\u{5dc}\u{5d5}\u{5dd}",
        "\u{915}\u{94d}\u{937}\u{93f} \u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}",
    }) |source_text| {
        const pages = try testing.allocator.alloc(render_ir.Page, 1);
        pages[0] = .{ .page_id = 1, .index = 0, .width = 1280, .height = 720 };
        var ir = render_ir.Ir{ .pages = pages };
        defer ir.deinit(testing.allocator);
        try addDocumentSemantics(&ir);
        var resources = render_resources.Builder{};
        defer resources.deinit(testing.allocator);
        var fonts = render_ir.FontBuilder{};
        defer fonts.deinit(testing.allocator);
        try render_support.appendText(testing.allocator, testing.io, &pages[0], &resources, &fonts, 1, 0, 30, 1000000, source_text, .{ .family = "Sans", .weight = 400, .style = .normal, .stretch = .normal }, 24, .{ .r = 0, .g = 0, .b = 0 });
        const catalogs = try render_support.takeCatalogs(testing.allocator, &resources, &fonts);
        ir.resources = catalogs.resources;
        ir.fonts = catalogs.fonts;
        try ir.validate();
        const layout = pages[0].items.items[0].text.layout;
        try testing.expectEqualStrings(source_text, layout.source_text);
        var bytes: usize = 0;
        for (layout.clusters) |cluster| bytes += cluster.source.end - cluster.source.start;
        try testing.expectEqual(source_text.len, bytes);
    }
}

test "font instances use content-derived identities and deterministic catalog order" {
    var builder = render_ir.FontBuilder{};
    defer builder.deinit(testing.allocator);
    const resource: render_ir.ResourceId = @splat(7);
    const first = try builder.add(testing.allocator, testing.io, .{
        .resource = resource,
        .face_index = 1,
        .family = "Example Sans",
        .postscript_name = "ExampleSans-Regular",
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
    const second = try builder.add(testing.allocator, testing.io, .{
        .resource = resource,
        .face_index = 0,
        .family = "Example Sans",
        .postscript_name = "ExampleSans-Regular",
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
    const duplicate = try builder.add(testing.allocator, testing.io, .{
        .resource = resource,
        .face_index = 1,
        .family = "Example Sans",
        .postscript_name = "ExampleSans-Regular",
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
    const different_metrics = try builder.add(testing.allocator, testing.io, .{
        .resource = resource,
        .face_index = 1,
        .family = "Example Sans",
        .postscript_name = "ExampleSans-Regular",
        .weight = 400,
        .style = .normal,
        .stretch = .normal,
        .ascent_ratio = 0.8,
        .descent_ratio = 0.2,
        .line_gap_ratio = 0,
        .underline_position_ratio = -0.12,
        .underline_thickness_ratio = 0.05,
        .strikethrough_position_ratio = 0.3,
        .strikethrough_thickness_ratio = 0.05,
    });
    try testing.expectEqual(first, duplicate);
    try testing.expect(!std.mem.eql(u8, &first, &second));
    try testing.expect(!std.mem.eql(u8, &first, &different_metrics));

    var catalog = try builder.take(testing.allocator);
    defer catalog.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), catalog.instances.len);
    for (catalog.instances[1..], catalog.instances[0 .. catalog.instances.len - 1]) |current, previous| {
        try testing.expect(std.mem.order(u8, &previous.id, &current.id) == .lt);
    }
}

test "semantic validation rejects unsafe link targets" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    pages[0].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{3});
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    const nodes = try testing.allocator.alloc(render_ir.SemanticNode, 3);
    nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{2}) };
    nodes[1] = .{ .id = 2, .role = .page, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{3}) };
    nodes[2] = .{
        .id = 3,
        .role = .link,
        .text = try testing.allocator.dupe(u8, "unsafe"),
        .link_kind = .uri,
        .link_target = try testing.allocator.dupe(u8, "javascript:alert(1)"),
    };
    ir.semantics = .{ .root = 1, .nodes = nodes };
    try testing.expectError(error.InvalidSemantics, ir.validate());
}

test "semantic validation rejects multiple parents and disconnected cycles" {
    {
        var pages = try testing.allocator.alloc(render_ir.Page, 1);
        pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
        pages[0].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{ 3, 4 });
        var ir = render_ir.Ir{ .pages = pages };
        defer ir.deinit(testing.allocator);
        const nodes = try testing.allocator.alloc(render_ir.SemanticNode, 4);
        nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{2}) };
        nodes[1] = .{ .id = 2, .role = .page, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{ 3, 4 }) };
        nodes[2] = .{ .id = 3, .role = .group, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{4}) };
        nodes[3] = .{ .id = 4, .role = .group };
        ir.semantics = .{ .root = 1, .nodes = nodes };
        try testing.expectError(error.InvalidSemantics, ir.validate());
    }
    {
        var pages = try testing.allocator.alloc(render_ir.Page, 1);
        pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
        var ir = render_ir.Ir{ .pages = pages };
        defer ir.deinit(testing.allocator);
        const nodes = try testing.allocator.alloc(render_ir.SemanticNode, 4);
        nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{2}) };
        nodes[1] = .{ .id = 2, .role = .page };
        nodes[2] = .{ .id = 3, .role = .group, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{4}) };
        nodes[3] = .{ .id = 4, .role = .group, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{3}) };
        ir.semantics = .{ .root = 1, .nodes = nodes };
        try testing.expectError(error.SemanticCycle, ir.validate());
    }
}

test "semantic validation requires a one-to-one item claim" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        1,
        .{ .x = 10, .y = 10, .width = 20, .height = 20 },
        .{ .r = 0, .g = 0, .b = 0 },
    );
    pages[0].items.items[0].setSemanticId(3);
    pages[0].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{3});
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    const nodes = try testing.allocator.alloc(render_ir.SemanticNode, 3);
    nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{2}) };
    nodes[1] = .{ .id = 2, .role = .page, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{3}) };
    nodes[2] = .{ .id = 3, .role = .paragraph };
    ir.semantics = .{ .root = 1, .nodes = nodes };
    try testing.expectError(error.InvalidSemantics, ir.validate());

    const item_id = pages[0].items.items[0].header().item_id;
    nodes[2].items = try testing.allocator.dupe(render_ir.ItemId, &.{item_id});
    try ir.validate();
    const duplicate_items = try testing.allocator.dupe(render_ir.ItemId, &.{ item_id, item_id });
    testing.allocator.free(nodes[2].items);
    nodes[2].items = duplicate_items;
    try testing.expectError(error.InvalidSemantics, ir.validate());
}

test "semantic validation rejects item claims from another page" {
    var pages = try testing.allocator.alloc(render_ir.Page, 2);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    pages[1] = .{ .page_id = 2, .index = 1, .width = 320, .height = 180 };
    try render_support.appendSolidRect(
        testing.allocator,
        &pages[0],
        1,
        .{ .x = 10, .y = 10, .width = 20, .height = 20 },
        .{ .r = 0, .g = 0, .b = 0 },
    );
    pages[0].items.items[0].setSemanticId(5);
    pages[0].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{4});
    pages[1].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{5});
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    const item_id = pages[0].items.items[0].header().item_id;
    const nodes = try testing.allocator.alloc(render_ir.SemanticNode, 5);
    nodes[0] = .{ .id = 1, .role = .document, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{ 2, 3 }) };
    nodes[1] = .{ .id = 2, .role = .page, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{4}) };
    nodes[2] = .{ .id = 3, .role = .page, .children = try testing.allocator.dupe(render_ir.SemanticId, &.{5}) };
    nodes[3] = .{ .id = 4, .role = .paragraph };
    nodes[4] = .{
        .id = 5,
        .role = .paragraph,
        .items = try testing.allocator.dupe(render_ir.ItemId, &.{item_id}),
    };
    ir.semantics = .{ .root = 1, .nodes = nodes };
    try testing.expectError(error.InvalidSemantics, ir.validate());
}

test "semantic validation accepts a deep iterative tree" {
    const node_count = 4096;
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    pages[0].reading_order = try testing.allocator.dupe(render_ir.SemanticId, &.{3});
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    const nodes = try testing.allocator.alloc(render_ir.SemanticNode, node_count);
    for (nodes, 0..) |*node, index| node.* = .{ .id = @intCast(index + 1), .role = .group };
    nodes[0].role = .document;
    nodes[0].children = try testing.allocator.dupe(render_ir.SemanticId, &.{2});
    nodes[1].role = .page;
    nodes[1].children = try testing.allocator.dupe(render_ir.SemanticId, &.{3});
    for (nodes[2 .. node_count - 1], 3..) |*node, child_id| {
        node.children = try testing.allocator.dupe(render_ir.SemanticId, &.{child_id + 1});
    }
    ir.semantics = .{ .root = 1, .nodes = nodes };
    try ir.validate();
}

test "annotation validation rejects unsafe URI targets" {
    var pages = try testing.allocator.alloc(render_ir.Page, 1);
    pages[0] = .{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    var ir = render_ir.Ir{ .pages = pages };
    defer ir.deinit(testing.allocator);
    try addDocumentSemantics(&ir);
    try pages[0].appendLink(testing.allocator, .uri, "javascript:alert(1)", .{ .x = 0, .y = 0, .width = 10, .height = 10 });
    try testing.expectError(error.InvalidAnnotation, ir.validate());
}
