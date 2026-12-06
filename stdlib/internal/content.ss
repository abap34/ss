;; std:internal/content: the native inputs the renderer draws. std:graphics
;; re-exports Shape.
import std:internal/style as { Fill, Marker, ShapeStyle }

;; A path drawn in a `width` x `height` box: path coordinates span the unit
;; square. Markers point along the first and the last segment.
type Shape {
  path: Path
  width: Number = 160
  height: Number = 100
  style: Patch<ShapeStyle> = with {}
  start_marker: Marker? = none
  end_marker: Marker? = none
}

fn display(self: Placed<Shape>) -> Shape
  return self.value with { style = self.page.theme.shape with self.value.style }
end

;; A shape that strokes its path without a fill, whatever fill the theme
;; gives shapes: lines start from no fill and then apply their own style.
fn stroke_path(path: Path, width: Number, height: Number, style: Patch<ShapeStyle>, start_marker: Marker?, end_marker: Marker?) -> Shape
  let unfilled: Patch<ShapeStyle> = with { fill = Fill {} }
  return Shape { path = path width = width height = height style = unfilled with style start_marker = start_marker end_marker = end_marker }
end
