import std:themes/default as *

page ok
  text!("Heading", default_theme().text with {
    spacing_after = 37
    box.bottom_rule.stroke = solid_stroke(c"#a1264f", 3)
    box.bottom_rule.offset = -2
  })
end
