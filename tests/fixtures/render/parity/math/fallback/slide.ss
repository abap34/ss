import std:assets using { read_text }

const config: LatexConfig = LatexConfig { preamble = read_text("preamble.tex") }

page fallback_baselines
let heading = heading!("LaTeX baselines", 1, TextStyle {})
~ heading.left == page.left + 72
~ heading.top == page.top - 56

let deep = text!("A $\ParityToken_{gjpqy}^{B}$ A", TextStyle {} with {
  size = 64
  line_height = 84
}, config)
~ deep.left == heading.left
~ deep.top == heading.bottom - 48

let tall = text!("A $\frac{\ParityToken^{B}}{gjpqy}$ A", TextStyle {} with {
  size = 64
  line_height = 96
}, config)
~ tall.left == heading.left
~ tall.top == deep.bottom - 56
end
