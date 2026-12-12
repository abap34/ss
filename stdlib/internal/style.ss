;; std:internal/style: the value types of styles, themes and settings. Text,
;; code, images and shapes share one model of fills, strokes and boxes. The
;; public modules re-export these types: std:graphics the paint types,
;; std:text the text types, std:code the code types, std:assets the image
;; types, std:layout the alignment and flow types and std:theme the theme.
;; Programs never import this module directly.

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

enum HorizontalFlow { left center right }

enum VerticalFlow { top center }

;; What to report when objects leave the page.
enum OverflowPolicy { warn error ignore }

enum PathVerb { move line quadratic cubic arc close }

;; One command of a path; `path(...)` lowers them to lines and cubic curves.
type PathCommand {
  verb: PathVerb
  x: Number = 0
  y: Number = 0
  control_x: Number = 0
  control_y: Number = 0
  control2_x: Number = 0
  control2_y: Number = 0
  radius_x: Number = 0
  radius_y: Number = 0
  rotation: Number = 0
  large_arc: Bool = false
  clockwise: Bool = true
}

;; Text ------------------------------------------------------------------------

enum FontStyle { normal oblique italic }

enum FontStretch { ultra_condensed extra_condensed condensed semi_condensed normal semi_expanded expanded extra_expanded ultra_expanded }

type Font {
  family: String = "Helvetica"
  weight: Number = 400
  style: FontStyle = FontStyle.normal
  stretch: FontStretch = FontStretch.normal
}

;; How text reads its source: as plain text, as inline Markdown, or as
;; Markdown blocks.
enum TextMarkup { plain inline block }

enum MathFit { none shrink }

enum LatexEngine { pdflatex lualatex }

type LatexConfig {
  engine: LatexEngine = LatexEngine.pdflatex
  preamble: String = ""
}

;; The style of text. A line height of none is the size times 1.3.
type TextStyle {
  font: Font = Font {}
  size: Number = 24
  line_height: Number? = none
  color: Color = c"#121417"
  align: Align = Align.left
  emoji_spacing: Number = 0.12
  wrap: WrapMode = WrapMode.on
  spacing_after: Number = 28
  box: BoxStyle = BoxStyle {}
  headings: HeadingStyles = HeadingStyles {}
  markdown: MarkdownStyle = MarkdownStyle {}
  math: MathStyle = MathStyle {}
}

;; The patches headings apply to the style of the text around them. A
;; heading that keeps the line height scales it with its size. Every level
;; is at least as large as the body text.
type HeadingStyles {
  h1: Patch<TextStyle> = with { size = 44, font.weight = 700 }
  h2: Patch<TextStyle> = with { size = 36, font.weight = 700 }
  h3: Patch<TextStyle> = with { size = 30, font.weight = 700 }
  h4: Patch<TextStyle> = with { size = 28, font.weight = 700 }
  h5: Patch<TextStyle> = with { size = 26, font.weight = 700 }
  h6: Patch<TextStyle> = with { size = 24, font.weight = 700 }
}

type BoldStyle {
  weight: Number = 700
  color: Color? = c"#0d4d94"
}

type ItalicStyle {
  style: FontStyle = FontStyle.italic
}

type LinkStyle {
  color: Color? = c"#1a40bf"
}

type InlineCodeStyle {
  color: Color? = none
  fill: Fill = Fill {}
}

;; A block quote: its box is indented from the text's left edge, and the
;; bar runs along the box's left edge.
type QuoteStyle {
  color: Color? = c"#374151"
  indent: Number = 14
  box: BoxStyle = BoxStyle { fill = Fill { kind = FillKind.solid, color = c"#f3f6fa" }, radius = 4, padding_x = 16, padding_y = 8 }
  bar: Stroke = Stroke { color = c"#4f7cac", width = 3 }
}

type ListStyle {
  inset: Number = 8
  indent: Number = 26
}

type TableStyle {
  cell_padding_x: Number = 10
  cell_padding_y: Number = 7
  grid: Stroke = Stroke { color = c"0.82,0.84,0.88", width = 0.8 }
  header_fill: Fill = Fill { kind = FillKind.solid, color = c"0.94,0.96,0.98" }
  alternate_row_fill: Fill = Fill {}
}

type MarkdownStyle {
  bold: BoldStyle = BoldStyle {}
  italic: ItalicStyle = ItalicStyle {}
  link: LinkStyle = LinkStyle {}
  inline_code: InlineCodeStyle = InlineCodeStyle {}
  highlight: Fill = Fill { kind = FillKind.solid, color = c"#fff2a8" }
  underline: Rule = Rule {}
  block_gap: Number = 8
  quote: QuoteStyle = QuoteStyle {}
  list: ListStyle = ListStyle {}
  table: TableStyle = TableStyle {}
}

;; Mathematics inside text, `$...$` and `$$...$$`.
type MathStyle {
  scale: Number = 1.05
  inline_spacing: Number = 0.08
  display_gap: Number = 0.2
  display_fit: MathFit = MathFit.none
  align: Align = Align.center
}

;; Code ------------------------------------------------------------------------

;; The colors of highlighted code. A role without a color takes `plain`, and
;; `plain` the text color.
type SyntaxColors {
  plain: Color? = none
  keyword: Color? = none
  function: Color? = none
  type_name: Color? = none
  constant: Color? = none
  number: Color? = none
  variable: Color? = none
  operator: Color? = none
  comment: Color? = none
  string: Color? = none
  addition: Color? = none
  deletion: Color? = none
  change: Color? = none
  addition_fill: Color? = none
  deletion_fill: Color? = none
  change_fill: Color? = none
}

const github_light_colors: SyntaxColors = SyntaxColors {
  plain = c"#24292f"
  keyword = c"#cf222e"
  function = c"#8250df"
  type_name = c"#953800"
  constant = c"#0550ae"
  number = c"#0550ae"
  variable = c"#24292f"
  operator = c"#0550ae"
  comment = c"#6e7781"
  string = c"#0a3069"
  addition = c"#1a7f37"
  deletion = c"#cf222e"
  change = c"#9a6700"
  addition_fill = c"#dafbe1"
  deletion_fill = c"#ffebe9"
  change_fill = c"#fff8c5"
}

;; The style of code blocks and of fenced code in Markdown. A line height of
;; none is the size times 1.45.
type CodeStyle {
  font: Font = Font { family = "monospace" }
  size: Number = 18
  line_height: Number? = none
  colors: SyntaxColors = github_light_colors
  box: BoxStyle = BoxStyle {
    fill = Fill { kind = FillKind.solid, color = c"#f6f8fa" }
    stroke = Stroke { color = c"#d0d7de", width = 1 }
    padding_x = 12
    padding_y = 10
  }
  line_highlight: Fill = Fill { kind = FillKind.solid, color = c"#fff2a8" }
  wrap: WrapMode = WrapMode.on
  spacing_after: Number = 28
}

;; Images ----------------------------------------------------------------------

enum PdfBox { media crop bleed trim art }

type ImageStyle {
  scale: Number = 1
  align: Align? = none
  tint: Color? = none
  spacing_after: Number = 28
  box: BoxStyle = BoxStyle {}
}

;; Contents --------------------------------------------------------------------

;; The title and entries of a table of contents patch the text style; the
;; separator stands between a heading and its page number.
type TocStyle {
  title: Patch<TextStyle> = with {}
  entry: Patch<TextStyle> = with {}
  separator: String = " ... "
}

;; Themes ----------------------------------------------------------------------

;; The styles displays read from the page. Code applies to code blocks and
;; to fenced code in text; image to images, PDF pages and icons; latex to
;; standalone LaTeX; page_number patches the text style for page numbers.
type Theme {
  text: TextStyle = TextStyle {}
  code: CodeStyle = CodeStyle {}
  image: ImageStyle = ImageStyle {}
  latex: ImageStyle = ImageStyle {}
  shape: ShapeStyle = ShapeStyle {}
  page_number: Patch<TextStyle> = with { size = 14, line_height = 18 }
  toc: TocStyle = TocStyle {}
}
