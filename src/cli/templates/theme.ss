const accent: Color = c"#2563eb"
const theme: Theme = Theme {} with {
  text.size = 26
  text.line_height = 38
  text.markdown.link.color = accent
  text.markdown.bold.color = accent
  text.markdown.quote.bar.color = accent
  text.headings.h1 with { color = accent }
  code.size = 22
}

fn footnote_style(t: Theme) -> TextStyle
  return t.text with { size = 16 line_height = 18 }
end
