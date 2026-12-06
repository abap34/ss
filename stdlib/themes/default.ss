;; The look of the decks ss renders by default, with a few colors and fonts
;; to choose.
import std:internal/style

type ThemeOptions {
  font_family: String? = none
  code_font_family: String? = none
  text_color: Color? = none
  accent_color: Color? = none
  muted_color: Color? = none
}

fn default_theme(options: ThemeOptions = ThemeOptions {}) -> Theme
  return Theme {} with {
    text.font.family = options.font_family ?? "Helvetica"
    text.color = options.text_color ?? c"0.07,0.08,0.10"
    text.size = 24
    text.line_height = 31
    text.spacing_after = 28
    text.headings.h1 = with { size = 40 font.weight = 700 }
    text.markdown.link.color = options.accent_color ?? c"#1a40bf"
    text.markdown.bold.color = options.accent_color ?? c"#0d4d94"
    text.markdown.quote.color = options.muted_color ?? c"#374151"
    text.markdown.quote.box.fill = Fill { kind = FillKind.solid color = c"#f3f6fa" }
    text.markdown.quote.bar.color = options.accent_color ?? c"#4f7cac"
    text.math.scale = 1.05
    code.font.family = options.code_font_family ?? "monospace"
    code.box.fill = Fill { kind = FillKind.solid color = c"#f6f8fa" }
    code.box.stroke = Stroke { color = c"#d0d7de" width = 1 }
    code.spacing_after = 28
  }
end
