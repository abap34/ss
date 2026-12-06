;; std:internal/style: the one model of fills, strokes and boxes that text,
;; code, images and shapes share. std:graphics re-exports the paint types,
;; std:text and std:layout the alignment types; programs never import this
;; module directly.

enum LineCap { butt round square }

enum LineJoin { miter round bevel }

enum FillRule { nonzero even_odd }

enum PaintSpace { local page }

enum GradientSpread { pad repeat reflect }

enum FillKind { none solid linear radial }

enum Align { left center right }

enum WrapMode { on off }

;; A line. Every stroke is a Stroke; a stroke without a color draws nothing.
;; `dash` lists the lengths of the dashes and gaps, "on,off,...".
type Stroke {
  color: Color? = none
  width: Number = 1.6
  opacity: Number = 1
  cap: LineCap = LineCap.butt
  join: LineJoin = LineJoin.miter
  miter_limit: Number = 10
  dash: String = ""
  dash_offset: Number = 0
}

;; A paint of an area. Every fill is a Fill: none, a solid color, or a
;; linear or radial gradient from `color` to `end_color`, with an optional
;; tile pattern drawn over it. Gradient points are relative to the painted
;; box in local space and absolute in page space.
type Fill {
  kind: FillKind = FillKind.none
  color: Color? = none
  end_color: Color? = none
  start_x: Number = 0
  start_y: Number = 0
  start_radius: Number = 0
  end_x: Number = 1
  end_y: Number = 1
  end_radius: Number = 1
  spread: GradientSpread = GradientSpread.pad
  space: PaintSpace = PaintSpace.local
  rule: FillRule = FillRule.nonzero
  opacity: Number = 1
  pattern: Pattern? = none
}

;; A tile repeated over a filled area: its path is drawn in every cell, with
;; the fill color and the stroke, after the transform and the rotation in
;; degrees.
type Pattern {
  path: Path? = none
  cell_width: Number = 8
  cell_height: Number = 8
  xx: Number = 1
  yx: Number = 0
  xy: Number = 0
  yy: Number = 1
  x0: Number = 0
  y0: Number = 0
  rotation: Number = 0
  space: PaintSpace = PaintSpace.local
  fill: Color? = none
  stroke: Stroke = Stroke {}
}

type GradientDirection {
  start_x: Number = 0
  start_y: Number = 0.5
  end_x: Number = 1
  end_y: Number = 0.5
}

;; A path drawn at an end of a line, pointing along it; the path spans the
;; unit square, with its tip at (1, 0.5).
type Marker {
  path: Path? = none
  width: Number = 10
  height: Number = 10
  fill: Fill = Fill {}
  stroke: Stroke = Stroke { color = c"#4b5563" }
}

;; A horizontal line: the bottom rule of a box, or a text underline. An
;; underline without a stroke color takes the color of its text.
type Rule {
  stroke: Stroke = Stroke {}
  offset: Number = 0
}

;; The box drawn behind text, code and images. The stroke lies inside the
;; box, and the padding separates the box from its content.
type BoxStyle {
  fill: Fill = Fill {}
  stroke: Stroke = Stroke {}
  radius: Number = 10
  padding_x: Number = 0
  padding_y: Number = 0
  bottom_rule: Rule = Rule {}
}

type ShapeStyle {
  fill: Fill = Fill {}
  stroke: Stroke = Stroke { color = c"#4b5563" }
}

type Insets {
  left: Number = 0
  right: Number = 0
  top: Number = 0
  bottom: Number = 0
}
