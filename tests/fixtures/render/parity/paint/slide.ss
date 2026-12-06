import std:themes/default as *
import std:graphics as { pattern_fill, hatch_pattern, crosshatch_pattern, dot_pattern, checker_pattern, gradient_down, gradient_down_right, LineCap, LineJoin }

;; Shapes and boxes share one fill and stroke model: gradients, patterns,
;; translucent and dashed strokes look the same on a path and on a box.

page shapes
current_page().background = solid_fill(c"1,1,1")
let gradient = rectangle!(240, 150, with {
  fill = linear_fill(c"#38bdf8", c"#4f46e5", gradient_down_right())
  stroke = solid_stroke(c"#1e3a8a", 4)
})
~ gradient.left == page.left + 80
~ gradient.top == page.top - 80
let radial = circle!(170, style = with {
  fill = radial_fill(c"#fff1f2", c"#e11d48")
  stroke = dashed_stroke(c"#881337", 3)
})
~ radial.left == gradient.right + 80
~ radial.top == gradient.top
let hatched = block_arrow!(260, 130, with {
  fill = pattern_fill(hatch_pattern(c"#b45309", angle = -45, spacing = 10, width = 2), c"#fef3c7")
  stroke = solid_stroke(c"#92400e", 3)
})
~ hatched.left == radial.right + 80
~ hatched.top == gradient.top
let dotted = speech_bubble!(240, 150, with {
  fill = pattern_fill(dot_pattern(c"#047857", 12, 4), c"#d1fae5")
  stroke = solid_stroke(c"#065f46", 3, LineCap.round, LineJoin.round)
})
~ dotted.left == gradient.left
~ dotted.top == gradient.bottom - 100
let checkered = rectangle!(170, 150, with {
  fill = pattern_fill(checker_pattern(c"#cbd5e1", 20))
  stroke = Stroke { color = c"#0f172a" width = 8 opacity = 0.4 join = LineJoin.round }
})
~ checkered.left == radial.left
~ checkered.top == dotted.top
let arrow = line!(260, 120, start_x = 0, start_y = 1, end_x = 1, end_y = 0,
  style = with { stroke = solid_stroke(c"#334155", 3) },
  end_marker = open_arrow_marker(14, c"#334155", 3))
~ arrow.left == hatched.left
~ arrow.top == dotted.top
end

page boxes
current_page().background = solid_fill(c"1,1,1")
let gradient_box = text!("A box with a gradient fill and a translucent stroke.", default_theme().text with {
  chrome.fill = linear_fill(c"#e0f2fe", c"#c7d2fe", gradient_down())
  chrome.stroke = Stroke { color = c"#1d4ed8" width = 8 opacity = 0.5 }
  chrome.radius = 18
  chrome.padding_x = 28
  chrome.padding_y = 20
})
~ gradient_box.left == page.left + 80
~ gradient_box.top == page.top - 80
~ gradient_box.width == 520
let pattern_box = text!("A box with a crosshatch pattern, a dashed stroke and a bottom rule.", default_theme().text with {
  chrome.fill = pattern_fill(crosshatch_pattern(c"#d6d3d1", spacing = 12), c"#fafaf9")
  chrome.stroke = dashed_stroke(c"#57534e", 2)
  chrome.radius = 0
  chrome.padding_x = 28
  chrome.padding_y = 20
  chrome.bottom_rule.stroke = solid_stroke(c"#dc2626", 4)
  chrome.bottom_rule.offset = 6
})
~ pattern_box.left == gradient_box.right + 80
~ pattern_box.top == gradient_box.top
~ pattern_box.width == 520
let quoted = text!(<<
> A quote with a radial fill and a dashed bar.

Inline `code` and ==highlighted== text use fills as well.
>>, default_theme().text with {
  markdown.quote.fill = radial_fill(c"#fefce8", c"#fde68a")
  markdown.quote.bar = dashed_stroke(c"#a16207", 4, 6, 4)
  markdown.code.fill = solid_fill(c"#0ea5e9", 0.2)
  markdown.highlight_fill = linear_fill(c"#fef08a", c"#fda4af")
})
~ quoted.left == gradient_box.left
~ quoted.top == gradient_box.bottom - 80
~ quoted.width == 520
let program = code!(<<
fn main() {
    let total = 1 + 2;
}
>>, "rust", default_theme().text with {
  code.chrome.fill = linear_fill(c"#0f172a", c"#334155", gradient_down())
  code.chrome.stroke = solid_stroke(c"#38bdf8", 3)
  code.colors.plain = c"#e2e8f0"
  code.line_highlight_fill = solid_fill(c"#38bdf8", 0.25)
}, "2")
~ program.left == pattern_box.left
~ program.top == quoted.top
~ program.width == 520
end
