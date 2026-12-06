import std:themes/default as *
import std:graphics as { BoxStyle }

page geometry
current_page().background = solid_fill(c"0.96,0.97,0.99")
let card = code!("", "plain", TextBlockStyle {
  chrome = BoxStyle {
    fill = solid_fill(c"0.89,0.94,0.97")
    stroke = solid_stroke(c"0.10,0.36,0.48", 5)
    radius = 28
  }
})
~ card.left == page.left + 120
~ card.right == page.right - 120
~ card.top == page.top - 140
~ card.bottom == page.bottom + 140
end
