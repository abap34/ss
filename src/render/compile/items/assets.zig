//! Images, icons, PDF pages and LaTeX output: their natural sizes,
//! scaling and alignment inside an object's frame.
const std = @import("std");
const core = @import("core");
const render_ir = @import("render");
const artifacts = @import("../artifacts.zig");
const Color = core.render_paint.Color;
const Frame = core.Frame;
const HorizontalAlign = core.render_paint.HorizontalAlign;
const content_placement = core.placement;
const LatexPaint = core.render_paint.LatexPaint;
const items = @import("../items.zig");
const NativePdfError = items.NativePdfError;
const DrawContext = items.DrawContext;
const artifactContext = items.artifactContext;
const activeEmitter = items.activeEmitter;
const ObjectCommand = items.ObjectCommand;
const topOf = items.topOf;

pub const default_icon_size: f32 = 72;

pub fn isPdfAssetOp(command: *const ObjectCommand) bool {
    return command.render.kind() == .vector_asset and command.render.content.vector_asset.format == .pdf;
}

pub fn pdfAssetPlacement(ctx: *DrawContext, command: *const ObjectCommand, source: []const u8) !Frame {
    const content_frame = content_placement.contentFrame(command.frame, command.render);
    const size = try artifacts.pdfAssetSize(artifactContext(ctx), source, command.render.content.asset(), .pdf);
    return content_placement.fittedFrame(content_frame, scaledAssetSize(size, command.render.content.asset()), assetAlignment(command.render.content.asset()));
}

pub fn drawLatexCommand(ctx: *DrawContext, command: *const ObjectCommand, frame: Frame, latex: LatexPaint) !void {
    const asset = try artifacts.renderLatexToPdf(artifactContext(ctx), command.content, command.latex_preamble, command.latex_engine, command.latex_kind);
    defer ctx.allocator.free(asset.path);
    const scale = @max(@as(f32, 1), latex.min_height / asset.height) * latex.scale;
    const draw_frame = content_placement.fittedFrame(frame, .{ .width = asset.width * scale, .height = asset.height * scale }, latex.horizontal_align);
    try placeLatexPdf(ctx, draw_frame, asset.path, asset.page_index);
}

pub fn drawVectorAsset(ctx: *DrawContext, frame: Frame, content: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const is_pdf = asset != null and asset.?.format == .pdf;
    if (!is_pdf and core.fontawesome.parseSource(content) != null) {
        const icon = try artifacts.renderIconToSvg(artifactContext(ctx), content);
        defer ctx.allocator.free(icon.path);
        const fitted = content_placement.fittedFrame(frame, scaledAssetSize(.{ .width = default_icon_size, .height = default_icon_size }, asset), assetAlignment(asset));
        try drawSvgFrame(ctx, fitted, icon.path, if (asset) |paint| paint.tint else null);
        return;
    }
    const source = try artifacts.resolveAssetPath(artifactContext(ctx), content);
    defer ctx.allocator.free(source);
    const extension = std.fs.path.extension(source);
    if (!is_pdf and std.ascii.eqlIgnoreCase(extension, ".svg")) {
        try drawSvgNatural(ctx, frame, source, asset);
        return;
    }
    if (is_pdf) {
        const size = try artifacts.pdfAssetSize(artifactContext(ctx), source, asset, .pdf);
        const fitted = content_placement.fittedFrame(frame, scaledAssetSize(size, asset), assetAlignment(asset));
        const paint = asset.?;
        const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
        if (ctx.measurement_bounds) |bounds| {
            bounds.include(rect);
            if (!ctx.capture_measurement_content) return;
        }
        try activeEmitter(ctx).pdfPage(ctx.allocator, rect, source, paint.pdf_page - 1, paint.pdf_box, true);
        return;
    }
    return NativePdfError.UnsupportedAssetType;
}

pub fn drawRasterAsset(ctx: *DrawContext, frame: Frame, content: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const source = try artifacts.resolveAssetPath(artifactContext(ctx), content);
    defer ctx.allocator.free(source);
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(source), ".svg")) {
        try drawSvgNatural(ctx, frame, source, asset);
        return;
    }
    try drawRasterNatural(ctx, frame, source, asset);
}

fn drawRasterNatural(ctx: *DrawContext, frame: Frame, source: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const size = try artifacts.rasterAssetSize(artifactContext(ctx), source);
    const fitted = content_placement.fittedFrame(frame, scaledAssetSize(size, asset), assetAlignment(asset));
    const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).raster(ctx.allocator, rect, source);
}

fn drawSvgNatural(ctx: *DrawContext, frame: Frame, svg_path: []const u8, asset: ?core.render_paint.AssetPaint) !void {
    const svg = try artifacts.svgAsset(artifactContext(ctx), svg_path);
    const fitted = content_placement.fittedFrame(frame, scaledAssetSize(.{ .width = svg.width, .height = svg.height }, asset), assetAlignment(asset));
    const rect = render_ir.Rect{ .x = fitted.x, .y = topOf(fitted), .width = fitted.width, .height = fitted.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).svg(ctx.allocator, rect, svg_path, if (asset) |paint| paint.tint else null);
}

pub fn drawSvgFrameTinted(ctx: *DrawContext, frame: Frame, svg_path: []const u8, color: Color) !void {
    try drawSvgFrame(ctx, frame, svg_path, color);
}

fn drawSvgFrame(ctx: *DrawContext, frame: Frame, svg_path: []const u8, tint: ?Color) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).svg(ctx.allocator, rect, svg_path, tint);
}

pub fn placeLatexPdf(
    ctx: *DrawContext,
    frame: Frame,
    path: []const u8,
    page_index: usize,
) !void {
    const rect = render_ir.Rect{ .x = frame.x, .y = topOf(frame), .width = frame.width, .height = frame.height };
    if (ctx.measurement_bounds) |bounds| {
        bounds.include(rect);
        if (!ctx.capture_measurement_content) return;
    }
    try activeEmitter(ctx).latexPdf(ctx.allocator, rect, path, page_index);
}

pub const Size = artifacts.Size;

pub fn assetAlignment(asset: ?core.render_paint.AssetPaint) HorizontalAlign {
    return if (asset) |paint| paint.horizontal_align else .left;
}

fn assetScale(asset: ?core.render_paint.AssetPaint) f32 {
    if (asset) |paint| return paint.scale;
    return 1;
}

pub fn scaledAssetSize(size: Size, asset: ?core.render_paint.AssetPaint) Size {
    const scale = assetScale(asset);
    return .{
        .width = size.width * scale,
        .height = size.height * scale,
    };
}

fn fitLatexSize(source_width: f32, source_height: f32, max_width: f32, max_height: f32, latex: LatexPaint) Size {
    if (source_width <= 0 or source_height <= 0) return .{ .width = max_width, .height = max_height };
    return fitLatexObjectSize(source_width, source_height, max_width, max_height, latex);
}

fn fitLatexObjectSize(source_width: f32, source_height: f32, max_width: f32, max_height: f32, paint: LatexPaint) Size {
    const styled_height = @max(source_height * paint.scale, paint.min_height * paint.scale);
    const style_scale = styled_height / source_height;
    const styled_width = source_width * style_scale;
    const fit_scale = @min(@as(f32, 1.0), @min(max_width / styled_width, max_height / styled_height));
    return .{ .width = styled_width * fit_scale, .height = styled_height * fit_scale };
}
