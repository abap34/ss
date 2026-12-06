import std:themes/default as base

fn decorate!(p: Page) -> Void
  let theme = base::default_theme()
  place!(page_number(style = theme.text with { size = 17 }), target = p)
  place!(text("Footer", theme.text with { size = 18 }), target = p)
  place!(text("Draft", theme.text with { size = 19 }), target = p)
end

document
  foreach(pages(), (p: Page) |-> decorate!(p))
end
page ok
end
