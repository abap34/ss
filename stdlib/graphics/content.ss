import std:graphics/types as { VectorStyle, VectorStrokeStyle, MarkerStyle }

type PathShape {
  path: Path
  width: Number = 160
  height: Number = 100
  style: Patch<VectorStyle> = with {}
  stroke_only: Bool = false
  line_stroke: VectorStrokeStyle? = none
  marker_start: MarkerStyle? = none
  marker_end: MarkerStyle? = none
}

;; A stroke-only shape starts from its line stroke, or the theme's stroke,
;; without a fill.
fn display(self: Placed<PathShape>) -> PathShape
  if self.value.stroke_only
    let stroke = self.value.line_stroke ?? self.page.theme.path_shape.stroke
    return self.value with { style = VectorStyle { stroke = stroke } with self.value.style }
  end
  return self.value with { style = self.page.theme.path_shape with self.value.style }
end
