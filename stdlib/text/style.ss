import std:text/types as { FontFace, HeadingLevels, TypographyOverride, MarkdownAppearance, TextMathStyle }
import std:layout/types as { Align, TextLayout }
import std:graphics/paint/types as { BoxStyle }
import std:code/style as { CodeAppearance }
import std:code/palettes as palette

type TextBlockStyle {
  font: FontFace = FontFace {}
  size: Number = 20
  line_height: Number? = none
  color: Color = c"0.08,0.08,0.08"
  align: Align = Align.left
  emoji_spacing: Number = 0.12
  layout: TextLayout = TextLayout {}
  chrome: BoxStyle = BoxStyle {}
  headings: HeadingLevels = HeadingLevels {}
  code: CodeAppearance = CodeAppearance {}
  markdown: MarkdownAppearance = MarkdownAppearance {}
  math: TextMathStyle = TextMathStyle {}
}

const default_text_style: TextBlockStyle = TextBlockStyle {} with { code.colors = palette::code_theme_github_light().code }

;; The style of a heading: the base style with the typography its
;; `headings` give the level. Levels other than 2 to 6 use h1.
fn heading_style(base: TextBlockStyle, level: Number) -> TextBlockStyle
  let h = heading_typography(base.headings, level)
  let size = h.size ?? base.size
  let line_height = base.line_height ?? base.size * 1.45
  return base with {
    font = FontFace {
      family = h.font.family ?? base.font.family
      weight = h.font.weight ?? base.font.weight
      style = h.font.style ?? base.font.style
      stretch = h.font.stretch ?? base.font.stretch
    }
    size = size
    line_height = h.line_height ?? line_height * (size / base.size)
    color = h.color ?? base.color
    align = h.align ?? base.align
    emoji_spacing = h.emoji_spacing ?? base.emoji_spacing
  }
end

fn heading_typography(levels: HeadingLevels, level: Number) -> TypographyOverride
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
