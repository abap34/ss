import std:internal/kernel
import std:internal/kernel as { path }
import std:internal/style as { LineCap, LineJoin, FillRule, PaintSpace, GradientSpread, FillKind, Stroke, Fill, Pattern, GradientDirection, Marker, Rule, BoxStyle, ShapeStyle, PathVerb, PathCommand }
import std:internal/content as { Shape }
import std:internal/content as content

;; Path commands. Coordinates span the unit square of the shape's box.

fn move_to(x: Number, y: Number) -> PathCommand
  return PathCommand { verb = PathVerb.move, x = x, y = y }
end

fn line_to(x: Number, y: Number) -> PathCommand
  return PathCommand { verb = PathVerb.line, x = x, y = y }
end

fn quadratic_to(control_x: Number, control_y: Number, x: Number, y: Number) -> PathCommand
  return PathCommand {
    verb = PathVerb.quadratic
    control_x = control_x
    control_y = control_y
    x = x
    y = y
  }
end

fn cubic_to(control1_x: Number, control1_y: Number, control2_x: Number, control2_y: Number, x: Number, y: Number) -> PathCommand
  return PathCommand {
    verb = PathVerb.cubic
    control_x = control1_x
    control_y = control1_y
    control2_x = control2_x
    control2_y = control2_y
    x = x
    y = y
  }
end

fn arc_to(radius_x: Number, radius_y: Number, rotation: Number, large_arc: Bool, clockwise: Bool, x: Number, y: Number) -> PathCommand
  return PathCommand {
    verb = PathVerb.arc
    radius_x = radius_x
    radius_y = radius_y
    rotation = rotation
    large_arc = large_arc
    clockwise = clockwise
    x = x
    y = y
  }
end

fn close_path() -> PathCommand
  return PathCommand { verb = PathVerb.close }
end

;; Shapes. A shape draws its path in a `width` x `height` box; the style
;; patch applies to the theme's shape style.

fn/! shape(path: Path, width: Number = 160, height: Number = 100, style: Patch<ShapeStyle> = with {}, start_marker: Marker? = none, end_marker: Marker? = none) -> Shape
  return Shape { path = path, width = width, height = height, style = style, start_marker = start_marker, end_marker = end_marker }
end

fn/! rectangle(width: Number = 160, height: Number = 100, style: Patch<ShapeStyle> = with {}) -> Shape
  return shape(path(
    move_to(0, 0),
    line_to(1, 0),
    line_to(1, 1),
    line_to(0, 1),
    close_path()
  ), width, height, style)
end

fn/! circle(width: Number = 120, height: Number = width, style: Patch<ShapeStyle> = with {}) -> Shape
  return shape(path(
    move_to(0.5, 0),
    arc_to(0.5, 0.5, 0, false, true, 0.5, 1),
    arc_to(0.5, 0.5, 0, false, true, 0.5, 0),
    close_path()
  ), width, height, style)
end

fn/! block_arrow(width: Number = 170, height: Number = 90, style: Patch<ShapeStyle> = with {}) -> Shape
  return shape(path(
    move_to(0, 0.28),
    line_to(0.62, 0.28),
    line_to(0.62, 0),
    line_to(1, 0.5),
    line_to(0.62, 1),
    line_to(0.62, 0.72),
    line_to(0, 0.72),
    close_path()
  ), width, height, style)
end

fn/! speech_bubble(width: Number = 180, height: Number = 120, style: Patch<ShapeStyle> = with {}) -> Shape
  return shape(path(
    move_to(0.12, 0.05),
    line_to(0.88, 0.05),
    arc_to(0.1, 0.1, 0, false, true, 0.98, 0.15),
    line_to(0.98, 0.68),
    arc_to(0.1, 0.1, 0, false, true, 0.88, 0.78),
    line_to(0.48, 0.78),
    line_to(0.28, 0.98),
    line_to(0.31, 0.78),
    line_to(0.12, 0.78),
    arc_to(0.1, 0.1, 0, false, true, 0.02, 0.68),
    line_to(0.02, 0.15),
    arc_to(0.1, 0.1, 0, false, true, 0.12, 0.05),
    close_path()
  ), width, height, style)
end

;; Lines. The endpoints are relative to the `width` x `height` box. A line
;; strokes its path without a fill.

fn/! line(width: Number = 160, height: Number = 1, start_x: Number = 0, start_y: Number = 0.5, end_x: Number = 1, end_y: Number = 0.5, style: Patch<ShapeStyle> = with {}, start_marker: Marker? = none, end_marker: Marker? = none) -> Shape
  let geometry = path(
    move_to(start_x, start_y),
    line_to(end_x, end_y)
  )
  return content::stroke_path(geometry, width, height, style, start_marker, end_marker)
end

;; A line that runs horizontally from its start, then vertically to its end.
fn/! elbow_line(width: Number = 160, height: Number = 100, start_x: Number = 0, start_y: Number = 0.5, end_x: Number = 1, end_y: Number = 0.5, style: Patch<ShapeStyle> = with {}, start_marker: Marker? = none, end_marker: Marker? = none) -> Shape
  let geometry = path(
    move_to(start_x, start_y),
    line_to(end_x, start_y),
    line_to(end_x, end_y)
  )
  return content::stroke_path(geometry, width, height, style, start_marker, end_marker)
end

fn open_arrow_marker(size: Number = 10, color: Color = c"#4b5563", width: Number = 1.6) -> Marker
  return Marker {
    path = path(
      move_to(0, 0),
      line_to(1, 0.5),
      line_to(0, 1)
    )
    width = size
    height = size
    fill = no_fill()
    stroke = solid_stroke(color, width, LineCap.round, LineJoin.round)
  }
end

;; Strokes.

fn no_stroke() -> Stroke
  return Stroke {}
end

fn solid_stroke(color: Color = c"#4b5563", width: Number = 1.6, cap: LineCap = LineCap.butt, join: LineJoin = LineJoin.miter) -> Stroke
  return Stroke { color = color, width = width, cap = cap, join = join }
end

fn dashed_stroke(color: Color = c"#4b5563", width: Number = 1.6, dash: Number = 8, gap: Number = 5) -> Stroke
  return Stroke { color = color, width = width, dash = to_string(dash) ++ "," ++ to_string(gap) }
end

fn dotted_stroke(color: Color = c"#4b5563", width: Number = 1.6, gap: Number = 4) -> Stroke
  return Stroke { color = color, width = width, cap = LineCap.round, join = LineJoin.round, dash = to_string(width) ++ "," ++ to_string(gap) }
end

fn dash_dot_stroke(color: Color = c"#4b5563", width: Number = 1.6, dash: Number = 8, gap: Number = 4) -> Stroke
  return Stroke { color = color, width = width, dash = to_string(dash) ++ "," ++ to_string(gap) ++ "," ++ to_string(width) ++ "," ++ to_string(gap) }
end

;; Fills.

fn no_fill() -> Fill
  return Fill {}
end

fn solid_fill(color: Color, opacity: Number = 1) -> Fill
  return Fill { kind = FillKind.solid, color = color, opacity = opacity }
end

fn linear_fill(start_color: Color, end_color: Color, direction: GradientDirection = GradientDirection {}, spread: GradientSpread = GradientSpread.pad, opacity: Number = 1, space: PaintSpace = PaintSpace.local) -> Fill
  return Fill {
    kind = FillKind.linear
    color = start_color
    end_color = end_color
    start_x = direction.start_x
    start_y = direction.start_y
    end_x = direction.end_x
    end_y = direction.end_y
    spread = spread
    opacity = opacity
    space = space
  }
end

fn radial_fill(start_color: Color, end_color: Color, center_x: Number = 0.5, center_y: Number = 0.5, radius: Number = 0.5, opacity: Number = 1, space: PaintSpace = PaintSpace.local) -> Fill
  return Fill {
    kind = FillKind.radial
    color = start_color
    end_color = end_color
    start_x = center_x
    start_y = center_y
    start_radius = 0
    end_x = center_x
    end_y = center_y
    end_radius = radius
    opacity = opacity
    space = space
  }
end

;; A pattern over a solid background, or over nothing.
fn pattern_fill(pattern: Pattern, background: Color? = none) -> Fill
  if background?
    return Fill { kind = FillKind.solid, color = background, pattern = pattern }
  end
  return Fill { pattern = pattern }
end

fn gradient_right() -> GradientDirection
  return GradientDirection {}
end

fn gradient_left() -> GradientDirection
  return GradientDirection { start_x = 1, end_x = 0 }
end

fn gradient_down() -> GradientDirection
  return GradientDirection { start_x = 0.5, start_y = 0, end_x = 0.5, end_y = 1 }
end

fn gradient_up() -> GradientDirection
  return GradientDirection { start_x = 0.5, start_y = 1, end_x = 0.5, end_y = 0 }
end

fn gradient_down_right() -> GradientDirection
  return GradientDirection { start_x = 0, start_y = 0, end_x = 1, end_y = 1 }
end

fn gradient_up_right() -> GradientDirection
  return GradientDirection { start_x = 0, start_y = 1, end_x = 1, end_y = 0 }
end

fn gradient_down_left() -> GradientDirection
  return GradientDirection { start_x = 1, start_y = 0, end_x = 0, end_y = 1 }
end

fn gradient_up_left() -> GradientDirection
  return GradientDirection { start_x = 1, start_y = 1, end_x = 0, end_y = 0 }
end

;; Patterns. Sizes are in points; angles are in degrees, clockwise from the
;; horizontal.

;; Parallel lines `spacing` apart: 0 is horizontal, 90 vertical.
fn hatch_pattern(color: Color = c"#4b5563", angle: Number = 45, spacing: Number = 8, width: Number = 1) -> Pattern
  return Pattern {
    path = path(move_to(0, 0), line_to(spacing, 0))
    cell_width = spacing
    cell_height = spacing
    rotation = angle
    stroke = solid_stroke(color, width)
  }
end

;; Two sets of hatch lines at right angles.
fn crosshatch_pattern(color: Color = c"#4b5563", angle: Number = 45, spacing: Number = 8, width: Number = 1) -> Pattern
  return Pattern {
    path = path(
      move_to(0, 0),
      line_to(spacing, 0),
      move_to(0, 0),
      line_to(0, spacing)
    )
    cell_width = spacing
    cell_height = spacing
    rotation = angle
    stroke = solid_stroke(color, width)
  }
end

fn grid_pattern(color: Color = c"#4b5563", spacing: Number = 8, width: Number = 1) -> Pattern
  return Pattern {
    path = path(
      move_to(0, 0),
      line_to(spacing, 0),
      move_to(0, 0),
      line_to(0, spacing)
    )
    cell_width = spacing
    cell_height = spacing
    stroke = solid_stroke(color, width)
  }
end

fn dot_pattern(color: Color = c"#4b5563", spacing: Number = 8, diameter: Number = 2.4) -> Pattern
  let center = spacing / 2
  let radius = diameter / 2
  let k = radius * 0.55228475
  return Pattern {
    path = path(
      move_to(center + radius, center),
      cubic_to(center + radius, center + k, center + k, center + radius, center, center + radius),
      cubic_to(center - k, center + radius, center - radius, center + k, center - radius, center),
      cubic_to(center - radius, center - k, center - k, center - radius, center, center - radius),
      cubic_to(center + k, center - radius, center + radius, center - k, center + radius, center),
      close_path()
    )
    cell_width = spacing
    cell_height = spacing
    fill = color
  }
end

fn checker_pattern(color: Color = c"#4b5563", size: Number = 8) -> Pattern
  let half = size / 2
  return Pattern {
    path = path(
      move_to(0, 0),
      line_to(half, 0),
      line_to(half, half),
      line_to(0, half),
      close_path(),
      move_to(half, half),
      line_to(size, half),
      line_to(size, size),
      line_to(half, size),
      close_path()
    )
    cell_width = size
    cell_height = size
    fill = color
  }
end

;; Courses of `cell_width` x `cell_height` bricks, each offset by half a
;; brick, drawn with lines `width` thick.
fn brick_pattern(color: Color = c"#4b5563", cell_width: Number = 16, cell_height: Number = 8, width: Number = 1) -> Pattern
  let double_height = cell_height * 2
  let half_width = cell_width / 2
  return Pattern {
    path = path(
      move_to(0, 0),
      line_to(cell_width, 0),
      move_to(0, cell_height),
      line_to(cell_width, cell_height),
      move_to(0, double_height),
      line_to(cell_width, double_height),
      move_to(0, 0),
      line_to(0, cell_height),
      move_to(half_width, cell_height),
      line_to(half_width, double_height)
    )
    cell_width = cell_width
    cell_height = double_height
    stroke = solid_stroke(color, width)
  }
end

;; One wave per `cell_width` x `cell_height` cell, drawn with a line `width`
;; thick.
fn wave_pattern(color: Color = c"#4b5563", cell_width: Number = 16, cell_height: Number = 8, width: Number = 1) -> Pattern
  return Pattern {
    path = path(
      move_to(0, cell_height / 2),
      cubic_to(cell_width / 4, 0, cell_width * 0.75, cell_height, cell_width, cell_height / 2)
    )
    cell_width = cell_width
    cell_height = cell_height
    stroke = solid_stroke(color, width, LineCap.round, LineJoin.round)
  }
end
