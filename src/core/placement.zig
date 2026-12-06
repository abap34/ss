//! Where an object's content is drawn inside its solved frame. The renderer
//! draws with these functions and layout diagnostics check page overflow with
//! them, so a reported overflow describes what the page shows.
const model = @import("model");
const render_paint = @import("render_paint.zig");

const Frame = model.Frame;
const HorizontalAlign = render_paint.HorizontalAlign;

pub const Size = struct { width: f32, height: f32 };

/// The left edge of content of `content_width` aligned within `width` at `x`.
pub fn alignedX(x: f32, width: f32, content_width: f32, horizontal_align: HorizontalAlign) f32 {
    const slack = @max(width - content_width, 0);
    return switch (horizontal_align) {
        .left => x,
        .center => x + slack / 2,
        .right => x + slack,
    };
}

/// The frame inside the chrome padding. A path with a natural size fills the
/// whole frame.
pub fn contentFrame(frame: Frame, render: render_paint.ResolvedRender) Frame {
    if (render.content == .vector_path and render.content.vector_path.natural_size != null) return frame;
    return .{
        .x = frame.x + render.chrome.pad_x,
        .y = frame.y + render.chrome.pad_y,
        .width = @max(@as(f32, 0), frame.width - 2.0 * render.chrome.pad_x),
        .height = @max(@as(f32, 0), frame.height - 2.0 * render.chrome.pad_y),
        .x_set = frame.x_set,
        .y_set = frame.y_set,
    };
}

/// Images and LaTeX shrink, never grow, to fit the available width and height.
pub fn fitSize(size: Size, width: f32, height: ?f32) Size {
    var scale = @min(@as(f32, 1), width / size.width);
    if (height) |available| scale = @min(scale, available / size.height);
    return .{ .width = size.width * scale, .height = size.height * scale };
}

/// Images and LaTeX are fitted into the content frame, aligned horizontally
/// and placed at its top.
pub fn fittedFrame(frame: Frame, size: Size, alignment: HorizontalAlign) Frame {
    const fitted = fitSize(size, frame.width, frame.height);
    return .{
        .x = alignedX(frame.x, frame.width, fitted.width, alignment),
        .y = frame.y + frame.height - fitted.height,
        .width = fitted.width,
        .height = fitted.height,
    };
}

/// Text and code are laid out from the top-left corner of the content frame,
/// so content taller than the frame extends below it.
pub fn topAnchoredFrame(frame: Frame, size: Size) Frame {
    return .{
        .x = frame.x,
        .y = frame.y + frame.height - size.height,
        .width = size.width,
        .height = size.height,
    };
}
