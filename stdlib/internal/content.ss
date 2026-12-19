;; std:internal/content: the native inputs the renderer draws. Every other
;; presentation type displays as these. A native display resolves the style
;; patches of its input against the theme of the page, so the renderer only
;; reads whole styles. std:text, std:assets and std:graphics re-export Text,
;; Image and Shape.
import std:internal/style using { CodeStyle, Fill, ImageStyle, LatexConfig, Marker, PdfBox, ShapeStyle, TextMarkup, TextStyle, HeadingStyles }

enum SemanticRole { auto paragraph heading code figure caption }

type TextSemantics {
  role: SemanticRole = SemanticRole.auto
  heading_level: Number? = none
}

enum TextContentKind { text code }

;; The source of a text. Code reads `language` and `highlight_lines` and
;; never Markdown; text reads `markup`, and `latex_config` typesets its
;; mathematics.
type TextContent {
  kind: TextContentKind = TextContentKind.text
  source: String
  markup: TextMarkup = TextMarkup.block
  latex_config: LatexConfig = LatexConfig {}
  language: String = "plain"
  highlight_lines: String = ""
}

;; Text and code. `style` patches the theme's text style, and `code` its
;; code style, which code and fenced code blocks in Markdown use.
type Text {
  content: TextContent
  style: Patch<TextStyle> = with {}
  code: Patch<CodeStyle> = with {}
  semantics: TextSemantics = TextSemantics {}
}

fn display(self: Placed<Text>) -> Text
  let theme = self.page.theme
  return self.value with { style = theme.text with self.value.style, code = theme.code with self.value.code }
end

enum ImageSourceKind { file pdf icon latex }

type ImageSource {
  kind: ImageSourceKind = ImageSourceKind.file
  source: String
  pdf_page: Number = 1
  pdf_box: PdfBox = PdfBox.crop
  latex_config: LatexConfig = LatexConfig {}
  min_height: Number = 30
}

;; Images, PDF pages, icons and typeset LaTeX. `style` patches the theme's
;; image style.
type Image {
  source: ImageSource
  style: Patch<ImageStyle> = with {}
}

fn display(self: Placed<Image>) -> Image
  return self.value with { style = self.page.theme.image with self.value.style }
end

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
  return Shape { path = path, width = width, height = height, style = unfilled with style, start_marker = start_marker, end_marker = end_marker }
end

;; The style of a heading of the given level, 1 to 6: the text style with
;; the patch its `headings` give the level. A heading of another level is
;; reported as `InvalidHeadingLevel` where it is placed. A patch that keeps
;; the line height scales the text's line height with the size, as the
;; renderer does for Markdown headings.
fn heading_style(base: TextStyle, level: Number) -> TextStyle
  let style = base with { line_height = none } with heading_patch(base.headings, level)
  if style.line_height? or not base.line_height?
    return style
  end
  return style with { line_height = (base.line_height ?? 0) * style.size / base.size }
end

fn heading_patch(levels: HeadingStyles, level: Number) -> Patch<TextStyle>
  if level == 2
    return levels.h2
  end
  if level == 3
    return levels.h3
  end
  if level == 4
    return levels.h4
  end
  if level == 5
    return levels.h5
  end
  if level == 6
    return levels.h6
  end
  return levels.h1
end
