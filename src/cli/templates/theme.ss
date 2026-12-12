const accent: Color = c"#2563eb"
;; Headings run from 44 (h1) down to 24 (h6). Keep the body text no larger
;; than h6, or enlarge the headings with it.
const theme: Theme = Theme {} with {
  text.size = 24
  text.line_height = 35
  text.markdown.link.color = accent
  text.markdown.bold.color = accent
  text.markdown.quote.bar.color = accent
  text.headings.h1 with { color = accent }
  code.size = 22
}

;; Text patches apply to the page theme's text style.
const footnote_style: Patch<TextStyle> = with { size = 16, line_height = 18 }
