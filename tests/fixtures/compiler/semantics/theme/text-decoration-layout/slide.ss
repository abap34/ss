import std:themes/default as *

page ok
  text!("Heading", default_theme().text with {
    layout.spacing_after = 37
    chrome.bottom_rule.stroke = solid_stroke(c"#a1264f", 3)
    chrome.bottom_rule.offset = -2
  })
end
