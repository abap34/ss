;; Text: plain text, inline Markdown or Markdown blocks, and the styles of
;; text. The style patch applies to the page theme's text style.
import std:internal/style as { Align, BoldStyle, Font, FontStretch, FontStyle, HeadingStyles, InlineCodeStyle, ItalicStyle, LatexConfig, LinkStyle, ListStyle, MarkdownStyle, MathFit, MathStyle, QuoteStyle, Rule, TableStyle, TextMarkup, TextStyle, WrapMode }
import std:internal/content as { Text, TextSemantics, SemanticRole }
import std:internal/content as content

;; Exactly one line feed; quoted strings preserve their contents literally.
const newline: String = "
"

fn/! text(content: String, style: Patch<TextStyle> = with {}, markup: TextMarkup = TextMarkup.block, latex_config: LatexConfig = LatexConfig {}) -> Text
  return Text { content = content::TextContent { source = content, markup = markup, latex_config = latex_config }, style = style }
end

;; A Markdown link.
fn link(label: String, url: String) -> String
  return "[" ++ label ++ "](" ++ url ++ ")"
end
