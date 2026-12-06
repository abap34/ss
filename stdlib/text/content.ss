import std:text/style as { TextBlockStyle, heading_style }
import std:text/types as { TextSemantics, TextParseMode }
import std:math/types as { LatexConfig }

enum TextContentKind { text code }

type TextContent {
  kind: TextContentKind = TextContentKind.text
  source: String
  parse: TextParseMode = TextParseMode.block
  config: LatexConfig = LatexConfig {}
  language: String = "plain"
  highlight_lines: String = ""
  heading_level: Number? = none
}

fn text_content(source: String, config: LatexConfig = LatexConfig {}, parse: TextParseMode = TextParseMode.block) -> TextContent
  return TextContent { source = source config = config parse = parse }
end

type Text {
  content: TextContent
  style: Patch<TextBlockStyle> = with {}
  semantics: TextSemantics = TextSemantics {}
}

;; The style patch applies to the page theme's text style, with the
;; typography of the heading level when the content is a heading.
fn display(self: Placed<Text>) -> Text
  return self.value with { style = text_base_style(self.page.theme.text, self.value.content.heading_level) with self.value.style }
end

fn text_base_style(theme: TextBlockStyle, level: Number?) -> TextBlockStyle
  if level?
    return heading_style(theme, level ?? 1)
  end
  return theme
end
