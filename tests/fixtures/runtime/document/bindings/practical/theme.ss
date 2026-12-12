fn regular() -> Theme
  return Theme {} with { text.size = 18 }
end

fn large() -> Theme
  return regular() with { text.size = 26 }
end

fn footnote_style(theme: Theme) -> TextStyle
  return theme.text with { size = 11, line_height = 14 }
end
