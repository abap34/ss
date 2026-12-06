import std:themes/default as *
import std:text as { FontStyle }

page ink_bounds
let left = text!("j", default_theme().text with {
  wrap = WrapMode.off
  size = 24
  line_height = 36
  font.family = "DejaVu Serif"
  font.style = FontStyle.italic
})
~ left.left == page.left
~ left.top == page.top - 80

let right = text!("f", default_theme().text with {
  wrap = WrapMode.off
  size = 24
  line_height = 36
  font.family = "DejaVu Serif"
  font.style = FontStyle.italic
})
~ right.left == page.left + 1270
~ right.top == page.top - 160

let padded = code!("j", "plain", CodeStyle {} with {
  size = 24
  line_height = 36
  font = Font { family = "DejaVu Serif" style = FontStyle.italic }
  box.padding_x = 10
  box.fill = solid_fill(c"#eeeeee")
})
~ padded.left == page.left
~ padded.top == page.top - 240
end
