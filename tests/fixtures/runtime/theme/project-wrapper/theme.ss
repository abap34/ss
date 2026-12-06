import std:text as text

fn/! text(content: String) -> text::Text
  let theme = Theme {}
  return text::text(content, theme.text with {
    size = 23
    headings.h2 with { color = c"#0d7d16" }
  })
end
