const document_testing = @import("document_testing");
const LayoutFixture = @import("layout_testing").Fixture;
const std = @import("std");
const allocation_testing = @import("allocation_testing");
const ast = @import("ast");
const core = @import("core");
const c = @import("pdf_ffi").c;
const native_text = @import("pdf_ffi").text;
const render = @import("render");
const render_compile = @import("render_compile");
const render_emitter = @import("render_emitter");
const render_resources = @import("render_resources");
const render_text = @import("render_text");

const testing = std.testing;
const test_cache_dir = ".test-tmp/render/compile/cache";

fn textBaseline(text: *const render.Text) f64 {
    return text.y + text.layout.firstBaseline();
}

fn appendSolidRect(page: *render.Page, allocator: std.mem.Allocator, node_id: ?core.NodeId, rect: render.Rect, color: core.render_paint.Color) !void {
    var storage: [10]render.PathCommand = undefined;
    try page.appendVectorPath(allocator, node_id, render.path.roundedRect(&storage, rect, 0), .{ .base = .{ .solid = color } }, null);
}

/// A vector path that fills a square-cornered rectangle with an opaque
/// solid color and has no stroke, such as a text background.
const SolidRect = struct {
    rect: render.Rect,
    color: core.render_paint.Color,
};

fn solidRect(item: render.Item) ?SolidRect {
    const path = switch (item) {
        .vector_path => |value| value,
        else => return null,
    };
    if (path.stroke != null or path.fill.overlay != null or path.fill.opacity != 1 or path.commands.len != 5) return null;
    return switch (path.fill.base) {
        .solid => |color| .{ .rect = path.header.bounds, .color = color },
        else => null,
    };
}

/// A stroked straight segment, the path of a rule or text decoration.
const StrokedSegment = struct {
    header: render.ItemHeader,
    start: render.Point,
    end: render.Point,
    stroke: render.StrokePaint,
};

fn strokedSegment(item: render.Item) ?StrokedSegment {
    const path = switch (item) {
        .vector_path => |value| value,
        else => return null,
    };
    if (path.commands.len != 2 or path.fill.base != .none or path.fill.overlay != null) return null;
    const start = switch (path.commands[0]) {
        .move_to => |point| point,
        else => return null,
    };
    const end = switch (path.commands[1]) {
        .line_to => |point| point,
        else => return null,
    };
    return .{ .header = path.header, .start = start, .end = end, .stroke = path.stroke orelse return null };
}

/// The corner radius of a rounded rectangle path.
fn cornerRadius(path: render.VectorPath) f64 {
    return switch (path.commands[0]) {
        .move_to => |point| point.x - path.header.bounds.x,
        else => 0,
    };
}

test "speaker notes refresh independently of cached page drawing" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page_id = try state.addPage("speaker-notes");
    const object_id = try document_testing.native(&state, page_id, "body", .text, "Slide content");
    (try fixture.frame(object_id)).* = .{ .x = 48, .y = 300, .width = 300, .height = 60 };
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    for ([_][]const u8{ "First note", "Changed note\nSecond line", "" }) |notes| {
        try document_testing.setField(&state, page_id, "speaker_notes", .{ .string = notes });
        var prepared = try core.prepared.prepare(testing.allocator, &state);
        defer prepared.deinit(testing.allocator);
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .page_cache = &cache });
        defer ir.deinit(testing.allocator);
        try testing.expectEqualStrings(notes, ir.pages[0].notes);
    }
    try testing.expectEqual(@as(usize, 1), cache.entries.count());
}

test "final-width measurements retain ink origins and baselines through the file cache" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("measurement-geometry");
    const object_id = try document_testing.native(&state, page_id, "italic", .text, "j");
    const object = state.getNode(object_id).?;
    (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 684, .width = 47.995, .height = 36 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const text = &prepared.pages[0].objects[0].render.content.text;
    text.typography.font.family = "DejaVu Serif";
    text.typography.font.style = .italic;
    text.typography.font_size = 24;
    text.typography.line_height = 36;
    const font_environment = try render_compile.acquireFontEnvironment();

    const measured = blk: {
        var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
        defer scope.deinit();
        scope.measurements.persistent.clearRetainingCapacity();
        const provider = scope.provider();
        break :blk (try provider.measure(provider.context, try state_layout.work(), object, (try state_layout.frame(object_id)).*.width, .width_constrained)).?;
    };
    try testing.expect(measured.ink_bounds.?.x < 0);
    try testing.expectEqual(@as(f32, 36), measured.logicalBounds().height);
    try testing.expect(measured.first_baseline.? > 0);
    try testing.expectEqual((try state_layout.frame(object_id)).*.width, measured.measured_width.?);

    var warm_scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer warm_scope.deinit();
    const persisted = warm_scope.measurements.persistent.get(measured.cache_key.?) orelse return error.MissingPersistedMeasurement;
    try testing.expectEqualDeep(measured, persisted);
    const provider = warm_scope.provider();
    const warm = (try provider.measure(provider.context, try state_layout.work(), object, (try state_layout.frame(object_id)).*.width, .width_constrained)).?;
    try testing.expectEqualDeep(measured, warm);

    var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1 });
    defer ir.deinit(testing.allocator);
    var ink: ?render.Rect = null;
    var first_baseline: ?f64 = null;
    for (ir.pages[0].items.items) |item| {
        if (item.header().node_id != object_id) continue;
        const bounds = item.header().ink_bounds;
        if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |current| current.unioned(bounds) else bounds;
        if (item == .text and first_baseline == null) first_baseline = textBaseline(&item.text);
    }
    const expected = measured.ink_bounds.?;
    try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);
    try testing.expectApproxEqAbs(@as(f64, measured.first_baseline.?), first_baseline.?, 0.001);
}

test "code measurement includes empty logical lines and keeps its ink offset" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("code-geometry");
    const object_id = try document_testing.native(&state, page_id, "code", .code, "j\n\nj");
    const object = state.getNode(object_id).?;
    (try state_layout.frame(object_id)).* = .{ .width = 240, .height = 108 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const text = &prepared.pages[0].objects[0].render.content.code.style;
    text.font.family = "DejaVu Serif";
    text.font.style = .italic;
    text.font_size = 24;
    text.line_height = 36;
    const font_environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    const provider = scope.provider();
    const measured = (try provider.measure(provider.context, try state_layout.work(), object, (try state_layout.frame(object_id)).*.width, .width_constrained)).?;
    try testing.expectEqual(@as(f32, 108), measured.height);
    try testing.expect(measured.ink_bounds.?.x < 0);
    try testing.expect(measured.ink_bounds.?.y > 0);
    try testing.expect(measured.first_baseline.? > 0 and measured.first_baseline.? < 36);
}

test "natural measurement includes tables beside ordinary paragraphs" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("mixed-block-geometry");
    const object_id = try document_testing.native(&state, page_id, "mixed blocks", .text, "Introduction\n\n| column | value |\n| --- | --- |\n| first | second |");
    try document_testing.setPath(&state, object_id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    const object = state.getNode(object_id).?;
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    try testing.expect(prepared.pages[0].objects[0].markdownDocument() != null);
    const font_environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    const provider = scope.provider();
    const measured = (try provider.measure(provider.context, try state_layout.work(), object, 620, .natural)).?;
    try testing.expectApproxEqAbs(@as(f32, 620), measured.width, 0.01);
}

const MarkdownGeometry = struct {
    measurement: core.LayoutMeasurement,
    baselines: [32]f64 = @splat(0),
    baseline_count: usize = 0,
};

fn markdownGeometry(content: []const u8, family: []const u8, width: f32) !MarkdownGeometry {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("block-geometry");
    const object_id = try document_testing.native(&state, page_id, "blocks", .text, content);
    try document_testing.setPath(&state, object_id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    const object = state.getNode(object_id).?;
    (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 0, .width = width, .height = 720 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const paint = &prepared.pages[0].objects[0].render.content.text;
    paint.typography.font.family = family;

    paint.code.style.font = paint.typography.font;
    paint.typography.font_size = 24;
    paint.typography.line_height = 31;
    paint.wrap = true;
    paint.markdown.block_gap = 8;
    paint.markdown.quote.pad_y = 5;
    paint.markdown.quote.pad_x = 0;
    paint.markdown.quote.inset = 0;
    var heading = paint.typography;
    heading.font_size = 30;
    heading.line_height = 47;
    paint.headings[1] = heading;
    const environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    scope.measurements.persistent.clearRetainingCapacity();
    const provider = scope.provider();
    var result = MarkdownGeometry{ .measurement = (try provider.measure(provider.context, try state_layout.work(), object, width, .width_constrained)).? };
    var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment });
    defer ir.deinit(testing.allocator);
    var ink: ?render.Rect = null;
    for (ir.pages[0].items.items) |item| {
        if (item.header().node_id != object_id) continue;
        const bounds = item.header().ink_bounds;
        if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
        if (item == .text) {
            try testing.expect(result.baseline_count < result.baselines.len);
            result.baselines[result.baseline_count] = textBaseline(&item.text);
            result.baseline_count += 1;
        }
    }
    const expected = result.measurement.ink_bounds.?;
    try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);
    return result;
}

fn expectMarkdownBaselines(actual: MarkdownGeometry, start: usize, isolated: MarkdownGeometry, top: f64) !void {
    try testing.expect(actual.baseline_count >= start + isolated.baseline_count);
    for (isolated.baselines[0..isolated.baseline_count], 0..) |baseline, index| {
        try testing.expectApproxEqAbs(top + baseline, actual.baselines[start + index], 0.001);
    }
}

test "Markdown block gaps preserve logical edges across heading styles and wrapped lines" {
    for ([_][]const u8{ "Liberation Sans", "DejaVu Sans" }) |family| {
        for ([_]f32{ 500, 140 }) |width| {
            const heading = try markdownGeometry("## Heading", family, width);
            const body = try markdownGeometry("Body text wraps across a few lines.", family, width);
            try testing.expect(@abs(heading.measurement.first_baseline.? - body.measurement.first_baseline.?) > 1);
            const forward = try markdownGeometry("## Heading\n\nBody text wraps across a few lines.", family, width);
            const reverse = try markdownGeometry("Body text wraps across a few lines.\n\n## Heading", family, width);
            const height = heading.measurement.height + 8 + body.measurement.height;
            try testing.expectApproxEqAbs(height, forward.measurement.height, 0.001);
            try testing.expectApproxEqAbs(height, reverse.measurement.height, 0.001);
            try testing.expectEqual(heading.baseline_count + body.baseline_count, forward.baseline_count);
            try testing.expectEqual(forward.baseline_count, reverse.baseline_count);
            try expectMarkdownBaselines(forward, 0, heading, 0);
            try expectMarkdownBaselines(forward, heading.baseline_count, body, heading.measurement.height + 8);
            try expectMarkdownBaselines(reverse, 0, body, 0);
            try expectMarkdownBaselines(reverse, body.baseline_count, heading, body.measurement.height + 8);
        }
    }
}

test "Markdown quotes and list items share heading and paragraph block edges" {
    const family = "Liberation Sans";
    const heading = try markdownGeometry("## Heading", family, 500);
    const body = try markdownGeometry("Body", family, 500);
    const list = try markdownGeometry("- ## Heading\n\n  Body\n\n- Tail", family, 500);
    const height = heading.measurement.height + 8 + body.measurement.height + 8 + body.measurement.height;
    try testing.expectApproxEqAbs(height, list.measurement.height, 0.001);
    try testing.expectEqual(@as(usize, 5), list.baseline_count);
    // Each marker shares the first content baseline, including heading items.
    try expectMarkdownBaselines(list, 0, heading, 0);
    try expectMarkdownBaselines(list, 1, heading, 0);
    try expectMarkdownBaselines(list, 2, body, heading.measurement.height + 8);
    try expectMarkdownBaselines(list, 3, body, height - body.measurement.height);
    try expectMarkdownBaselines(list, 4, body, height - body.measurement.height);
    const quote = try markdownGeometry(
        "> - ## Heading\n>\n>   Body\n>\n> - Tail",
        family,
        500,
    );
    try testing.expectApproxEqAbs(height + 10, quote.measurement.height, 0.001);
    try testing.expectEqual(list.baseline_count, quote.baseline_count);
    try expectMarkdownBaselines(quote, 0, list, 5);
}

test "Markdown tables and code boxes preserve their edges beside headings" {
    const family = "Liberation Sans";
    const heading = try markdownGeometry("## Heading", family, 500);
    for ([_][]const u8{ "| Body |\n| --- |\n| Tail |", "```\nBody\nTail\n```" }) |content| {
        const isolated = try markdownGeometry(content, family, 500);
        const source = try std.fmt.allocPrint(testing.allocator, "## Heading\n\n{s}\n\n## Heading", .{content});
        defer testing.allocator.free(source);
        const combined = try markdownGeometry(source, family, 500);
        try testing.expectApproxEqAbs(heading.measurement.height * 2 + 16 + isolated.measurement.height, combined.measurement.height, 0.001);
        try testing.expectEqual(heading.baseline_count * 2 + isolated.baseline_count, combined.baseline_count);
        try expectMarkdownBaselines(combined, 0, heading, 0);
        try expectMarkdownBaselines(combined, heading.baseline_count, isolated, heading.measurement.height + 8);
        try expectMarkdownBaselines(combined, heading.baseline_count + isolated.baseline_count, heading, heading.measurement.height + isolated.measurement.height + 16);
    }
}

const FakeCompiler = struct {
    prepare_count: usize = 0,
    page_count: usize = 0,
    fail_at_index: ?usize = null,

    pub fn prepare(
        self: *FakeCompiler,
        _: std.mem.Allocator,
        _: *core.DocumentState,
        _: *const core.prepared.PreparedPages,
    ) !void {
        self.prepare_count += 1;
    }

    pub fn compilePage(
        self: *FakeCompiler,
        allocator: std.mem.Allocator,
        _: *core.DocumentState,
        prepared_page: *const core.prepared.PreparedPage,
        _: *const core.layout.Page,
        _: *render_resources.Builder,
        _: *render.FontBuilder,
    ) !render.Page {
        if (self.fail_at_index == prepared_page.index) return error.IntentionalCompileFailure;
        self.page_count += 1;
        var page = render.Page{
            .page_id = prepared_page.page_id,
            .index = prepared_page.index,
            .width = 1280,
            .height = 720,
        };
        errdefer page.deinit(allocator);
        try appendSolidRect(
            &page,
            allocator,
            prepared_page.page_id,
            .{ .x = 20, .y = 20, .width = 200, .height = 40 },
            .{ .r = 0, .g = 0, .b = 0 },
        );
        return page;
    }
};

fn initEmptyDocumentState() !core.DocumentState {
    const allocator = testing.allocator;
    const asset_base_dir = try allocator.dupe(u8, ".");
    errdefer allocator.free(asset_base_dir);
    const project_path = try allocator.dupe(u8, "render-compile-test.ss");
    errdefer allocator.free(project_path);
    const project_source = try allocator.dupe(u8, "");
    errdefer allocator.free(project_source);
    return try core.DocumentState.init(allocator, asset_base_dir, project_path, project_source, ast.Module.init());
}

fn preparedPage(page_id: core.NodeId, index: usize) core.prepared.PreparedPage {
    return .{
        .page_id = page_id,
        .index = index,
        .background = .{},
        .objects = &.{},
    };
}

const ConcurrentResourceAdd = struct {
    builder: *render_resources.Builder,
    io: std.Io,
    path: []const u8,
    ready: std.atomic.Value(usize) = .init(0),
    results: [4]?render.ResourceId = @splat(null),
    errors: [4]?anyerror = @splat(null),

    fn run(self: *ConcurrentResourceAdd, index: usize) void {
        _ = self.ready.fetchAdd(1, .seq_cst);
        while (self.ready.load(.seq_cst) != self.results.len) std.atomic.spinLoopHint();
        self.results[index] = self.builder.addPath(std.heap.c_allocator, self.io, .svg, self.path) catch |err| {
            self.errors[index] = err;
            return;
        };
    }
};

test "render compiler prepares once and preserves page order" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    var solved_pages = [_]core.layout.Page{
        .{ .page_id = 10, .index = 0, .object_frames = &.{} },
        .{ .page_id = 20, .index = 1, .object_frames = &.{} },
    };
    const solved = core.layout.Document{ .pages = &solved_pages };
    var source_pages = [_]core.prepared.PreparedPage{
        preparedPage(10, 0),
        preparedPage(20, 1),
    };
    const prepared_pages = core.prepared.PreparedPages{ .pages = &source_pages };
    var compiler = FakeCompiler{};

    var result = try render_compile.document(testing.allocator, &state, &prepared_pages, &solved, &compiler);
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), compiler.prepare_count);
    try testing.expectEqual(@as(usize, 2), compiler.page_count);
    try testing.expectEqual(@as(usize, 2), result.pages.len);
    try testing.expectEqual(@as(core.NodeId, 10), result.pages[0].page_id);
    try testing.expectEqual(@as(core.NodeId, 20), result.pages[1].page_id);
}

test "render compiler releases completed pages after a later failure" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    var solved_pages = [_]core.layout.Page{
        .{ .page_id = 10, .index = 0, .object_frames = &.{} },
        .{ .page_id = 20, .index = 1, .object_frames = &.{} },
    };
    const solved = core.layout.Document{ .pages = &solved_pages };
    var source_pages = [_]core.prepared.PreparedPage{
        preparedPage(10, 0),
        preparedPage(20, 1),
    };
    const prepared_pages = core.prepared.PreparedPages{ .pages = &source_pages };
    var compiler = FakeCompiler{ .fail_at_index = 1 };

    try testing.expectError(
        error.IntentionalCompileFailure,
        render_compile.document(testing.allocator, &state, &prepared_pages, &solved, &compiler),
    );
    try testing.expectEqual(@as(usize, 1), compiler.page_count);
}

test "render compiler produces deterministic document fingerprints" {
    var first_state = try initEmptyDocumentState();
    defer first_state.deinit();
    var first_state_layout = LayoutFixture.init(&first_state);
    defer first_state_layout.deinit();
    var second_state = try initEmptyDocumentState();
    defer second_state.deinit();
    var second_state_layout = LayoutFixture.init(&second_state);
    defer second_state_layout.deinit();
    var solved_pages = [_]core.layout.Page{
        .{ .page_id = 10, .index = 0, .object_frames = &.{} },
        .{ .page_id = 20, .index = 1, .object_frames = &.{} },
    };
    const solved = core.layout.Document{ .pages = &solved_pages };
    var source_pages = [_]core.prepared.PreparedPage{
        preparedPage(10, 0),
        preparedPage(20, 1),
    };
    const prepared_pages = core.prepared.PreparedPages{ .pages = &source_pages };
    var first_compiler = FakeCompiler{};
    var second_compiler = FakeCompiler{};

    var first = try render_compile.document(testing.allocator, &first_state, &prepared_pages, &solved, &first_compiler);
    defer first.deinit(testing.allocator);
    var second = try render_compile.document(testing.allocator, &second_state, &prepared_pages, &solved, &second_compiler);
    defer second.deinit(testing.allocator);

    try testing.expectEqualSlices(u8, &first.fingerprint(), &second.fingerprint());
    for (first.pages, second.pages) |*first_page, *second_page| {
        try testing.expectEqualSlices(u8, &render.pageFingerprint(first_page), &render.pageFingerprint(second_page));
    }
}

test "captured measurement items keep page order and annotations" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("capture");
    const object_id = try document_testing.native(&state, page_id, "linked text", .text, "[linked text](https://example.com)");
    (try state_layout.frame(object_id)).* = .{ .x = 80, .y = 500, .width = 420, .height = 80 };

    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    prepared.pages[0].objects[0].render.chrome.fill = .solid(.{ .r = 0.9, .g = 0.9, .b = 0.9 });

    var result = try render_compile.compile(
        testing.allocator,
        testing.io,
        &state,
        &prepared,
        try state_layout.document(),
        .{ .cache_dir = test_cache_dir, .jobs = 1 },
    );
    defer result.deinit(testing.allocator);

    const page = &result.pages[0];
    try testing.expect(page.items.items.len >= 3);
    for (page.items.items, 0..) |item, index| {
        const header = item.header();
        try testing.expectEqual(@as(u32, @intCast(index)), header.paint_index);
        try testing.expectEqual((@as(u64, 1) << 32) | @as(u64, @intCast(index)), header.item_id);
    }
    try testing.expectEqual(@as(usize, 1), page.links().len);
    for (page.links()) |link| {
        try testing.expectEqualStrings("https://example.com", link.target);
        const item_id = link.text_item orelse return error.MissingTextLink;
        const item_index: usize = @intCast(item_id & 0xffffffff);
        try testing.expect(item_index < page.items.items.len);
        try testing.expect(page.items.items[item_index] == .text);
        try testing.expectEqual(item_id, page.items.items[item_index].header().item_id);
    }
}

test "box chrome keeps plain paints as rectangles and draws other paints as paths" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("chrome-paint");
    const object_id = try document_testing.native(&state, page_id, "boxed", .text, "Boxed");
    (try state_layout.frame(object_id)).* = .{ .x = 80, .y = 500, .width = 200, .height = 100 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const chrome = &prepared.pages[0].objects[0].render.chrome;
    const red = core.render_paint.Color{ .r = 1, .g = 0, .b = 0 };
    const blue = core.render_paint.Color{ .r = 0, .g = 0, .b = 1 };

    // An opaque solid fill and stroke are two rounded rectangle paths, with
    // the stroke inside the frame.
    chrome.* = .{ .fill = .solid(red), .stroke = .{ .color = blue, .width = 4 }, .radius = 6 };
    {
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1 });
        defer ir.deinit(testing.allocator);
        try ir.validate();
        var rectangles: usize = 0;
        for (ir.pages[0].items.items) |item| {
            if (item.header().node_id != object_id) continue;
            if (item != .vector_path) continue;
            rectangles += 1;
            const path = item.vector_path;
            const stroke = path.stroke orelse {
                try testing.expectEqualDeep(render.BaseFillPaint{ .solid = red }, path.fill.base);
                try testing.expectApproxEqAbs(@as(f64, 6), cornerRadius(path), 0.001);
                continue;
            };
            try testing.expect(path.fill.base == .none);
            try testing.expectEqual(@as(f64, 4), stroke.width);
            try testing.expectApproxEqAbs(@as(f64, 82), path.header.bounds.x, 0.001);
            try testing.expectApproxEqAbs(@as(f64, 196), path.header.bounds.width, 0.001);
            try testing.expectApproxEqAbs(@as(f64, 80), path.header.ink_bounds.x, 0.001);
            try testing.expectApproxEqAbs(@as(f64, 200), path.header.ink_bounds.width, 0.001);
            try testing.expectApproxEqAbs(@as(f64, 4), cornerRadius(path), 0.001);
        }
        try testing.expectEqual(@as(usize, 2), rectangles);
    }

    // A gradient fill and a translucent stroke become vector paths.
    chrome.* = .{
        .fill = .{ .base = .{ .linear = .{
            .start = .{ .x = 0, .y = 0 },
            .end = .{ .x = 1, .y = 0 },
            .colors = .{ red, blue },
            .spread = .pad,
            .space = .local,
        } } },
        .stroke = .{ .color = blue, .width = 4, .opacity = 0.5 },
        .radius = 6,
    };
    {
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1 });
        defer ir.deinit(testing.allocator);
        try ir.validate();
        var fills: usize = 0;
        var strokes: usize = 0;
        for (ir.pages[0].items.items) |item| {
            if (item.header().node_id != object_id) continue;
            if (item != .vector_path) continue;
            const path = item.vector_path;
            if (path.stroke) |stroke| {
                strokes += 1;
                try testing.expect(path.fill.base == .none);
                try testing.expectEqual(@as(f64, 0.5), stroke.opacity);
                try testing.expectApproxEqAbs(@as(f64, 82), path.header.bounds.x, 0.001);
                try testing.expectApproxEqAbs(@as(f64, 196), path.header.bounds.width, 0.001);
            } else {
                fills += 1;
                const gradient = path.fill.base.linear;
                try testing.expectApproxEqAbs(@as(f64, 80), gradient.start.x, 0.001);
                try testing.expectApproxEqAbs(@as(f64, 280), gradient.end.x, 0.001);
                try testing.expectEqual(@as(f32, 1), gradient.stops[0].color.r);
                try testing.expectEqual(@as(f32, 1), gradient.stops[1].color.b);
            }
        }
        try testing.expectEqual(@as(usize, 1), fills);
        try testing.expectEqual(@as(usize, 1), strokes);
    }
}

test "render compiler shares highlight work across objects and compilations" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("highlight");
    for (0..2) |index| {
        const object_id = try document_testing.native(&state, page_id, "code", .code, "def hello():\n  return 1\n");
        try document_testing.setPath(&state, object_id, "content", &.{"language"}, .{ .string = "python" });
        (try state_layout.frame(object_id)).* = .{ .x = 40, .y = 60 + @as(f32, @floatFromInt(index)) * 160, .width = 400, .height = 120 };
    }
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    var cache = render_compile.HighlightCache.init(testing.allocator, testing.io);
    defer cache.deinit();

    for (0..2) |_| {
        var result = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{
            .cache_dir = test_cache_dir,
            .jobs = 1,
            .highlight_cache = &cache,
            .highlight_languages = &.{.{
                .name = @constCast("python"),
                .parser = @constCast("python"),
                .query = @constCast("builtin:python"),
            }},
        });
        defer result.deinit(testing.allocator);
        try testing.expect(result.pages[0].items.items.len > 2);
        try testing.expectEqual(@as(usize, 1), cache.stats().query_compilations);
        try testing.expectEqual(@as(usize, 1), cache.stats().content_analyses);
    }
}

test "measurement cache observes changed highlight query contents" {
    const root = ".test-tmp/measure-highlight-inputs";
    const query_path = root ++ "/query.scm";
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "(module) @plain" });
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("measurement-highlight");
    const object_id = try document_testing.native(&state, page_id, "code", .code, "T-T");
    try document_testing.setPath(&state, object_id, "content", &.{"language"}, .{ .string = "python" });
    const object = state.getNode(object_id) orelse return error.MissingTestObject;
    (try state_layout.frame(object_id)).* = .{ .x = 40, .y = 60, .width = 400, .height = 120 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    prepared.pages[0].objects[0].render.content.code.style.font.family = "DejaVu Serif";
    const font_environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{
        .cache_dir = test_cache_dir,
        .highlight_languages = &.{.{
            .name = @constCast("python"),
            .parser = @constCast("python"),
            .query = @constCast(query_path),
        }},
        .font_environment = font_environment,
    });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    scope.measurements.persistent.clearRetainingCapacity();
    const provider = scope.provider();
    const initial = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    try scope.measurements.persistent.put(initial.cache_key.?, initial);
    scope.measurements.clearMemory();
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = query_path, .data = "\"-\" @operator" });
    const changed = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    scope.measurements.clearMemory();
    scope.measurements.persistent.clearRetainingCapacity();
    const fresh = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    try testing.expect(initial.cache_key != changed.cache_key);
    try testing.expectEqual(fresh.width, changed.width);
    try testing.expectEqual(fresh.height, changed.height);
    try testing.expectEqual(fresh.cache_key, changed.cache_key);
}

fn latexEngineAvailable(engine: core.latex_config.LatexEngine) !bool {
    const result = std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ engine.executable(), "--version" },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

test "measurement cache observes the inline math engine with an empty preamble" {
    if (!try latexEngineAvailable(.pdflatex) or !try latexEngineAvailable(.lualatex)) return error.SkipZigTest;
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("measurement-engine");
    const object_id = try document_testing.native(&state, page_id, "inline math", .text, "$\\ifdefined\\directlua\\rule{36pt}{10pt}\\else\\rule{12pt}{10pt}\\fi$");
    const object = state.getNode(object_id) orelse return error.MissingTestObject;
    (try state_layout.frame(object_id)).* = .{ .x = 40, .y = 60, .width = 400, .height = 120 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), prepared.pages[0].objects[0].latex_preamble.len);
    const font_environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    scope.measurements.persistent.clearRetainingCapacity();
    const provider = scope.provider();
    const initial = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    prepared.pages[0].objects[0].latex_engine = .lualatex;
    const changed = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    scope.measurements.clearMemory();
    scope.measurements.persistent.clearRetainingCapacity();
    const fresh = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    try testing.expect(initial.cache_key != changed.cache_key);
    try testing.expect(fresh.width > initial.width * 2);
    try testing.expectEqual(fresh.width, changed.width);
    try testing.expectEqual(fresh.height, changed.height);
    try testing.expectEqual(fresh.cache_key, changed.cache_key);
}

test "measurement and page caches observe transitive TeX inputs" {
    if (!try latexEngineAvailable(.pdflatex)) return error.SkipZigTest;
    const root = ".test-tmp/measure-latex-inputs";
    const input_path = root ++ "/fragment.tex";
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = input_path, .data = "\\rule{12pt}{10pt}" });
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("measurement-inputs");
    const object_id = try document_testing.native(&state, page_id, "inline math", .text, "$\\input{" ++ input_path ++ "}$");
    const object = state.getNode(object_id) orelse return error.MissingTestObject;
    (try state_layout.frame(object_id)).* = .{ .x = 40, .y = 60, .width = 400, .height = 120 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const font_environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer {
        scope.measurements.dirty = false;
        scope.deinit();
    }
    scope.measurements.persistent.clearRetainingCapacity();
    const provider = scope.provider();
    const initial = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    const warm = (try provider.measure(provider.context, try state_layout.work(), object, 400, .natural)).?;
    try testing.expectEqual(initial.cache_key, warm.cache_key);
    var page_cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer page_cache.deinit();
    var initial_ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .page_cache = &page_cache });
    defer initial_ir.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), page_cache.entries.count());
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = input_path, .data = "\\rule{44pt}{10pt}" });
    // A layout looks at the TeX inputs once; the next one sees the change.
    var next_scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = font_environment });
    defer {
        next_scope.measurements.dirty = false;
        next_scope.deinit();
    }
    next_scope.measurements.persistent.clearRetainingCapacity();
    const next_provider = next_scope.provider();
    const changed = (try next_provider.measure(next_provider.context, try state_layout.work(), object, 400, .natural)).?;
    try testing.expect(initial.cache_key != changed.cache_key);
    try testing.expect(changed.width > initial.width * 2);
    var changed_ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .page_cache = &page_cache });
    defer changed_ir.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), page_cache.entries.count());
    next_scope.measurements.clearMemory();
    const fresh = (try next_provider.measure(next_provider.context, try state_layout.work(), object, 400, .natural)).?;
    try testing.expectEqual(changed.width, fresh.width);
    try testing.expectEqual(changed.cache_key, fresh.cache_key);
}

test "render compiler rejects unavailable PDF pages" {
    const root = ".test-tmp/render-invalid-pdf-page";
    const pdf_path = root ++ "/page.pdf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);

    const pdf_path_z = try testing.allocator.dupeSentinel(u8, pdf_path, 0);
    defer testing.allocator.free(pdf_path_z);
    const pdf = c.ss_pdf_create(pdf_path_z.ptr, 120, 60) orelse return error.CairoCreateFailed;
    defer c.ss_pdf_destroy(pdf);
    c.ss_pdf_end_page(pdf);
    try testing.expectEqual(@as(c_int, 0), c.ss_pdf_finish(pdf));

    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("pdf-page");
    const object_id = try document_testing.native(&state, page_id, "pdf", .pdf, pdf_path);
    (try state_layout.frame(object_id)).* = .{ .x = 40, .y = 60, .width = 240, .height = 120, .x_set = true, .y_set = true };

    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    prepared.pages[0].objects[0].render.content.vector_asset.pdf_page = 2;

    if (render_compile.compile(
        testing.allocator,
        testing.io,
        &state,
        &prepared,
        try state_layout.document(),
        .{ .jobs = 1, .cache_dir = root ++ "/cache" },
    )) |result| {
        var ir = result;
        defer ir.deinit(testing.allocator);
        return error.ExpectedInvalidPdfResource;
    } else |err| {
        try testing.expectEqual(error.InvalidPdfResource, err);
    }
}

test "text decorations and measurements use resolved font run metrics" {
    var page = render.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var emitter = render_emitter.Emitter{
        .page = &page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
    };

    const baseline_y: f64 = 180;
    const font_size: f64 = 48;
    try emitter.textBaseline(
        testing.allocator,
        40,
        baseline_y,
        800,
        "[metrics]: MWgjpqy",
        .{ .family = "sans-serif", .weight = 700, .style = .normal, .stretch = .normal },
        font_size,
        .{ .r = 0, .g = 0, .b = 0 },
        false,
        .{ .strikethrough = true, .underline = true },
    );

    try testing.expectEqual(@as(usize, 3), page.items.items.len);
    const underline = strokedSegment(page.items.items[0]) orelse return error.ExpectedUnderlineItem;
    const text_item = switch (page.items.items[1]) {
        .text => |value| value,
        else => return error.ExpectedTextItem,
    };
    try testing.expectEqual(@as(usize, 1), text_item.layout.runs.len);
    const run = text_item.layout.runs[0];
    const instance = fonts.get(testing.io, run.font_instance) orelse return error.MissingRenderFont;
    const strike = strokedSegment(page.items.items[2]) orelse return error.ExpectedStrikeItem;
    const run_baseline = text_item.y + run.baseline_y;
    try testing.expectApproxEqAbs(
        run_baseline - font_size * instance.strikethrough_position_ratio + strike.stroke.width / 2,
        strike.start.y,
        0.0001,
    );
    try testing.expectApproxEqAbs(
        font_size * instance.strikethrough_thickness_ratio,
        strike.stroke.width,
        0.0001,
    );
    try testing.expectApproxEqAbs(
        run_baseline - font_size * instance.underline_position_ratio + underline.stroke.width / 2,
        underline.start.y,
        0.0001,
    );
    try testing.expectApproxEqAbs(
        font_size * instance.underline_thickness_ratio,
        underline.stroke.width,
        0.0001,
    );

    const measured = try core.render_text_measure.layout(
        testing.allocator,
        "[metrics]: MWgjpqy",
        .{ .family = "sans-serif", .weight = 700, .style = .normal, .stretch = .normal },
        font_size,
        800,
        false,
        .{ .strikethrough = true, .underline = true },
    );
    const decorated = measured.decoration_bounds orelse return error.MissingDecorationMeasurement;
    const measured_layout_y = baseline_y - measured.first_baseline;
    const drawn_top = @min(
        strike.start.y - strike.stroke.width / 2,
        underline.start.y - underline.stroke.width / 2,
    );
    const drawn_bottom = @max(
        strike.start.y + strike.stroke.width / 2,
        underline.start.y + underline.stroke.width / 2,
    );
    try testing.expectApproxEqAbs(@as(f64, 40 + decorated.x), @min(strike.start.x, underline.start.x), 0.0001);
    try testing.expectApproxEqAbs(measured_layout_y + decorated.y, drawn_top, 0.0001);
    try testing.expectApproxEqAbs(@as(f64, decorated.width), @max(strike.end.x, underline.end.x) - 40, 0.0001);
    try testing.expectApproxEqAbs(@as(f64, decorated.height), drawn_bottom - drawn_top, 0.0001);
}

test "generic monospace text keeps narrow and wide glyph advances equal" {
    var page = render.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var emitter = render_emitter.Emitter{
        .page = &page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
    };

    const face = core.font.Face{ .family = "monospace", .weight = 400, .style = .normal, .stretch = .normal };
    try emitter.textBaseline(testing.allocator, 40, 100, 800, "iiiiiiii", face, 24, .{ .r = 0, .g = 0, .b = 0 }, false, .{});
    try emitter.textBaseline(testing.allocator, 40, 140, 800, "WWWWWWWW", face, 24, .{ .r = 0, .g = 0, .b = 0 }, false, .{});

    const narrow = page.items.items[0].text.layout.runs[0].advance;
    const wide = page.items.items[1].text.layout.runs[0].advance;
    try testing.expectApproxEqAbs(narrow, wide, 0.0001);
}

test "unwrapped text shapes ignore the available width in cache keys" {
    var page = render.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var cache = render_text.Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var emitter = render_emitter.Emitter{
        .page = &page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
        .text_cache = &cache,
    };

    const face = core.font.Face{ .family = "sans-serif", .weight = 400, .style = .normal, .stretch = .normal };
    try emitter.textBaseline(testing.allocator, 40, 100, 120, "same shape", face, 24, .{ .r = 0, .g = 0, .b = 0 }, false, .{});
    try emitter.textBaseline(testing.allocator, 40, 140, 800, "same shape", face, 24, .{ .r = 0, .g = 0, .b = 0 }, false, .{});

    try testing.expectEqual(@as(usize, 1), cache.entryCount());
    try testing.expectEqualSlices(
        render.Glyph,
        page.items.items[0].text.layout.glyphs,
        page.items.items[1].text.layout.glyphs,
    );
}

test "text layout append failure consumes one shared reference" {
    var source_page = render.Page{
        .page_id = 1,
        .index = 0,
        .width = 320,
        .height = 180,
    };
    defer source_page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var source_emitter = render_emitter.Emitter{
        .page = &source_page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
    };
    const face = core.font.Face{ .family = "sans-serif", .weight = 400, .style = .normal, .stretch = .normal };
    try source_emitter.textBaseline(
        testing.allocator,
        10,
        40,
        200,
        "retained",
        face,
        20,
        .{ .r = 0, .g = 0, .b = 0 },
        false,
        .{},
    );
    var canonical = try source_page.items.items[0].text.layout.clone(testing.allocator);
    defer canonical.deinit(testing.allocator);
    const handed_off = try canonical.clone(testing.allocator);

    var target_page = render.Page{
        .page_id = 2,
        .index = 1,
        .width = 320,
        .height = 180,
    };
    defer target_page.deinit(testing.allocator);
    var target_emitter = render_emitter.Emitter{
        .page = &target_page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
    };
    var failing_state = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, target_emitter.textLayoutBaseline(
        failing_state.allocator(),
        10,
        40,
        200,
        handed_off,
        20,
        .{ .r = 0, .g = 0, .b = 0 },
        .{},
    ));
    try testing.expectEqualStrings("retained", canonical.source_text);
    try testing.expect(canonical.glyphs.len != 0);
}

test "text shape cache persists across compiler processes and rejects corrupt data" {
    const root = ".test-tmp/render-persistent-text-shapes";
    const cache_path = root ++ "/text-shapes-v5/shapes.bin";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};

    const face = core.font.Face{
        .family = "sans-serif",
        .weight = 400,
        .style = .normal,
        .stretch = .normal,
    };
    var first_resources = render_resources.Builder{};
    defer first_resources.deinit(testing.allocator);
    var first_fonts = render.FontBuilder{};
    defer first_fonts.deinit(testing.allocator);
    var first_cache = render_text.Cache.init(testing.allocator, testing.io);
    defer first_cache.deinit();
    var first_layout = try render_text.shape(
        testing.allocator,
        testing.io,
        &first_resources,
        &first_fonts,
        "persistent shape",
        face,
        24,
        420,
        true,
        &first_cache,
    );
    defer first_layout.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), first_cache.entryCount());
    first_cache.persist(root);

    var second_cache = render_text.Cache.init(testing.allocator, testing.io);
    defer second_cache.deinit();
    second_cache.restore(root);
    try testing.expectEqual(@as(usize, 1), second_cache.entryCount());
    var second_resources = render_resources.Builder{};
    defer second_resources.deinit(testing.allocator);
    var second_fonts = render.FontBuilder{};
    defer second_fonts.deinit(testing.allocator);
    var second_layout = try render_text.shape(
        testing.allocator,
        testing.io,
        &second_resources,
        &second_fonts,
        "persistent shape",
        face,
        24,
        420,
        true,
        &second_cache,
    );
    defer second_layout.deinit(testing.allocator);
    try testing.expectEqualSlices(render.Glyph, first_layout.glyphs, second_layout.glyphs);
    try testing.expectEqualSlices(render.TextCluster, first_layout.clusters, second_layout.clusters);

    const persisted = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        cache_path,
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(persisted);
    persisted[persisted.len / 2] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cache_path, .data = persisted, .flags = .{ .truncate = true } });
    var corrupt_cache = render_text.Cache.init(testing.allocator, testing.io);
    defer corrupt_cache.deinit();
    corrupt_cache.restore(root);
    try testing.expectEqual(@as(usize, 0), corrupt_cache.entryCount());
}

test "synthetic font faces produce non-fatal deduplicated warnings" {
    const requested = core.font.Face{
        .family = "Helvetica",
        .weight = 700,
        .style = .normal,
        .stretch = .normal,
    };
    const cases = [_]struct {
        bold: bool,
        italic: bool,
        synthesis: []const u8,
    }{
        .{
            .bold = true,
            .italic = false,
            .synthesis = "synthesized bold",
        },
        .{
            .bold = false,
            .italic = true,
            .synthesis = "synthesized italic",
        },
        .{
            .bold = true,
            .italic = true,
            .synthesis = "synthesized bold and italic",
        },
    };

    for (cases, 0..) |case, index| {
        var failure = render_text.ShapeFailure{};
        defer failure.deinit(testing.allocator);
        try render_text.validateResolvedFontFace(
            testing.allocator,
            requested,
            .{
                .path = "font.otf",
                .family = "Hiragino Sans",
                .postscript_name = "HiraginoSans-W3",
                .synthetic_bold = case.bold,
                .synthetic_italic = case.italic,
                .source = .{ .start = 2, .end = 5 },
            },
            &failure,
        );
        const detail = if (failure.synthetic_font) |*value| value else return error.ExpectedSyntheticFontFailure;
        try testing.expectEqual(@as(u32, 2), detail.source.start);
        try testing.expectEqual(@as(u32, 5), detail.source.end);
        const content_range = detail.contentRange(.{ .start = 100, .end = 200 }, 20);
        try testing.expectEqual(@as(usize, 122), content_range.start);
        try testing.expectEqual(@as(usize, 125), content_range.end);
        var message_buffer: [1024]u8 = undefined;
        const message = render_text.formatSyntheticFontWarning(&message_buffer, detail);
        try testing.expect(std.mem.startsWith(u8, message, "font 'Helvetica' at weight 700 and style normal"));
        try testing.expect(std.mem.indexOf(u8, message, case.synthesis) != null);
        try testing.expect(std.mem.indexOf(u8, message, "using fallback font 'HiraginoSans-W3'") != null);
        try testing.expect(std.mem.indexOf(u8, message, "rendering will continue") != null);
        try testing.expect(std.mem.indexOf(u8, message, "appearance may vary by output target") != null);

        if (index == 0) {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            try render_compile.addFontFaceSubstitutionWarning(&state, null, null, null, detail);
            try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
            try testing.expectEqual(core.DiagnosticSeverity.warning, state.diagnostics.entries.items[0].severity);
            const diagnostic_message = switch (state.diagnostics.entries.items[0].data) {
                .report => |data| data.message,
                else => return error.ExpectedFontFaceSubstitutionWarning,
            };
            try testing.expectEqualStrings(message, diagnostic_message);
            try render_compile.addFontFaceSubstitutionWarning(&state, null, null, null, detail);
            try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
        }
    }

    var missing_failure = render_text.ShapeFailure{};
    defer missing_failure.deinit(testing.allocator);
    try testing.expectError(error.MissingFontResource, render_text.validateResolvedFontFace(
        testing.allocator,
        requested,
        .{
            .path = "",
            .family = "Helvetica",
            .postscript_name = "Helvetica",
            .synthetic_bold = true,
            .synthetic_italic = false,
            .source = .{ .start = 0, .end = 1 },
        },
        &missing_failure,
    ));
    try testing.expect(missing_failure.synthetic_font == null);
}

test "text shaping replaces synthesized faces with an actual fallback" {
    const requested_family = "Droid Sans Fallback";
    const cjk_text = "\u{6f22}\u{5b57}";
    var measurement = std.mem.zeroes(native_text.SsTextMeasurement);
    try testing.expectEqual(@as(c_int, 0), native_text.ss_text_measure_layout(
        cjk_text,
        requested_family,
        700,
        0,
        4,
        48,
        640,
        0,
        &measurement,
    ));
    var shape = std.mem.zeroes(native_text.SsTextShape);
    try testing.expectEqual(@as(c_int, 0), native_text.ss_text_shape(
        cjk_text,
        requested_family,
        700,
        0,
        4,
        48,
        640,
        0,
        &shape,
    ));
    defer native_text.ss_text_shape_free(&shape);

    const advance_width = native_text.ss_text_measure_text(cjk_text, requested_family, 700, 0, 4, 48);
    try testing.expectApproxEqAbs(shape.logical_bounds.width, advance_width, 0.001);
    try testing.expectApproxEqAbs(measurement.logical_bounds.width, shape.logical_bounds.width, 0.001);
    try testing.expectApproxEqAbs(measurement.logical_bounds.height, shape.logical_bounds.height, 0.001);
    try testing.expect(shape.run_count != 0);
    var used_fallback = false;
    for (shape.runs[0..shape.run_count]) |run| {
        try testing.expect(run.font_path != null);
        try testing.expectEqual(@as(c_int, 0), run.synthetic_bold);
        try testing.expectEqual(@as(c_int, 0), run.synthetic_italic);
        const family_ptr: [*:0]const u8 = @ptrCast(run.font_family);
        if (!std.mem.eql(u8, requested_family, std.mem.span(family_ptr))) used_fallback = true;
    }
    try testing.expect(used_fallback);

    // Reuse the same character set in a different order and at a different
    // point size. Compare with the resolved face requested directly: missing
    // glyphs and hinted advances need not scale linearly with point size.
    var repeated = std.mem.zeroes(native_text.SsTextShape);
    try testing.expectEqual(@as(c_int, 0), native_text.ss_text_shape(
        "\u{5b57}\u{6f22}",
        requested_family,
        700,
        0,
        4,
        24,
        640,
        0,
        &repeated,
    ));
    defer native_text.ss_text_shape_free(&repeated);
    try testing.expect(repeated.run_count != 0);

    var direct = std.mem.zeroes(native_text.SsTextShape);
    try testing.expectEqual(@as(c_int, 0), native_text.ss_text_shape(
        "\u{5b57}\u{6f22}",
        shape.runs[0].font_family,
        700,
        0,
        4,
        24,
        640,
        0,
        &direct,
    ));
    defer native_text.ss_text_shape_free(&direct);
    try testing.expect(direct.run_count != 0);
    try testing.expectEqualDeep(direct.logical_bounds, repeated.logical_bounds);
    try testing.expectEqualDeep(direct.ink_bounds, repeated.ink_bounds);
    try testing.expectEqualDeep(direct.glyphs[0..direct.glyph_count], repeated.glyphs[0..repeated.glyph_count]);
    try testing.expectEqualDeep(direct.clusters[0..direct.cluster_count], repeated.clusters[0..repeated.cluster_count]);
    try testing.expectEqualDeep(direct.lines[0..direct.line_count], repeated.lines[0..repeated.line_count]);
    for (repeated.runs[0..repeated.run_count]) |run| {
        try testing.expectEqual(@as(c_int, 0), run.synthetic_bold);
        try testing.expectEqual(@as(c_int, 0), run.synthetic_italic);
        try testing.expectEqualStrings(std.mem.span(shape.runs[0].font_family), std.mem.span(run.font_family));
    }
}

test "markdown underline paint controls color opacity width offset and dash" {
    var page = render.Page{
        .page_id = 1,
        .index = 0,
        .width = 1280,
        .height = 720,
    };
    defer page.deinit(testing.allocator);
    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var emitter = render_emitter.Emitter{
        .page = &page,
        .resources = &resources,
        .fonts = &fonts,
        .io = testing.io,
    };

    const baseline_y: f64 = 180;
    const font_size: f64 = 48;
    const underline_color = core.render_paint.Color{ .r = 0.8, .g = 0.2, .b = 0.4 };
    try emitter.textBaseline(
        testing.allocator,
        40,
        baseline_y,
        800,
        "custom underline",
        .{ .family = "sans-serif", .weight = 400, .style = .normal, .stretch = .normal },
        font_size,
        .{ .r = 0, .g = 0, .b = 0 },
        false,
        .{
            .underline = true,
            .underline_color = underline_color,
            .underline_opacity = 0.35,
            .underline_width = 5,
            .underline_offset = 3,
            .underline_dash = .{ .values = .{ 8, 4, 2, 4, 0, 0, 0, 0 }, .count = 4, .offset = 1 },
        },
    );

    try testing.expectEqual(@as(usize, 2), page.items.items.len);
    const underline = strokedSegment(page.items.items[0]) orelse return error.ExpectedUnderlineItem;
    const text_item = switch (page.items.items[1]) {
        .text => |value| value,
        else => return error.ExpectedTextItem,
    };
    const run = text_item.layout.runs[0];
    const instance = fonts.get(testing.io, run.font_instance) orelse return error.MissingRenderFont;
    const run_baseline = text_item.y + run.baseline_y;
    const native_thickness = font_size * instance.underline_thickness_ratio;
    try testing.expectApproxEqAbs(
        run_baseline - font_size * instance.underline_position_ratio + native_thickness / 2 + 3,
        underline.start.y,
        0.0001,
    );
    try testing.expectApproxEqAbs(@as(f64, 5), underline.stroke.width, 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 0.35), underline.stroke.opacity, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.8), underline.stroke.color.r, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.2), underline.stroke.color.g, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.4), underline.stroke.color.b, 0.0001);
    try testing.expectEqual(render.LineCap.butt, underline.stroke.cap);
    try testing.expectEqualSlices(f64, &.{ 8, 4, 2, 4 }, underline.stroke.dash);
    try testing.expectApproxEqAbs(@as(f64, 1), underline.stroke.dash_offset, 0.0001);
}

test "resource compiler records deterministic raster SVG and PDF metadata" {
    const root = ".test-tmp/render-resources";
    const png_path = root ++ "/pixel.png";
    const svg_path = root ++ "/shape.svg";
    const pdf_path = root ++ "/page.pdf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);

    const encoded_png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(encoded_png);
    const png = try testing.allocator.alloc(u8, png_size);
    defer testing.allocator.free(png);
    try std.base64.standard.Decoder.decode(png, encoded_png);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = png_path, .data = png, .flags = .{ .truncate = true } });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = svg_path,
        .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"80\" height=\"40\" viewBox=\"1 2 80 40\" preserveAspectRatio=\"xMaxYMin slice\"><rect width=\"80\" height=\"40\"/></svg>",
        .flags = .{ .truncate = true },
    });
    const pdf_path_z = try testing.allocator.dupeSentinel(u8, pdf_path, 0);
    defer testing.allocator.free(pdf_path_z);
    const pdf = c.ss_pdf_create(pdf_path_z.ptr, 120, 60) orelse return error.CairoCreateFailed;
    defer c.ss_pdf_destroy(pdf);
    c.ss_pdf_end_page(pdf);
    try testing.expectEqual(@as(c_int, 0), c.ss_pdf_finish(pdf));

    var builder = render_resources.Builder{};
    defer builder.deinit(testing.allocator);
    const raster_id = try builder.addPath(testing.allocator, testing.io, .raster, png_path);
    const svg_id = try builder.addPath(testing.allocator, testing.io, .svg, svg_path);
    const pdf_id = try builder.addPath(testing.allocator, testing.io, .pdf, pdf_path);
    try testing.expectEqual(raster_id, try builder.addPath(testing.allocator, testing.io, .raster, png_path));
    try std.Io.Dir.cwd().deleteFile(testing.io, png_path);
    try testing.expectEqual(raster_id, try builder.addPath(testing.allocator, testing.io, .raster, png_path));
    try testing.expectEqual(@as(usize, 3), builder.entries.items.len);

    const raster = builder.get(testing.io, raster_id) orelse return error.MissingRenderResource;
    const raster_metadata = raster.metadata.raster;
    try testing.expectEqual(@as(usize, 1), raster_metadata.pixel_width);
    try testing.expectEqual(@as(usize, 1), raster_metadata.pixel_height);
    try testing.expectEqual(render.RasterOrientation.normal, raster_metadata.orientation);
    try testing.expect(raster_metadata.has_alpha);

    const svg = builder.get(testing.io, svg_id) orelse return error.MissingRenderResource;
    const svg_metadata = svg.metadata.svg;
    try testing.expectEqual(@as(f64, 80), svg_metadata.width);
    try testing.expectEqual(@as(f64, 40), svg_metadata.height);
    try testing.expectEqual(render.SvgAlign.x_max_y_min, svg_metadata.alignment);
    try testing.expectEqual(render.SvgScale.slice, svg_metadata.scale);
    try testing.expectEqual(@as(f64, 1), svg_metadata.view_box.?.x);
    try testing.expectEqual(@as(f64, 2), svg_metadata.view_box.?.y);

    const pdf_resource = builder.get(testing.io, pdf_id) orelse return error.MissingRenderResource;
    const pdf_metadata = pdf_resource.metadata.pdf;
    try testing.expectEqual(@as(usize, 1), pdf_metadata.pages.len);
    try testing.expectApproxEqAbs(@as(f64, 120), pdf_metadata.pages[0].crop.width(), 0.001);
    try testing.expectApproxEqAbs(@as(f64, 60), pdf_metadata.pages[0].crop.height(), 0.001);
    try testing.expectEqual(@as(f64, 1), pdf_metadata.pages[0].user_unit);
    try testing.expect(!pdf_metadata.encrypted);
    try testing.expect(!pdf_metadata.has_javascript);

    var catalog = try builder.take(testing.allocator);
    defer catalog.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), catalog.entries.len);
    for (catalog.entries[1..], catalog.entries[0 .. catalog.entries.len - 1]) |current, previous| {
        try testing.expect(std.mem.order(u8, &previous.id, &current.id) == .lt);
    }
}

test "resource compiler resolves SVG dimensions from lengths and view boxes" {
    const root = ".test-tmp/render-svg-dimensions";
    const path = root ++ "/shape.svg";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);

    for ([_]struct { source: []const u8, width: f64, height: f64 }{
        .{ .source = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"640px\" height=\"360\"/>", .width = 640, .height = 360 },
        .{ .source = "<?xml version=\"1.0\"?><svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 256\"/>", .width = 512, .height = 256 },
    }) |case| {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = case.source });
        var builder = render_resources.Builder{};
        defer builder.deinit(testing.allocator);
        const id = try builder.addPath(testing.allocator, testing.io, .svg, path);
        const resource = builder.get(testing.io, id) orelse return error.MissingRenderResource;
        try testing.expectApproxEqAbs(case.width, resource.metadata.svg.width, 0.001);
        try testing.expectApproxEqAbs(case.height, resource.metadata.svg.height, 0.001);
    }
}

test "resource compiler shares one in-flight load across workers" {
    const root = ".test-tmp/render-resources-concurrent";
    const svg_path = root ++ "/shape.svg";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = svg_path,
        .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"80\" height=\"40\"><rect width=\"80\" height=\"40\"/></svg>",
        .flags = .{ .truncate = true },
    });

    var builder = render_resources.Builder{};
    defer builder.deinit(std.heap.c_allocator);
    var work = ConcurrentResourceAdd{ .builder = &builder, .io = testing.io, .path = svg_path };
    var threads: [work.results.len]std.Thread = undefined;
    var started: usize = 0;
    errdefer for (threads[0..started]) |thread| thread.join();
    while (started < threads.len) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, ConcurrentResourceAdd.run, .{ &work, started });
    }
    for (threads) |thread| thread.join();

    for (work.errors) |err| try testing.expect(err == null);
    const expected = work.results[0] orelse return error.MissingRenderResource;
    for (work.results[1..]) |result| try testing.expectEqual(expected, result orelse return error.MissingRenderResource);
    try testing.expectEqual(@as(usize, 1), builder.entries.items.len);
    try testing.expectEqual(@as(usize, 1), builder.sources.items.len);
}

test "font source cache reloads changed files across builders" {
    const root = ".test-tmp/render-font-source-cache";
    const font_path = root ++ "/font.otf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    const source = "synthetic font bytes for cache reload";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = font_path, .data = source, .flags = .{ .truncate = true } });

    var cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const first = blk: {
        var builder = render_resources.Builder{ .cache = &cache };
        defer builder.deinit(testing.allocator);
        break :blk try builder.addPath(testing.allocator, testing.io, .font, font_path);
    };
    const second = blk: {
        var builder = render_resources.Builder{ .cache = &cache };
        defer builder.deinit(testing.allocator);
        break :blk try builder.addPath(testing.allocator, testing.io, .font, font_path);
    };
    try testing.expectEqual(first, second);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = font_path, .data = source[0 .. source.len - 1], .flags = .{ .truncate = true } });
    const changed = blk: {
        var builder = render_resources.Builder{ .cache = &cache };
        defer builder.deinit(testing.allocator);
        break :blk try builder.addPath(testing.allocator, testing.io, .font, font_path);
    };
    try testing.expect(!std.mem.eql(u8, &first, &changed));
}

test "source cache teardown keeps builder resources alive" {
    const root = ".test-tmp/render-source-cache-lifetime";
    const svg_path = root ++ "/shape.svg";
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"80\" height=\"40\"><rect width=\"80\" height=\"40\"/></svg>";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg_path, .data = svg, .flags = .{ .truncate = true } });

    var cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    var cache_live = true;
    defer if (cache_live) cache.deinit();
    var builder = render_resources.Builder{ .cache = &cache };
    defer builder.deinit(testing.allocator);
    const resource_id = try builder.addPath(testing.allocator, testing.io, .svg, svg_path);
    cache.deinit();
    cache_live = false;

    const resource = builder.get(testing.io, resource_id) orelse return error.MissingRenderResource;
    try testing.expectEqualStrings(svg, resource.bytes);
    try testing.expectEqualStrings("shape.svg", resource.name);
}

test "source cache invalidates an atomic replacement with preserved size and mtime" {
    const root = ".test-tmp/render-source-cache-atomic-replacement";
    const font_path = root ++ "/font.ttf";
    const replacement_path = root ++ "/replacement.ttf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = font_path, .data = "font-a", .flags = .{ .truncate = true } });

    var original_file = try std.Io.Dir.cwd().openFile(testing.io, font_path, .{});
    const original_stat = try original_file.stat(testing.io);
    original_file.close(testing.io);
    var cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const first_fingerprint = try cache.fileFingerprint(font_path);
    const first_id = blk: {
        var builder = render_resources.Builder{ .cache = &cache };
        defer builder.deinit(testing.allocator);
        break :blk try builder.addPath(testing.allocator, testing.io, .font, font_path);
    };

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = replacement_path, .data = "font-b", .flags = .{ .truncate = true } });
    try std.Io.Dir.cwd().setTimestamps(testing.io, replacement_path, .{
        .modify_timestamp = .{ .new = original_stat.mtime },
    });
    try std.Io.Dir.cwd().rename(replacement_path, std.Io.Dir.cwd(), font_path, testing.io);
    var replaced_file = try std.Io.Dir.cwd().openFile(testing.io, font_path, .{});
    const replaced_stat = try replaced_file.stat(testing.io);
    replaced_file.close(testing.io);
    try testing.expectEqual(original_stat.size, replaced_stat.size);
    try testing.expectEqual(original_stat.mtime.nanoseconds, replaced_stat.mtime.nanoseconds);
    try testing.expect(original_stat.inode != replaced_stat.inode);

    const changed_fingerprint = try cache.fileFingerprint(font_path);
    try testing.expect(first_fingerprint.digest != changed_fingerprint.digest);
    const changed_id = blk: {
        var builder = render_resources.Builder{ .cache = &cache };
        defer builder.deinit(testing.allocator);
        break :blk try builder.addPath(testing.allocator, testing.io, .font, font_path);
    };
    try testing.expect(!std.mem.eql(u8, &first_id, &changed_id));
}

test "page cache misses when a dependent resource changes under the same page key" {
    const root = ".test-tmp/render-page-cache-resource-change";
    const svg_path = root ++ "/shape.svg";
    const replacement_path = root ++ "/replacement.svg";
    const first_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"4\"><rect fill=\"red\"/></svg>";
    const second_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"4\"><rect fill=\"tan\"/></svg>";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg_path, .data = first_svg, .flags = .{ .truncate = true } });
    var original_file = try std.Io.Dir.cwd().openFile(testing.io, svg_path, .{});
    const original_stat = try original_file.stat(testing.io);
    original_file.close(testing.io);

    var source_cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    defer source_cache.deinit();
    var source_builder = render_resources.Builder{ .cache = &source_cache };
    defer source_builder.deinit(testing.allocator);
    const resource_id = try source_builder.addPath(testing.allocator, testing.io, .svg, svg_path);
    const source_dependencies = try source_builder.sourceDependencies(testing.allocator, testing.io);
    defer render_resources.deinitSourceDependencies(testing.allocator, source_dependencies);
    var source_graph = try source_builder.take(testing.allocator);
    defer source_graph.deinit(testing.allocator);
    const font_catalog = render.FontCatalog{};
    var page = render.Page{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    defer page.deinit(testing.allocator);
    try page.appendSvg(
        testing.allocator,
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        resource_id,
        null,
    );
    var page_cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer page_cache.deinit();
    try testing.expect(try page_cache.put(42, testing.allocator, &page, &source_graph, source_dependencies, &font_catalog));

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = replacement_path, .data = second_svg, .flags = .{ .truncate = true } });
    try std.Io.Dir.cwd().setTimestamps(testing.io, replacement_path, .{
        .modify_timestamp = .{ .new = original_stat.mtime },
    });
    try std.Io.Dir.cwd().rename(replacement_path, std.Io.Dir.cwd(), svg_path, testing.io);

    var resources = render_resources.Builder{ .cache = &source_cache };
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try testing.expect((try page_cache.materialize(42, testing.allocator, testing.io, &resources, &fonts)) == null);
    try testing.expect((try page_cache.materialize(42, testing.allocator, testing.io, &resources, &fonts)) == null);
}

test "source cache bounds paths without invalidating builder resources" {
    const root = ".test-tmp/render-source-cache-bound";
    const font = "synthetic font bytes";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);

    var cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var builder = render_resources.Builder{ .cache = &cache };
    defer builder.deinit(testing.allocator);
    var first_id: ?render.ResourceId = null;
    for (0..257) |index| {
        const path = try std.fmt.allocPrint(testing.allocator, "{s}/font-{d}.ttf", .{ root, index });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = font, .flags = .{ .truncate = true } });
        const resource_id = try builder.addPath(testing.allocator, testing.io, .font, path);
        if (first_id == null) first_id = resource_id;
    }

    try testing.expect(cache.sources.items.len < 257);
    const resource = builder.get(testing.io, first_id orelse return error.MissingRenderResource) orelse
        return error.MissingRenderResource;
    try testing.expectEqualStrings(font, resource.bytes);
}

const ResourceReadProbe = struct {
    pause_next: std.atomic.Value(bool) = .init(false),
    paused: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    reads: std.atomic.Value(usize) = .init(0),

    var active: *ResourceReadProbe = undefined;

    fn read(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        const probe = active;
        if (offset == 0) _ = probe.reads.fetchAdd(1, .monotonic);
        if (probe.pause_next.swap(false, .acq_rel)) {
            probe.paused.store(true, .release);
            while (!probe.released.load(.acquire)) try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        return testing.io.vtable.fileReadPositional(userdata, file, data, offset);
    }
};

const ResourceMetadataProbe = struct {
    opens: usize = 0,
    stats: usize = 0,

    var active: *ResourceMetadataProbe = undefined;

    fn open(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        active.opens += 1;
        return testing.io.vtable.dirOpenFile(userdata, dir, path, options);
    }

    fn stat(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        active.stats += 1;
        return testing.io.vtable.dirStatFile(userdata, dir, path, options);
    }
};

test "source cache: metadata hits avoid opening files and follow replaced symlinks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "first", .data = "first" });
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "second", .data = "second" });
    try temporary.dir.symLink(testing.io, "first", "link", .{});
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/link", .{temporary.sub_path});
    defer testing.allocator.free(path);
    var probe = ResourceMetadataProbe{};
    ResourceMetadataProbe.active = &probe;
    var vtable = testing.io.vtable.*;
    vtable.dirOpenFile = ResourceMetadataProbe.open;
    vtable.dirStatFile = ResourceMetadataProbe.stat;
    var cache = render_resources.SourceCache.init(testing.allocator, .{ .userdata = testing.io.userdata, .vtable = &vtable });
    defer cache.deinit();
    const first = try cache.fileFingerprint(path);
    const opens = probe.opens;
    const stats = probe.stats;
    try testing.expectEqualDeep(first, try cache.fileFingerprint(path));
    try testing.expectEqual(opens, probe.opens);
    try testing.expect(probe.stats > stats);
    try temporary.dir.deleteFile(testing.io, "link");
    try temporary.dir.symLink(testing.io, "second", "link", .{});
    try testing.expect(first.digest != (try cache.fileFingerprint(path)).digest);
    try temporary.dir.deleteFile(testing.io, "second");
    const missing_opens = probe.opens;
    try testing.expect(!(try cache.fileFingerprint(path)).present);
    try testing.expectEqual(missing_opens, probe.opens);
}

const SourceCacheWork = struct {
    cache: *render_resources.SourceCache,
    path: []const u8,
    fingerprint: bool,
    finished: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    digest: u64 = 0,

    fn run(self: *SourceCacheWork) void {
        defer self.finished.store(true, .release);
        self.load() catch |err| {
            self.failure = err;
        };
    }

    fn load(self: *SourceCacheWork) !void {
        if (self.fingerprint) {
            self.digest = (try self.cache.fileFingerprint(self.path)).digest;
        } else {
            var builder = render_resources.Builder{ .cache = self.cache };
            defer builder.deinit(testing.allocator);
            const id = try builder.addPath(testing.allocator, self.cache.io, .font, self.path);
            self.digest = std.hash.Wyhash.hash(0, builder.get(self.cache.io, id).?.bytes);
        }
    }
};

fn waitForResourceFlag(flag: *const std.atomic.Value(bool)) !bool {
    for (0..1000) |_| {
        if (flag.load(.acquire)) return true;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    return flag.load(.acquire);
}

test "source cache: unrelated loads proceed while same-path callers share a blocked read" {
    const root = ".test-tmp/source-cache-independent-loads";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    for ([_][]const u8{ root ++ "/slow.ttf", root ++ "/fast.ttf" }) |path| {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "synthetic font bytes" });
    }
    for ([_]bool{ false, true }) |fingerprint| {
        var probe = ResourceReadProbe{ .pause_next = .init(true) };
        ResourceReadProbe.active = &probe;
        var vtable = testing.io.vtable.*;
        vtable.fileReadPositional = ResourceReadProbe.read;
        const io = std.Io{ .userdata = testing.io.userdata, .vtable = &vtable };
        var cache = render_resources.SourceCache.init(testing.allocator, io);
        defer cache.deinit();
        var slow = SourceCacheWork{ .cache = &cache, .path = root ++ "/slow.ttf", .fingerprint = fingerprint };
        var fast = SourceCacheWork{ .cache = &cache, .path = root ++ "/fast.ttf", .fingerprint = fingerprint };
        var same = SourceCacheWork{ .cache = &cache, .path = slow.path, .fingerprint = fingerprint };
        const slow_thread = try std.Thread.spawn(.{}, SourceCacheWork.run, .{&slow});
        var fast_thread: ?std.Thread = null;
        var same_thread: ?std.Thread = null;
        var joined = false;
        defer if (!joined) {
            probe.released.store(true, .release);
            slow_thread.join();
            if (fast_thread) |thread| thread.join();
            if (same_thread) |thread| thread.join();
        };
        try testing.expect(try waitForResourceFlag(&probe.paused));
        same_thread = try std.Thread.spawn(.{}, SourceCacheWork.run, .{&same});
        fast_thread = try std.Thread.spawn(.{}, SourceCacheWork.run, .{&fast});
        try testing.expect(try waitForResourceFlag(&fast.finished));
        try testing.expect(!same.finished.load(.acquire));
        probe.released.store(true, .release);
        slow_thread.join();
        fast_thread.?.join();
        same_thread.?.join();
        joined = true;
        try testing.expect(slow.failure == null and fast.failure == null and same.failure == null);
        try testing.expectEqual(@as(usize, 2), probe.reads.load(.monotonic));
        try testing.expectEqual(@as(u32, 0), cache.in_flight.count());
    }
}

test "source cache: fingerprints evict the least recently used path without flushing hot entries" {
    const root = ".test-tmp/source-cache-fingerprint-capacity";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    var probe = ResourceReadProbe{};
    ResourceReadProbe.active = &probe;
    var vtable = testing.io.vtable.*;
    vtable.fileReadPositional = ResourceReadProbe.read;
    var cache = render_resources.SourceCache.init(testing.allocator, .{ .userdata = testing.io.userdata, .vtable = &vtable });
    defer cache.deinit();
    var path_buffer: [160]u8 = undefined;
    for (0..4096) |index| {
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{d}", .{ root, index });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "fingerprint bytes" });
        _ = try cache.fileFingerprint(path);
    }
    try testing.expectEqual(@as(usize, 4096), probe.reads.load(.monotonic));
    _ = try cache.fileFingerprint(root ++ "/0");
    for (4096..4112) |index| {
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{d}", .{ root, index });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "fingerprint bytes" });
        _ = try cache.fileFingerprint(path);
        _ = try cache.fileFingerprint(root ++ "/0");
        try testing.expectEqual(@as(usize, 4096), cache.fingerprints.items.len);
        try testing.expectEqual(@as(u32, 4096), cache.fingerprint_indexes.count());
    }
    try testing.expectEqual(@as(usize, 4112), probe.reads.load(.monotonic));
    try testing.expect(!cache.fingerprint_indexes.contains(root ++ "/1"));
    try testing.expect(cache.fingerprint_indexes.contains(root ++ "/0"));
    _ = try cache.fileFingerprint(root ++ "/1");
    try testing.expectEqual(@as(usize, 4113), probe.reads.load(.monotonic));
    _ = try cache.fileFingerprint(root ++ "/0");
    try testing.expectEqual(@as(usize, 4113), probe.reads.load(.monotonic));
}

test "source cache: atomic replacement during a read publishes the current generation" {
    const root = ".test-tmp/source-cache-replacement-during-read";
    const path = root ++ "/font.ttf";
    const replacement = root ++ "/replacement.ttf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    for ([_]bool{ false, true }) |fingerprint| {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "old generation" });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = replacement, .data = "new generation" });
        var probe = ResourceReadProbe{ .pause_next = .init(true) };
        ResourceReadProbe.active = &probe;
        var vtable = testing.io.vtable.*;
        vtable.fileReadPositional = ResourceReadProbe.read;
        var cache = render_resources.SourceCache.init(testing.allocator, .{ .userdata = testing.io.userdata, .vtable = &vtable });
        defer cache.deinit();
        var work = SourceCacheWork{ .cache = &cache, .path = path, .fingerprint = fingerprint };
        const thread = try std.Thread.spawn(.{}, SourceCacheWork.run, .{&work});
        var joined = false;
        defer if (!joined) {
            probe.released.store(true, .release);
            thread.join();
        };
        try testing.expect(try waitForResourceFlag(&probe.paused));
        try std.Io.Dir.cwd().rename(replacement, std.Io.Dir.cwd(), path, testing.io);
        probe.released.store(true, .release);
        thread.join();
        joined = true;
        try testing.expect(work.failure == null);
        try testing.expectEqual(std.hash.Wyhash.hash(0, "new generation"), work.digest);
        const reads = probe.reads.load(.monotonic);
        try work.load();
        try testing.expectEqual(std.hash.Wyhash.hash(0, "new generation"), work.digest);
        try testing.expectEqual(reads, probe.reads.load(.monotonic));
    }
}

fn inspectSourceCacheAllocations(allocator: std.mem.Allocator, path: []const u8) !void {
    var cache = render_resources.SourceCache.init(allocator, testing.io);
    defer cache.deinit();
    _ = try cache.fileFingerprint(path);
    var builder = render_resources.Builder{ .cache = &cache };
    defer builder.deinit(allocator);
    _ = try builder.addPath(allocator, testing.io, .font, path);
}

test "source cache: failed publication releases in-flight claims and partial storage" {
    const root = ".test-tmp/source-cache-allocation-failure";
    const path = root ++ "/font.ttf";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "synthetic font bytes" });
    try allocation_testing.checkAllAllocationFailures(testing.allocator, inspectSourceCacheAllocations, .{path});
}

test "page cache keeps materialized content alive across eviction" {
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    var cache_live = true;
    defer if (cache_live) cache.deinit();
    const resource_graph = render.ResourceGraph{};
    const font_catalog = render.FontCatalog{};

    var source = render.Page{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    defer source.deinit(testing.allocator);
    try appendSolidRect(
        &source,
        testing.allocator,
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .{ .r = 1, .g = 0, .b = 0 },
    );
    try source.appendLink(testing.allocator, .destination, "target", .{ .x = 10, .y = 20, .width = 30, .height = 40 });
    try source.appendDestination(testing.allocator, "target", .{ .x = 10, .y = 20 });
    try testing.expect(try cache.put(1, testing.allocator, &source, &resource_graph, &.{}, &font_catalog));

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var first = (try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer first.deinit(testing.allocator);
    var second = (try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer second.deinit(testing.allocator);
    first.items.items[0].vector_path.header.opacity = 0.25;
    try testing.expectEqual(@as(f64, 1), second.items.items[0].vector_path.header.opacity);

    for (2..258) |key| {
        var page = render.Page{ .page_id = @intCast(key), .index = key - 1, .width = 320, .height = 180 };
        defer page.deinit(testing.allocator);
        try appendSolidRect(
            &page,
            testing.allocator,
            @intCast(key),
            .{ .x = 0, .y = 0, .width = 1, .height = 1 },
            .{ .r = 0, .g = 0, .b = 0 },
        );
        try testing.expect(try cache.put(@intCast(key), testing.allocator, &page, &resource_graph, &.{}, &font_catalog));
    }
    cache.deinit();
    cache_live = false;

    try testing.expectEqualStrings("target", first.links()[0].target);
    try testing.expectEqualStrings("target", second.destinations()[0].name);
    try testing.expectEqual(@as(f64, 0.25), first.items.items[0].vector_path.header.opacity);
    try testing.expectEqual(@as(f64, 1), second.items.items[0].vector_path.header.opacity);
}

test "page cache evicts the least recently used page" {
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const resource_graph = render.ResourceGraph{};
    const font_catalog = render.FontCatalog{};

    for (1..257) |key| {
        var page = render.Page{ .page_id = @intCast(key), .index = key - 1, .width = 320, .height = 180 };
        defer page.deinit(testing.allocator);
        try testing.expect(try cache.put(@intCast(key), testing.allocator, &page, &resource_graph, &.{}, &font_catalog));
    }

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var refreshed = (try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer refreshed.deinit(testing.allocator);

    var newest = render.Page{ .page_id = 257, .index = 256, .width = 320, .height = 180 };
    defer newest.deinit(testing.allocator);
    try testing.expect(try cache.put(257, testing.allocator, &newest, &resource_graph, &.{}, &font_catalog));

    try testing.expect((try cache.materialize(2, testing.allocator, testing.io, &resources, &fonts)) == null);
    var retained = (try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer retained.deinit(testing.allocator);
}

test "page cache retains a complete document beyond its baseline entry count" {
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    cache.beginDocument(257);
    const resource_graph = render.ResourceGraph{};
    const font_catalog = render.FontCatalog{};

    for (1..258) |key| {
        var page = render.Page{ .page_id = @intCast(key), .index = key - 1, .width = 320, .height = 180 };
        defer page.deinit(testing.allocator);
        try testing.expect(try cache.put(@intCast(key), testing.allocator, &page, &resource_graph, &.{}, &font_catalog));
    }

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    var first = (try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer first.deinit(testing.allocator);
    var last = (try cache.materialize(257, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer last.deinit(testing.allocator);
}

test "page cache resource survives source graph and cache teardown" {
    var source_graph = blk: {
        const bytes = try testing.allocator.dupe(u8, "cached raster bytes");
        errdefer testing.allocator.free(bytes);
        const entries = try testing.allocator.alloc(render.Resource, 1);
        errdefer testing.allocator.free(entries);
        const name = try testing.allocator.dupe(u8, "cached.bin");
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
            .identity_verified = true,
        };
        try entries[0].share(testing.allocator);
        break :blk render.ResourceGraph{ .entries = entries };
    };
    const resource_id = source_graph.entries[0].id;
    var source_graph_live = true;
    defer if (source_graph_live) source_graph.deinit(testing.allocator);

    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    var cache_live = true;
    defer if (cache_live) cache.deinit();
    var input_fonts = render.FontBuilder{};
    defer input_fonts.deinit(testing.allocator);
    _ = try input_fonts.add(testing.allocator, testing.io, .{
        .resource = resource_id,
        .face_index = 0,
        .family = "Cached font",
        .postscript_name = "CachedFont",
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
    var font_catalog = try input_fonts.take(testing.allocator);
    defer font_catalog.deinit(testing.allocator);
    var first_source_page = render.Page{ .page_id = 1, .index = 0, .width = 320, .height = 180 };
    defer first_source_page.deinit(testing.allocator);
    try first_source_page.appendRaster(
        testing.allocator,
        7,
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        resource_id,
    );
    try testing.expect(try cache.put(1, testing.allocator, &first_source_page, &source_graph, &.{}, &font_catalog));
    var second_source_page = render.Page{ .page_id = 2, .index = 1, .width = 320, .height = 180 };
    defer second_source_page.deinit(testing.allocator);
    try second_source_page.appendRaster(
        testing.allocator,
        8,
        .{ .x = 50, .y = 60, .width = 70, .height = 80 },
        resource_id,
    );
    try testing.expect(try cache.put(2, testing.allocator, &second_source_page, &source_graph, &.{}, &font_catalog));
    const empty_graph = render.ResourceGraph{};
    const empty_fonts = render.FontCatalog{};
    for (3..258) |key| {
        var page = render.Page{ .page_id = @intCast(key), .index = key - 1, .width = 320, .height = 180 };
        defer page.deinit(testing.allocator);
        try testing.expect(try cache.put(@intCast(key), testing.allocator, &page, &empty_graph, &.{}, &empty_fonts));
    }
    source_graph.deinit(testing.allocator);
    source_graph_live = false;

    var resources = render_resources.Builder{};
    defer resources.deinit(testing.allocator);
    var fonts = render.FontBuilder{};
    defer fonts.deinit(testing.allocator);
    try testing.expect((try cache.materialize(1, testing.allocator, testing.io, &resources, &fonts)) == null);
    var materialized = (try cache.materialize(2, testing.allocator, testing.io, &resources, &fonts)) orelse
        return error.MissingCachedPage;
    defer materialized.deinit(testing.allocator);
    cache.deinit();
    cache_live = false;

    var retained_graph = try resources.take(testing.allocator);
    defer retained_graph.deinit(testing.allocator);
    const retained_resource = retained_graph.find(resource_id) orelse return error.MissingRenderResource;
    try testing.expectEqualStrings("cached raster bytes", retained_resource.bytes);
    try testing.expectEqual(resource_id, materialized.items.items[0].raster.resource);
    var retained_fonts = try fonts.take(testing.allocator);
    defer retained_fonts.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), retained_fonts.instances.len);
    try testing.expectEqualStrings("Cached font", retained_fonts.instances[0].family);
}

test "document font environment rejects changes between layout and compilation" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const prepared_pages = core.prepared.PreparedPages{ .pages = &.{} };

    const font_environment = try render_compile.acquireFontEnvironment();
    try render_compile.validateFontEnvironment(font_environment);
    try render_compile.refreshAndValidateFontEnvironment(font_environment);

    var seed_shape = std.mem.zeroes(native_text.SsTextShape);
    try testing.expectEqual(@as(c_int, 0), native_text.ss_text_shape(
        "font environment seed",
        "sans-serif",
        400,
        0,
        4,
        16,
        320,
        0,
        &seed_shape,
    ));
    defer native_text.ss_text_shape_free(&seed_shape);
    try testing.expect(seed_shape.run_count != 0);
    try testing.expect(seed_shape.runs[0].font_path != null);
    const font_path_ptr: [*:0]const u8 = @ptrCast(seed_shape.runs[0].font_path);
    const font_path = try testing.allocator.dupeSentinel(u8, std.mem.span(font_path_ptr), 0);
    defer testing.allocator.free(font_path);

    const generation_before_registration = native_text.ss_font_generation();
    try testing.expectEqual(@as(c_int, 0), native_text.ss_font_register(font_path.ptr));
    try testing.expect(native_text.ss_font_generation() > generation_before_registration);

    try testing.expectError(
        error.FontEnvironmentChanged,
        render_compile.validateFontEnvironment(font_environment),
    );
    try testing.expectError(
        error.FontEnvironmentChanged,
        render_compile.refreshAndValidateFontEnvironment(font_environment),
    );
    try testing.expectError(
        error.FontEnvironmentChanged,
        render_compile.LayoutMeasurementScope.init(
            testing.allocator,
            testing.io,
            &state,
            &prepared_pages,
            .{ .cache_dir = test_cache_dir, .font_environment = font_environment },
        ),
    );
    try testing.expectError(
        error.FontEnvironmentChanged,
        render_compile.compile(
            testing.allocator,
            testing.io,
            &state,
            &prepared_pages,
            try state_layout.document(),
            .{ .cache_dir = test_cache_dir, .artifact_preparation = .already_preloaded, .font_environment = font_environment },
        ),
    );
    try testing.expectError(
        error.FontEnvironmentChanged,
        render_compile.compile(
            testing.allocator,
            testing.io,
            &state,
            &prepared_pages,
            try state_layout.document(),
            .{ .cache_dir = test_cache_dir, .font_environment = font_environment },
        ),
    );
    try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
    for (state.diagnostics.entries.items) |diagnostic| {
        const message = switch (diagnostic.data) {
            .report => |data| data.message,
            else => return error.ExpectedFontEnvironmentDiagnostic,
        };
        try testing.expectEqualStrings("FontEnvironmentChanged", diagnostic.code());
        try testing.expect(std.mem.indexOf(u8, message, "retry after font installation or font-cache updates finish") != null);
    }
}

test "font environment refresh failures produce actionable diagnostics" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    try testing.expect(try render_compile.addFontEnvironmentDiagnostic(&state, error.FontEnvironmentRefreshFailed));
    try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
    const message = switch (state.diagnostics.entries.items[0].data) {
        .report => |data| data.message,
        else => return error.ExpectedFontEnvironmentDiagnostic,
    };
    try testing.expectEqualStrings("FontSetupFailed", state.diagnostics.entries.items[0].code());
    try testing.expect(std.mem.indexOf(u8, message, "fc-list") != null);
    try testing.expect(std.mem.indexOf(u8, message, "FONTCONFIG_FILE") != null);
    try testing.expect(std.mem.indexOf(u8, message, "FontEnvironmentRefreshFailed") == null);

    try testing.expect(try render_compile.addFontEnvironmentDiagnostic(&state, error.FontEnvironmentRefreshFailed));
    try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);

    try testing.expect(try render_compile.addFontEnvironmentDiagnostic(&state, error.PangoCreateFailed));
    try testing.expectEqual(@as(usize, 2), state.diagnostics.entries.items.len);
    const pango_message = switch (state.diagnostics.entries.items[1].data) {
        .report => |data| data.message,
        else => return error.ExpectedFontEnvironmentDiagnostic,
    };
    try testing.expectEqualStrings("TextLayoutUnavailable", state.diagnostics.entries.items[1].code());
    try testing.expect(std.mem.indexOf(u8, pango_message, "text layout data") != null);
    try testing.expect(std.mem.indexOf(u8, pango_message, "PangoCreateFailed") == null);

    try testing.expect(!(try render_compile.addFontEnvironmentDiagnostic(&state, error.IntentionalCompileFailure)));
    try testing.expectEqual(@as(usize, 2), state.diagnostics.entries.items.len);
}

test "font diagnostics identify prior failures by cause code" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    try state.addRenderDiagnostic(.@"error", null, null, null, .{
        .render_failed = .{
            .cause_code = .FontSetupFailed,
            .reason = try testing.allocator.dupe(u8, "a differently worded explanation"),
        },
    });
    try testing.expect(try render_compile.addFontEnvironmentDiagnostic(&state, error.FontEnvironmentRefreshFailed));
    try testing.expectEqual(@as(usize, 1), state.diagnostics.entries.items.len);
    var cloned = try state.diagnostics.entries.items[0].clone(testing.allocator);
    defer cloned.deinit(testing.allocator);
    try testing.expectEqual(core.catalog.Code.FontSetupFailed, cloned.data.render_failed.cause_code.?);
}

test "paragraph measurement and emission retain the same final-width glyph layout" {
    const examples = [_][]const u8{
        "one **two** three four five six",
        "before ==highlighted== ![star](fa:star) after",
        "a\u{a0}b e\u{301} \u{304b}\u{3099} \u{3042}\u{3044}\u{3001}\u{3046}",
        "left \u{633}\u{644}[\u{627}\u{645}](https://example.com) right",
        "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467} joined",
    };
    for (examples) |content| {
        for ([_]core.render_paint.HorizontalAlign{ .left, .center, .right }) |alignment| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            const page_id = try state.addPage("paragraph");
            const object_id = try document_testing.native(&state, page_id, "paragraph", .text, content);
            const object = state.getNode(object_id).?;
            (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 0, .width = 100, .height = 720 };
            var prepared = try core.prepared.prepare(testing.allocator, &state);
            defer prepared.deinit(testing.allocator);
            const paint = &prepared.pages[0].objects[0].render.content.text;
            paint.typography.horizontal_align = alignment;
            paint.typography.font.family = "DejaVu Sans";

            paint.typography.font_size = 24;
            paint.typography.line_height = 36;
            paint.wrap = true;
            var cache = render_text.Cache.init(testing.allocator, testing.io);
            defer cache.deinit();
            const environment = try render_compile.acquireFontEnvironment();
            var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment, .text_cache = &cache });
            defer scope.deinit();
            scope.measurements.persistent.clearRetainingCapacity();
            const provider = scope.provider();
            const measured = (try provider.measure(provider.context, try state_layout.work(), object, 100, .width_constrained)).?;
            try testing.expect(cache.paragraphs.entries.count() > 0);
            const retained_count = cache.paragraphs.entries.count();
            var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .text_cache = &cache, .font_environment = environment });
            defer ir.deinit(testing.allocator);
            try ir.validate();
            try testing.expectEqual(retained_count, cache.paragraphs.entries.count());
            var ink: ?render.Rect = null;
            var baseline: ?f64 = null;
            for (ir.pages[0].items.items) |item| {
                if (item.header().node_id != object_id) continue;
                const bounds = item.header().ink_bounds;
                if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
                if (item == .text and baseline == null) baseline = textBaseline(&item.text);
            }
            const expected = measured.ink_bounds.?;
            try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
            try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
            try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
            try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);
            try testing.expectApproxEqAbs(@as(f64, measured.first_baseline.?), baseline.?, 0.001);
        }
    }
}

test "text alignment positions each wrapped line inside its padded frame" {
    for ([_][]const u8{ "plain", "inline", "block" }) |parse_mode| {
        for ([_]core.LayoutMeasurementMode{ .natural, .width_constrained }) |mode| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var state_layout = LayoutFixture.init(&state);
            defer state_layout.deinit();
            const page_id = try state.addPage("text-alignment");
            const content = if (std.mem.eql(u8, parse_mode, "block")) "Several words wrap inside this narrow text frame.\n\nShort" else "Several words wrap inside this narrow text frame.\nShort";
            const object_id = try document_testing.native(&state, page_id, "aligned", .text, content);
            try document_testing.setPath(&state, object_id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = parse_mode } });
            try document_testing.setPath(&state, object_id, "box", &.{"padding_x"}, .{ .number = 12 });
            try document_testing.setPath(&state, object_id, "box", &.{"padding_y"}, .{ .number = 8 });
            (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 0, .width = 180, .height = 720 };
            var prepared = try core.prepared.prepare(testing.allocator, &state);
            defer prepared.deinit(testing.allocator);
            const paint = &prepared.pages[0].objects[0].render.content.text;
            try testing.expectEqual(core.render_paint.HorizontalAlign.left, paint.typography.horizontal_align);
            paint.typography.font.family = "DejaVu Sans";
            paint.typography.font_size = 24;
            paint.typography.line_height = 36;
            paint.wrap = mode != .natural;
            var page_cache = render_compile.PageCache.init(testing.allocator, testing.io);
            defer page_cache.deinit();
            const environment = try render_compile.acquireFontEnvironment();
            var previous_key: ?u64 = null;
            for ([_]core.render_paint.HorizontalAlign{ .left, .center, .right }) |alignment| {
                paint.typography.horizontal_align = alignment;
                var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
                defer scope.deinit();
                const provider = scope.provider();
                const measured = (try provider.measure(provider.context, try state_layout.work(), state.getNode(object_id).?, 180, mode)).?;
                if (previous_key) |key| try testing.expect(key != measured.cache_key);
                previous_key = measured.cache_key;
                const frame_width = if (mode == .natural) measured.width else 180;
                (try state_layout.frame(object_id)).width = frame_width;
                var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment, .page_cache = &page_cache });
                defer ir.deinit(testing.allocator);
                try ir.validate();
                var ink: ?render.Rect = null;
                var line_count: usize = 0;
                for (ir.pages[0].items.items) |item| {
                    if (item.header().node_id != object_id) continue;
                    const bounds = item.header().ink_bounds;
                    if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
                    if (item != .text) continue;
                    line_count += 1;
                    const slack = @max(@as(f64, frame_width - 24) - item.text.width, 0);
                    const expected_x = 12 + switch (alignment) {
                        .left => @as(f64, 0),
                        .center => slack / 2,
                        .right => slack,
                    };
                    try testing.expectApproxEqAbs(expected_x, item.text.x, 0.001);
                }
                try testing.expect(line_count >= if (mode == .natural) @as(usize, 2) else 3);
                const expected = measured.ink_bounds.?;
                try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
                try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
                try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
                try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);
            }
            try testing.expectEqual(@as(usize, 3), page_cache.entries.count());
        }
    }
}

test "markdown headings resolve independent text alignment and invalidate cached pages" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("heading-alignment");
    const object_id = try document_testing.native(&state, page_id, "heading", .text, "# Heading\n\nParagraph");
    try document_testing.setPath(&state, object_id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    try document_testing.setPath(&state, object_id, "align", &.{}, .{ .enum_case = .{ .enum_name = "Align", .case_name = "right" } });
    try document_testing.setPath(&state, object_id, "headings", &.{ "h1", "size" }, .{ .number = 24 });
    try document_testing.setPath(&state, object_id, "headings", &.{ "h1", "align" }, .{ .enum_case = .{ .enum_name = "Align", .case_name = "center" } });
    (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 0, .width = 400, .height = 720 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const paint = &prepared.pages[0].objects[0].render.content.text;
    try testing.expectEqual(core.render_paint.HorizontalAlign.right, paint.typography.horizontal_align);
    try testing.expectEqual(core.render_paint.HorizontalAlign.center, paint.forMarkdownHeading(1).typography.horizontal_align);
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    for ([_]core.render_paint.HorizontalAlign{ .center, .right }) |heading_align| {
        paint.headings[0].?.horizontal_align = heading_align;
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .page_cache = &cache });
        defer ir.deinit(testing.allocator);
        var text_count: usize = 0;
        for (ir.pages[0].items.items) |item| {
            if (item != .text) continue;
            const slack = 400 - item.text.width;
            const expected_x = if (text_count == 0 and heading_align == .center) slack / 2 else slack;
            try testing.expectApproxEqAbs(expected_x, item.text.x, 0.001);
            text_count += 1;
        }
        try testing.expectEqual(@as(usize, 2), text_count);
    }
    try testing.expectEqual(@as(usize, 2), cache.entries.count());
}

test "paint boundaries preserve contextual glyphs and visual positions" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("contextual");
    for ([_][]const u8{ "\u{633}\u{644}\u{627}\u{645}", "\u{633}\u{644}[\u{627}\u{645}](https://example.com)" }) |content| {
        const object_id = try document_testing.native(&state, page_id, "contextual", .text, content);
        (try state_layout.frame(object_id)).* = .{ .width = 500, .height = 720 };
    }
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    for (prepared.pages[0].objects) |*object| {
        object.render.content.text.typography.font.family = "DejaVu Sans";
        object.render.content.text.typography.font_size = 24;
    }
    var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1 });
    defer ir.deinit(testing.allocator);
    try ir.validate();
    const PositionedGlyph = struct { id: u32, x: f64, y: f64, advance: f64 };
    var plain = std.ArrayList(PositionedGlyph).empty;
    defer plain.deinit(testing.allocator);
    var styled = std.ArrayList(PositionedGlyph).empty;
    defer styled.deinit(testing.allocator);
    const first_node = prepared.pages[0].objects[0].node_id;
    for (ir.pages[0].items.items) |item| {
        if (item != .text) continue;
        const target = if (item.header().node_id == first_node) &plain else &styled;
        for (item.text.layout.runs) |run| {
            var x = item.text.x + run.x;
            for (item.text.layout.glyphs[run.glyph_range.start..run.glyph_range.end]) |glyph| {
                try target.append(testing.allocator, .{ .id = glyph.id, .x = x + glyph.offset_x, .y = textBaseline(&item.text) + glyph.offset_y, .advance = glyph.advance_x });
                x += glyph.advance_x;
            }
        }
    }
    try testing.expectEqual(@as(usize, 3), plain.items.len);
    try testing.expectEqualDeep(plain.items, styled.items);
}

test "Markdown highlight backgrounds wrap behind glyphs and inline icons without changing layout" {
    const scenarios = [_]struct { plain: []const u8, marked: []const u8, minimum_backgrounds: usize }{
        .{
            .plain = "Before several **bold** words ![star](fa:star) wrap onto multiple lines after.",
            .marked = "Before ==several **bold** words ![star](fa:star) wrap onto multiple lines== after.",
            .minimum_backgrounds = 3,
        },
        .{
            .plain = "\u{633}\u{644}\u{627}\u{645}",
            .marked = "\u{633}\u{644}==\u{627}\u{645}==",
            .minimum_backgrounds = 1,
        },
    };
    for (scenarios) |scenario| {
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var fixture = LayoutFixture.init(&state);
        defer fixture.deinit();
        const page_id = try state.addPage("highlight");
        for ([_][]const u8{ scenario.plain, scenario.marked }) |content| {
            const id = try document_testing.native(&state, page_id, "body", .text, content);
            (try fixture.frame(id)).* = .{ .width = 180, .height = 720 };
        }
        var prepared = try core.prepared.prepare(testing.allocator, &state);
        defer prepared.deinit(testing.allocator);
        const color = core.render_paint.Color{ .r = 1, .g = 0.9, .b = 0.4 };
        for (prepared.pages[0].objects) |*object| {
            const text = &object.render.content.text;
            text.typography.font.family = "DejaVu Sans";

            text.typography.font_size = 24;
            text.typography.line_height = 32;
            text.wrap = true;
            text.markdown.emphasis.highlight_fill = .solid(color);
        }
        const plain_id = prepared.pages[0].objects[0].node_id;
        const marked_id = prepared.pages[0].objects[1].node_id;
        const environment = try render_compile.acquireFontEnvironment();
        var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
        defer scope.deinit();
        scope.measurements.persistent.clearRetainingCapacity();
        const provider = scope.provider();
        const measured = (try provider.measure(provider.context, try fixture.work(), state.getNode(marked_id).?, 180, .width_constrained)).?;
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment });
        defer ir.deinit(testing.allocator);
        try ir.validate();
        const Glyph = struct { id: u32, x: f64, y: f64, advance: f64 };
        var plain_glyphs = std.ArrayList(Glyph).empty;
        defer plain_glyphs.deinit(testing.allocator);
        var marked_glyphs = std.ArrayList(Glyph).empty;
        defer marked_glyphs.deinit(testing.allocator);
        var backgrounds: usize = 0;
        var foreground_started = false;
        var ink: ?render.Rect = null;
        for (ir.pages[0].items.items) |item| {
            if (item.header().node_id != plain_id and item.header().node_id != marked_id) continue;
            const is_marked = item.header().node_id == marked_id;
            if (is_marked) {
                const bounds = item.header().ink_bounds;
                if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
            }
            if (solidRect(item)) |background| {
                try testing.expect(is_marked);
                try testing.expect(!foreground_started);
                try testing.expectEqualDeep(color, background.color);
                try testing.expectApproxEqAbs(@as(f64, 32), background.rect.height, 0.001);
                backgrounds += 1;
            }
            if (is_marked and (item == .text or item == .svg)) foreground_started = true;
            if (item != .text) continue;
            const target = if (item.header().node_id == plain_id) &plain_glyphs else &marked_glyphs;
            for (item.text.layout.runs) |run| {
                var x = item.text.x + run.x;
                for (item.text.layout.glyphs[run.glyph_range.start..run.glyph_range.end]) |glyph| {
                    try target.append(testing.allocator, .{ .id = glyph.id, .x = x + glyph.offset_x, .y = textBaseline(&item.text) + glyph.offset_y, .advance = glyph.advance_x });
                    x += glyph.advance_x;
                }
            }
        }
        try testing.expect(backgrounds >= scenario.minimum_backgrounds);
        try testing.expect(plain_glyphs.items.len > 0);
        try testing.expectEqualDeep(plain_glyphs.items, marked_glyphs.items);
        const expected = measured.ink_bounds.?;
        try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);

        prepared.pages[0].objects[1].render.content.text.markdown.emphasis.highlight_fill = .{};
        const without_background = (try provider.measure(provider.context, try fixture.work(), state.getNode(marked_id).?, 180, .width_constrained)).?;
        try testing.expect(measured.cache_key != without_background.cache_key);
        try testing.expectEqual(measured.logicalBounds(), without_background.logicalBounds());
        var disabled = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment });
        defer disabled.deinit(testing.allocator);
        for (disabled.pages[0].items.items) |item| {
            if (item.header().node_id == marked_id) try testing.expect(solidRect(item) == null);
        }
    }
}

test "inline code colors preserve wrapping and explicit highlights override its background" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var fixture = LayoutFixture.init(&state);
    defer fixture.deinit();
    const page_id = try state.addPage("inline-code");
    const content = "Before `left + right + value` after ==`marked`==.";
    for (0..2) |_| {
        const id = try document_testing.native(&state, page_id, "body", .text, content);
        (try fixture.frame(id)).* = .{ .width = 180, .height = 720 };
    }
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    const red = core.render_paint.Color{ .r = 0.7, .g = 0.2, .b = 0.3 };
    const gray = core.render_paint.Color{ .r = 0.95, .g = 0.95, .b = 0.95 };
    const yellow = core.render_paint.Color{ .r = 1, .g = 0.9, .b = 0.4 };
    for (prepared.pages[0].objects) |*object| {
        const paint = &object.render.content.text;
        paint.typography.font.family = "DejaVu Sans";
        paint.code.style.font.family = "DejaVu Sans Mono";
        paint.typography.font_size = 24;
        paint.typography.line_height = 32;
        paint.markdown.emphasis.highlight_fill = .{};
        paint.wrap = true;
    }
    const styled = &prepared.pages[0].objects[1].render.content.text;
    styled.markdown.emphasis.code_color = red;
    styled.markdown.emphasis.code_fill = .solid(gray);
    const plain_id = prepared.pages[0].objects[0].node_id;
    const styled_id = prepared.pages[0].objects[1].node_id;
    var cache = render_compile.PageCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    for ([_]?core.render_paint.Color{ null, yellow }) |highlight| {
        styled.markdown.emphasis.highlight_fill = if (highlight) |color| .solid(color) else .{};
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .page_cache = &cache });
        defer ir.deinit(testing.allocator);
        try ir.validate();
        const Glyph = struct { id: u32, x: f64, y: f64, advance: f64 };
        var plain_glyphs = std.ArrayList(Glyph).empty;
        defer plain_glyphs.deinit(testing.allocator);
        var styled_glyphs = std.ArrayList(Glyph).empty;
        defer styled_glyphs.deinit(testing.allocator);
        var gray_count: usize = 0;
        var yellow_count: usize = 0;
        var red_count: usize = 0;
        var body_count: usize = 0;
        for (ir.pages[0].items.items) |item| {
            if (item.header().node_id != plain_id and item.header().node_id != styled_id) continue;
            const is_styled = item.header().node_id == styled_id;
            if (solidRect(item)) |background| {
                try testing.expect(is_styled);
                if (std.meta.eql(background.color, gray)) gray_count += 1 else {
                    try testing.expectEqualDeep(yellow, background.color);
                    yellow_count += 1;
                }
            }
            if (item != .text) continue;
            if (is_styled) {
                if (std.meta.eql(item.text.color, red)) red_count += 1 else {
                    try testing.expectEqualDeep(styled.typography.color, item.text.color);
                    body_count += 1;
                }
            } else {
                try testing.expectEqual(plain_id, item.header().node_id);
                try testing.expectEqualDeep(styled.typography.color, item.text.color);
            }
            const target = if (is_styled) &styled_glyphs else &plain_glyphs;
            for (item.text.layout.runs) |run| {
                var x = item.text.x + run.x;
                for (item.text.layout.glyphs[run.glyph_range.start..run.glyph_range.end]) |glyph| {
                    try target.append(testing.allocator, .{ .id = glyph.id, .x = x + glyph.offset_x, .y = textBaseline(&item.text) + glyph.offset_y, .advance = glyph.advance_x });
                    x += glyph.advance_x;
                }
            }
        }
        try testing.expect(gray_count >= 2);
        try testing.expectEqual(@as(usize, if (highlight == null) 0 else 1), yellow_count);
        try testing.expect(red_count > 0 and body_count > 0);
        try testing.expect(plain_glyphs.items.len > 0);
        try testing.expectEqualDeep(plain_glyphs.items, styled_glyphs.items);
    }
    try testing.expectEqual(@as(usize, 2), cache.entries.count());
}

test "Markdown code line backgrounds cover source rows without changing glyphs or syntax colors" {
    for ([_][]const u8{ "zig", "unknown", "" }) |language| {
        const body = "\nconst message = \"A long source line keeps its original line number and extends beyond the narrow frame\";\n\nreturn message;\n\n";
        const plain = try std.fmt.allocPrint(testing.allocator, "```{s}\n{s}```", .{ language, body });
        defer testing.allocator.free(plain);
        const marked = try std.fmt.allocPrint(testing.allocator, "```{s} {{5,1-2,2,4}}\n{s}```", .{ language, body });
        defer testing.allocator.free(marked);
        var state = try initEmptyDocumentState();
        defer state.deinit();
        var fixture = LayoutFixture.init(&state);
        defer fixture.deinit();
        const page_id = try state.addPage("code-line-highlights");
        for ([_][]const u8{ plain, marked }) |content| {
            const id = try document_testing.native(&state, page_id, "code", .text, content);
            try document_testing.setPath(&state, id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
            (try fixture.frame(id)).* = .{ .width = 180, .height = 720 };
        }
        var prepared = try core.prepared.prepare(testing.allocator, &state);
        defer prepared.deinit(testing.allocator);
        const color = core.render_paint.Color{ .r = 1, .g = 0.9, .b = 0.4 };
        for (prepared.pages[0].objects) |*object| {
            const paint = &object.render.content.text;
            paint.code.style.font.family = "DejaVu Sans Mono";
            paint.code.style.font_size = 18;
            paint.code.style.line_height = 26;
            paint.code.chrome.pad_x = 10;
            paint.code.chrome.pad_y = 8;
            paint.code.style.line_highlight_fill = .solid(color);
        }
        const plain_id = prepared.pages[0].objects[0].node_id;
        const marked_id = prepared.pages[0].objects[1].node_id;
        const environment = try render_compile.acquireFontEnvironment();
        var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
        defer scope.deinit();
        scope.measurements.persistent.clearRetainingCapacity();
        const provider = scope.provider();
        const measured = (try provider.measure(provider.context, try fixture.work(), state.getNode(marked_id).?, 180, .width_constrained)).?;
        const unmarked = (try provider.measure(provider.context, try fixture.work(), state.getNode(plain_id).?, 180, .width_constrained)).?;
        try testing.expectEqual(unmarked.logicalBounds(), measured.logicalBounds());
        try testing.expectApproxEqAbs(@as(f32, 5 * 26 + 2 * 8), measured.height, 0.001);
        var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment });
        defer ir.deinit(testing.allocator);
        try ir.validate();
        const Glyph = struct { id: u32, x: f64, y: f64, advance: f64, color: core.render_paint.Color };
        var plain_glyphs = std.ArrayList(Glyph).empty;
        defer plain_glyphs.deinit(testing.allocator);
        var marked_glyphs = std.ArrayList(Glyph).empty;
        defer marked_glyphs.deinit(testing.allocator);
        var backgrounds: usize = 0;
        var first_background: ?render.Rect = null;
        var foreground_started = false;
        var ink: ?render.Rect = null;
        for (ir.pages[0].items.items) |item| {
            if (item.header().node_id != plain_id and item.header().node_id != marked_id) continue;
            const is_marked = item.header().node_id == marked_id;
            if (is_marked) {
                const bounds = item.header().ink_bounds;
                if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
            }
            if (solidRect(item)) |background| {
                try testing.expect(is_marked);
                try testing.expect(!foreground_started);
                try testing.expectEqualDeep(color, background.color);
                const rect = background.rect;
                if (first_background == null) first_background = rect;
                const row_offsets = [_]f64{ 0, 1, 3, 4 };
                try testing.expect(backgrounds < row_offsets.len);
                try testing.expectApproxEqAbs(first_background.?.y + row_offsets[backgrounds] * 26, rect.y, 0.001);
                try testing.expectApproxEqAbs(@as(f64, 26), rect.height, 0.001);
                try testing.expect(rect.width > 160);
                try testing.expectApproxEqAbs(first_background.?.width, rect.width, 0.001);
                backgrounds += 1;
            }
            if (item != .text) continue;
            if (is_marked) foreground_started = true;
            const target = if (is_marked) &marked_glyphs else &plain_glyphs;
            for (item.text.layout.runs) |run| {
                var x = item.text.x + run.x;
                for (item.text.layout.glyphs[run.glyph_range.start..run.glyph_range.end]) |glyph| {
                    try target.append(testing.allocator, .{ .id = glyph.id, .x = x + glyph.offset_x, .y = textBaseline(&item.text) + glyph.offset_y, .advance = glyph.advance_x, .color = item.text.color });
                    x += glyph.advance_x;
                }
            }
        }
        try testing.expectEqual(@as(usize, 4), backgrounds);
        try testing.expect(plain_glyphs.items.len > 0);
        try testing.expectEqualDeep(plain_glyphs.items, marked_glyphs.items);
        const expected = measured.ink_bounds.?;
        try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
        try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);

        prepared.pages[0].objects[1].render.content.text.code.style.line_highlight_fill = .{};
        const disabled_measurement = (try provider.measure(provider.context, try fixture.work(), state.getNode(marked_id).?, 180, .width_constrained)).?;
        try testing.expect(measured.cache_key != disabled_measurement.cache_key);
        try testing.expectEqual(measured.logicalBounds(), disabled_measurement.logicalBounds());
        var disabled = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .font_environment = environment });
        defer disabled.deinit(testing.allocator);
        for (disabled.pages[0].items.items) |item| {
            if (item.header().node_id == marked_id) try testing.expect(solidRect(item) == null);
        }
    }
}

test "diff backgrounds cover full rows and wrapped lines without changing text geometry" {
    const content = "-removed text\n+added text that wraps across several visual lines in a narrow code block\n+\n context\n!changed text\n";
    const green = core.render_paint.Color{ .r = 0.8, .g = 1, .b = 0.8 };
    const red = core.render_paint.Color{ .r = 1, .g = 0.8, .b = 0.8 };
    const yellow = core.render_paint.Color{ .r = 1, .g = 1, .b = 0.8 };
    const blue = core.render_paint.Color{ .r = 0.8, .g = 0.8, .b = 1 };
    const options: render_compile.Options = .{
        .cache_dir = test_cache_dir,
        .jobs = 1,
        .font_environment = try render_compile.acquireFontEnvironment(),
        .highlight_languages = &.{.{ .name = @constCast("diff"), .parser = @constCast("diff"), .query = @constCast("builtin:diff") }},
    };
    for ([_]struct { markdown: bool, wrap: bool }{
        .{ .markdown = true, .wrap = false },
        .{ .markdown = false, .wrap = false },
        .{ .markdown = false, .wrap = true },
    }) |scenario| {
        for ([_]bool{ false, true }) |selected| {
            var state = try initEmptyDocumentState();
            defer state.deinit();
            var fixture = LayoutFixture.init(&state);
            defer fixture.deinit();
            const page_id = try state.addPage("diff-backgrounds");
            const source = try std.fmt.allocPrint(testing.allocator, "```diff{s}\n{s}```", .{ if (selected) " {2}" else "", content });
            defer testing.allocator.free(source);
            const id = try document_testing.native(&state, page_id, "diff", if (scenario.markdown) .text else .code, if (scenario.markdown) source else content);
            if (scenario.markdown) {
                try document_testing.setPath(&state, id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
            } else {
                try document_testing.setPath(&state, id, "content", &.{"language"}, .{ .string = "diff" });
                if (selected) try document_testing.setPath(&state, id, "content", &.{"highlight_lines"}, .{ .string = "2" });
            }
            (try fixture.frame(id)).* = .{ .width = 180, .height = 720 };
            var prepared = try core.prepared.prepare(testing.allocator, &state);
            defer prepared.deinit(testing.allocator);
            const paint = &prepared.pages[0].objects[0].render.content;
            const style = if (scenario.markdown) &paint.text.code.style else &paint.code.style;
            if (!scenario.markdown) paint.code.wrap = scenario.wrap;
            style.font.family = "DejaVu Sans Mono";
            style.font_size = 18;
            style.line_height = 26;
            style.backgrounds.set(.addition, green);
            style.backgrounds.set(.deletion, red);
            style.backgrounds.set(.change, yellow);
            style.line_highlight_fill = .solid(blue);
            var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = options.cache_dir, .highlight_languages = options.highlight_languages, .font_environment = options.font_environment.? });
            defer scope.deinit();
            const provider = scope.provider();
            const measured = (try provider.measure(provider.context, try fixture.work(), state.getNode(id).?, 180, .width_constrained)).?;
            var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), options);
            defer ir.deinit(testing.allocator);
            try ir.validate();
            var rectangles = std.ArrayList(render.Rect).empty;
            defer rectangles.deinit(testing.allocator);
            const expected_colors = [_]core.render_paint.Color{ red, if (selected) blue else green, green, yellow };
            for (ir.pages[0].items.items, 0..) |item, index| {
                if (item.header().node_id != id) continue;
                const background = solidRect(item) orelse continue;
                try testing.expect(rectangles.items.len < expected_colors.len);
                try testing.expectEqualDeep(expected_colors[rectangles.items.len], background.color);
                const rect = background.rect;
                try testing.expect(rect.width >= 156);
                try testing.expect(rect.height >= 26);
                for (ir.pages[0].items.items[0..index]) |previous| {
                    if (previous.header().node_id != id or previous != .text) continue;
                    const baseline = textBaseline(&previous.text);
                    try testing.expect(baseline < rect.y or baseline >= rect.y + rect.height);
                }
                try rectangles.append(testing.allocator, rect);
            }
            try testing.expectEqual(@as(usize, 4), rectangles.items.len);
            try testing.expectApproxEqAbs(rectangles.items[0].y + 26, rectangles.items[1].y, 0.001);
            if (scenario.wrap) try testing.expect(rectangles.items[1].height > 26);
            try testing.expectApproxEqAbs(rectangles.items[1].y + rectangles.items[1].height, rectangles.items[2].y, 0.001);
            try testing.expectApproxEqAbs(rectangles.items[2].y + 52, rectangles.items[3].y, 0.001);
            for (rectangles.items[1..]) |rect| try testing.expectApproxEqAbs(rectangles.items[0].width, rect.width, 0.001);

            style.backgrounds = .initFill(null);
            style.line_highlight_fill = .{};
            const disabled_measurement = (try provider.measure(provider.context, try fixture.work(), state.getNode(id).?, 180, .width_constrained)).?;
            try testing.expect(measured.cache_key != disabled_measurement.cache_key);
            try testing.expectEqual(measured.logicalBounds(), disabled_measurement.logicalBounds());
            var disabled = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try fixture.document(), options);
            defer disabled.deinit(testing.allocator);
            var enabled_index: usize = 0;
            var text_count: usize = 0;
            for (disabled.pages[0].items.items) |item| {
                if (item.header().node_id != id) continue;
                try testing.expect(solidRect(item) == null);
                if (item != .text) continue;
                while (ir.pages[0].items.items[enabled_index] != .text) enabled_index += 1;
                const enabled = ir.pages[0].items.items[enabled_index].text;
                try testing.expectEqual(enabled.x, item.text.x);
                try testing.expectEqual(enabled.y, item.text.y);
                try testing.expectEqualDeep(enabled.color, item.text.color);
                try testing.expectEqualDeep(enabled.layout.glyphs, item.text.layout.glyphs);
                enabled_index += 1;
                text_count += 1;
            }
            try testing.expect(text_count > 0);
        }
    }
}

test "inline math shares measured paragraph baselines with bidirectional text" {
    if (!try latexEngineAvailable(.pdflatex)) return error.SkipZigTest;
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("inline-math");
    const object_id = try document_testing.native(&state, page_id, "inline-math", .text, "\u{633}\u{644}\u{627}\u{645} $x^2$ \u{633}\u{644}\u{627}\u{645}");
    const object = state.getNode(object_id).?;
    (try state_layout.frame(object_id)).* = .{ .width = 250, .height = 720 };
    var prepared = try core.prepared.prepare(testing.allocator, &state);
    defer prepared.deinit(testing.allocator);
    prepared.pages[0].objects[0].render.content.text.typography.font.family = "DejaVu Sans";
    var cache = render_text.Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, &state, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment, .text_cache = &cache });
    defer scope.deinit();
    scope.measurements.persistent.clearRetainingCapacity();
    const provider = scope.provider();
    const measured = (try provider.measure(provider.context, try state_layout.work(), object, (try state_layout.frame(object_id)).*.width, .width_constrained)).?;
    const retained_count = cache.paragraphs.entries.count();
    var ir = try render_compile.compile(testing.allocator, testing.io, &state, &prepared, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .text_cache = &cache, .font_environment = environment });
    defer ir.deinit(testing.allocator);
    try ir.validate();
    try testing.expectEqual(retained_count, cache.paragraphs.entries.count());
    var ink: ?render.Rect = null;
    var math_count: usize = 0;
    for (ir.pages[0].items.items) |item| {
        if (item.header().node_id != object_id) continue;
        if (item == .latex) math_count += 1;
        const bounds = item.header().ink_bounds;
        if (bounds.width > 0 and bounds.height > 0) ink = if (ink) |previous| previous.unioned(bounds) else bounds;
    }
    try testing.expectEqual(@as(usize, 1), math_count);
    const expected = measured.ink_bounds.?;
    try testing.expectApproxEqAbs(@as(f64, expected.x), ink.?.x, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.y), ink.?.y, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.width), ink.?.width, 0.001);
    try testing.expectApproxEqAbs(@as(f64, expected.height), ink.?.height, 0.001);
}

test "retained table geometry matches emitted rows and text baselines" {
    try verifyTableGeometry("| Left | Right |\n| :--- | ---: |\n| _j_ | Several words wrap inside a narrow cell |\n| ![star](fa:star) | last |");
}

test "annotated table widths match emitted cell positions wrapping and alignment" {
    try verifyTableGeometry("| Left | Center | Right |\n| :---{60pt} | :---:{1fr} | ---:{2fr} |\n| _j_ | Several words wrap inside a narrow cell | 123 |\n| ![star](fa:star) | last | end |");
    try verifyTableGeometry("| Name | Value |\n| ---{auto} | ---:{1fr} |\n| Header | Remaining space |");
}

test "retained table geometry includes inline and display math when TeX is available" {
    if (!try latexEngineAvailable(.pdflatex)) return error.SkipZigTest;
    try verifyTableGeometry("| Text | Math |\n| --- | ---: |\n| before $x$ after | $$x^2 + y^2$$ |\n| last | row |");
}

fn verifyTableGeometry(source: []const u8) !void {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page_id = try state.addPage("retained-table");
    const object_id = try document_testing.native(&state, page_id, "table", .text, source);
    try document_testing.setPath(&state, object_id, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    (try state_layout.frame(object_id)).* = .{ .x = 0, .y = 360, .width = 280, .height = 360 };
    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);
    const prepared = &pages.pages[0].objects[0];
    const text = &prepared.render.content.text;
    text.typography.font.family = "DejaVu Serif";

    text.typography.font_size = 24;
    text.typography.line_height = 24;
    text.markdown.table.grid = .{ .color = .{ .r = 0, .g = 0, .b = 0 }, .width = 2 };
    text.markdown.table.cell_pad_x = 5;
    text.markdown.table.cell_pad_y = 7;
    const environment = try render_compile.acquireFontEnvironment();
    var cache = render_text.Cache.init(testing.allocator, testing.io);
    defer cache.deinit();
    var table = try render_compile.table.prepare(.{ .assets = .{ .allocator = testing.allocator, .io = testing.io, .asset_base_dir = ".", .cache_dir = test_cache_dir ++ "/artifacts/native" }, .text_cache = &cache, .latex_preamble = prepared.latex_preamble, .latex_engine = prepared.latex_engine }, prepared.markdownDocument().?.blocks.items[0].table.?, text.*, (try state_layout.frame(object_id)).*.width);
    defer table.deinit(testing.allocator);
    const shaped = cache.paragraphs.entries.count();
    var ir = try render_compile.compile(testing.allocator, testing.io, &state, &pages, try state_layout.document(), .{ .cache_dir = test_cache_dir, .jobs = 1, .text_cache = &cache, .font_environment = environment });
    defer ir.deinit(testing.allocator);
    try testing.expectEqual(shaped, cache.paragraphs.entries.count());
    var rectangles: usize = 0;
    var text_count: usize = 0;
    var table_top: f64 = 0;
    for (ir.pages[0].items.items) |item| {
        if (item.header().node_id != object_id) continue;
        // Cell grids are rectangles; text decorations are segments.
        if (item == .vector_path and item.vector_path.commands.len == 5) {
            const rect = item.vector_path.header.bounds;
            const row = table.rows[rectangles / table.columns];
            if (rectangles == 0) table_top = rect.y;
            try testing.expectApproxEqAbs(table_top + row.top, rect.y, 0.001);
            try testing.expectApproxEqAbs(@as(f64, row.height), rect.height, 0.001);
            const column_index = rectangles % table.columns;
            try testing.expectApproxEqAbs(@as(f64, table.column_widths[column_index]), rect.width, 0.001);
            var column_left: f64 = table.border_width * 0.5;
            for (table.column_widths[0..column_index]) |column_width| column_left += column_width;
            try testing.expectApproxEqAbs(column_left, rect.x, 0.001);
            rectangles += 1;
        } else if (item == .text) {
            if (text_count == 0) {
                const row = table.rows[0];
                const segment = row.cells[0].content.segments[0];
                const native = segment.content.paragraph.prepared.layout.native;
                try testing.expectApproxEqAbs(table_top + row.content_top + segment.top + native.lines[0].baseline_y, textBaseline(&item.text), 0.001);
            }
            text_count += 1;
        }
    }
    try testing.expectEqual(table.rows.len * table.columns, rectangles);
    try testing.expect(text_count > 0);
}

test "artifact preparation modes produce identical IR without caller text caches" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();
    const page = try state.addPage("preparation");
    const object = try document_testing.native(&state, page, "body", .text, "Prepared text");
    (try state_layout.frame(object)).* = .{ .x = 32, .y = 48, .width = 240, .height = 64 };
    var pages = try core.prepared.prepare(testing.allocator, &state);
    defer pages.deinit(testing.allocator);
    const environment = try render_compile.acquireFontEnvironment();
    try render_compile.preload(testing.allocator, testing.io, &state, &pages, .{
        .cache_dir = test_cache_dir,
    }, null);
    var prepared_ir = try render_compile.compile(testing.allocator, testing.io, &state, &pages, try state_layout.document(), .{
        .cache_dir = test_cache_dir,
        .artifact_preparation = .already_preloaded,
        .font_environment = environment,
        .jobs = 1,
    });
    defer prepared_ir.deinit(testing.allocator);
    var automatic_ir = try render_compile.compile(testing.allocator, testing.io, &state, &pages, try state_layout.document(), .{
        .cache_dir = test_cache_dir,
        .font_environment = environment,
        .jobs = 1,
    });
    defer automatic_ir.deinit(testing.allocator);
    try prepared_ir.validate();
    try automatic_ir.validate();
    try testing.expectEqualDeep(automatic_ir.fingerprint(), prepared_ir.fingerprint());
}

test "source cache: a valid fingerprint hit bypasses a same-path refresh claim" {
    const root = ".test-tmp/source-cache-hit-during-refresh";
    const path = root ++ "/input";
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "current generation" });
    var cache = render_resources.SourceCache.init(testing.allocator, testing.io);
    defer cache.deinit();
    const expected = try cache.fileFingerprint(path);
    // A refresh claim must not block an already validated cached generation.
    try cache.in_flight.put(testing.allocator, .{ .kind = null, .path = path }, {});
    var work = SourceCacheWork{ .cache = &cache, .path = path, .fingerprint = true };
    const thread = try std.Thread.spawn(.{}, SourceCacheWork.run, .{&work});
    var joined = false;
    defer if (!joined) {
        cache.mutex.lockUncancelable(cache.io);
        _ = cache.in_flight.remove(.{ .kind = null, .path = path });
        cache.ready.broadcast(cache.io);
        cache.mutex.unlock(cache.io);
        thread.join();
    };
    try testing.expect(try waitForResourceFlag(&work.finished));
    thread.join();
    joined = true;
    try testing.expect(work.failure == null);
    try testing.expectEqual(expected.digest, work.digest);
    try testing.expectEqual(@as(u32, 1), cache.in_flight.count());
    _ = cache.in_flight.remove(.{ .kind = null, .path = path });
}

const ConcurrentFallbackShape = struct {
    ready: std.atomic.Value(usize) = .init(0),
    released: std.atomic.Value(bool) = .init(false),
    digests: [8]u64 = @splat(0),
    failures: [8]?anyerror = @splat(null),
    weight: c_int,

    fn run(self: *ConcurrentFallbackShape, index: usize) void {
        _ = native_text.ss_text_measure_text("Initialize thread font map", "Sans", 400, 0, 4, 12);
        _ = self.ready.fetchAdd(1, .release);
        while (!self.released.load(.acquire)) std.atomic.spinLoopHint();
        self.digests[index] = self.shape() catch |err| {
            self.failures[index] = err;
            return;
        };
    }

    fn shape(self: *const ConcurrentFallbackShape) !u64 {
        var shape_result = std.mem.zeroes(native_text.SsTextShape);
        if (native_text.ss_text_shape("Concurrent fallback \xe6\xbc\xa2\xe5\xad\x97", "Droid Sans Fallback", self.weight, 0, 4, 48, 640, 0, &shape_result) != 0) return error.ShapeFailed;
        defer native_text.ss_text_shape_free(&shape_result);
        if (shape_result.run_count == 0) return error.MissingGlyphRuns;
        var hash = std.hash.Wyhash.init(0);
        for (shape_result.runs[0..shape_result.run_count]) |glyph_run| {
            if (glyph_run.font_family == null or glyph_run.font_path == null) return error.MissingFont;
            hash.update(std.mem.span(glyph_run.font_family));
            hash.update(std.mem.span(glyph_run.font_path));
        }
        return hash.final();
    }
};

test "text shaping keeps concurrent fallback results consistent across requested weights" {
    for ([_]c_int{ 700, 1000 }) |weight| {
        var work = ConcurrentFallbackShape{ .weight = weight };
        var threads: [8]std.Thread = undefined;
        var started: usize = 0;
        var joined = false;
        defer if (!joined) {
            work.released.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        };
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, ConcurrentFallbackShape.run, .{ &work, index });
            started += 1;
        }
        for (0..1000) |_| {
            if (work.ready.load(.acquire) == threads.len) break;
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqual(threads.len, work.ready.load(.acquire));
        work.released.store(true, .release);
        for (threads) |thread| thread.join();
        joined = true;
        for (work.failures, work.digests) |failure, digest| {
            try testing.expect(failure == null);
            try testing.expectEqual(work.digests[0], digest);
        }
        try testing.expectEqual(work.digests[0], try work.shape());
    }
}

fn markdownLayoutMeasurement(fixture: *LayoutFixture, node: *const core.Node) !core.LayoutMeasurement {
    var prepared = try core.prepared.prepare(testing.allocator, fixture.source);
    defer prepared.deinit(testing.allocator);
    const environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, fixture.source, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
    defer scope.deinit();
    var cache = core.layout.metrics.MeasurementCache.init(testing.allocator, scope.provider());
    defer cache.deinit();
    const workspace = try fixture.work();
    return .{
        .width = try core.layout.metrics.intrinsicWidth(workspace, node, &cache),
        .height = try core.layout.metrics.intrinsicHeight(workspace, node, workspace.frame(node.id).*, &cache),
    };
}

fn solveMarkdownLayout(fixture: *LayoutFixture) !void {
    var prepared = try core.prepared.prepare(testing.allocator, fixture.source);
    defer prepared.deinit(testing.allocator);
    const environment = try render_compile.acquireFontEnvironment();
    var scope = try render_compile.LayoutMeasurementScope.init(testing.allocator, testing.io, fixture.source, &prepared, .{ .cache_dir = test_cache_dir, .font_environment = environment });
    defer scope.deinit();
    try fixture.solve(null, .{ .measurement_provider = scope.provider(), .jobs = 1 }, false);
}

fn expectLayoutFloat(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, core.layout.graph.ConstraintTolerance);
}

test "Markdown measurement wraps CJK and emoji using rendered widths" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "✅ 最初のエラー報告までの時間が短縮できる");
    try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
    try document_testing.setPath(&state, object, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    try document_testing.setPath(&state, object, "font", &.{"family"}, .{ .string = "Helvetica" });
    try document_testing.setPath(&state, object, "font", &.{"weight"}, .{ .string = "700" });
    try document_testing.setField(&state, object, "size", .{ .string = "30" });
    try document_testing.setField(&state, object, "line_height", .{ .string = "31" });

    const node = state.getNode(object).?;
    try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "off" } });
    const measured_width = (try markdownLayoutMeasurement(&state_layout, node)).width;
    try testing.expect(measured_width > 1);
    try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
    (try state_layout.frame(object)).*.width = measured_width - 1;

    try expectLayoutFloat(62, (try markdownLayoutMeasurement(&state_layout, node)).height);
}

test "Markdown layout keeps CJK and emoji on one line when their measured width fits" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const object = try document_testing.native(&state, page, "body", .text, "✅ 最初のエラー報告までの時間が短縮できる");
    try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
    try document_testing.setPath(&state, object, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
    try document_testing.setPath(&state, object, "font", &.{"family"}, .{ .string = "Helvetica" });
    try document_testing.setPath(&state, object, "font", &.{"weight"}, .{ .string = "700" });
    try document_testing.setField(&state, object, "size", .{ .string = "30" });
    try document_testing.setField(&state, object, "line_height", .{ .string = "31" });

    const expected_width = (try markdownLayoutMeasurement(&state_layout, state.getNode(object).?)).width;
    try testing.expect(expected_width > 1);

    try solveMarkdownLayout(&state_layout);

    try expectLayoutFloat(expected_width, (try state_layout.frame(object)).*.width);
    try expectLayoutFloat(31, (try state_layout.frame(object)).*.height);
}

test "layout metrics include markdown quote padding" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const compact = try document_testing.native(&state, page, "compact", .text, "> Quoted paragraph");
    const padded = try document_testing.native(&state, page, "padded", .text, "> Quoted paragraph");
    for ([_]core.NodeId{ compact, padded }) |object| {
        try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
        try document_testing.setPath(&state, object, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
        try document_testing.setPath(&state, object, "font", &.{"family"}, .{ .string = "Helvetica" });
        try document_testing.setField(&state, object, "size", .{ .string = "20" });
        try document_testing.setField(&state, object, "line_height", .{ .string = "29" });
        try document_testing.setPath(&state, object, "markdown", &.{ "quote", "indent" }, .{ .number = 0 });
        try document_testing.setPath(&state, object, "markdown", &.{ "quote", "box", "padding_x" }, .{ .number = 0 });
        (try state_layout.frame(object)).*.width = 1000;
    }
    try document_testing.setPath(&state, compact, "markdown", &.{ "quote", "box", "padding_y" }, .{ .number = 0 });
    try document_testing.setPath(&state, padded, "markdown", &.{ "quote", "box", "padding_y" }, .{ .number = 12 });

    const compact_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(compact).?)).height;
    const padded_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(padded).?)).height;
    try expectLayoutFloat(24, padded_height - compact_height);
}

test "layout metrics wrap Markdown cells using annotated column widths" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const narrow = try document_testing.native(&state, page, "narrow", .text, "| Name | Value |\n| ---{75pt} | ---{1fr} |\n| Several words wrap inside the first column | 123 |");
    const wide = try document_testing.native(&state, page, "wide", .text, "| Name | Value |\n| ---{300pt} | ---{1fr} |\n| Several words wrap inside the first column | 123 |");
    for ([_]core.NodeId{ narrow, wide }) |object| {
        try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
        try document_testing.setPath(&state, object, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
        try document_testing.setPath(&state, object, "font", &.{"family"}, .{ .string = "Helvetica" });
        try document_testing.setField(&state, object, "size", .{ .string = "20" });
        try document_testing.setField(&state, object, "line_height", .{ .string = "24" });
        (try state_layout.frame(object)).*.width = 600;
    }
    const narrow_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(narrow).?)).height;
    const wide_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(wide).?)).height;
    try testing.expect(narrow_height > wide_height);
}

test "layout metrics use the markdown block gap after a heading" {
    var state = try initEmptyDocumentState();
    defer state.deinit();
    var state_layout = LayoutFixture.init(&state);
    defer state_layout.deinit();

    const page = try state.addPage("Page");
    const compact = try document_testing.native(&state, page, "compact", .text, "## Heading\n\nBody");
    const relaxed = try document_testing.native(&state, page, "relaxed", .text, "## Heading\n\nBody");
    for ([_]core.NodeId{ compact, relaxed }) |object| {
        try document_testing.setField(&state, object, "wrap", .{ .enum_case = .{ .enum_name = "WrapMode", .case_name = "on" } });
        try document_testing.setPath(&state, object, "content", &.{"markup"}, .{ .enum_case = .{ .enum_name = "TextMarkup", .case_name = "block" } });
        try document_testing.setPath(&state, object, "font", &.{"family"}, .{ .string = "Helvetica" });
        try document_testing.setField(&state, object, "size", .{ .string = "23" });
        try document_testing.setField(&state, object, "line_height", .{ .string = "31" });
        try document_testing.setPath(&state, object, "headings", &.{ "h2", "font", "family" }, .{ .string = "Helvetica" });
        try document_testing.setPath(&state, object, "headings", &.{ "h2", "size" }, .{ .number = 30 });
        try document_testing.setPath(&state, object, "headings", &.{ "h2", "line_height" }, .{ .number = 37 });
        // Standalone heading layout spacing must not override spacing inside a Markdown document.
        try document_testing.setPath(&state, object, "headings", &.{ "h2", "spacing_after" }, .{ .number = 97 });
        (try state_layout.frame(object)).*.width = 1000;
    }
    try document_testing.setPath(&state, compact, "markdown", &.{"block_gap"}, .{ .number = 8 });
    try document_testing.setPath(&state, relaxed, "markdown", &.{"block_gap"}, .{ .number = 20 });

    const compact_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(compact).?)).height;
    const relaxed_height = (try markdownLayoutMeasurement(&state_layout, state.getNode(relaxed).?)).height;
    try expectLayoutFloat(12, relaxed_height - compact_height);
}
