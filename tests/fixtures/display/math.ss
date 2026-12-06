import std:latex as formulas
import std:text as text_api

const config: formulas::LatexConfig = formulas::LatexConfig {
  preamble = <<
\newcommand{\Example}[1]{f(#1)}
>>
}
const shared: formulas::Latex = formulas::latex("$\displaystyle \Example{x} = x^2$", ImageStyle {}, config)

page normal
  let title = place!(text_api::text("# Mathematical expressions"))
  let first = place!(shared)
  ;; A newline keeps the closing delimiter out of the trailing comment.
  let fraction = latex!("$\displaystyle \frac{a+b}{c} % trailing comment" ++ newline ++ "$")
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ first.left == title.left
  ~ first.top == title.bottom - 48
  ~ fraction.left == first.right + 64
  ~ fraction.top == first.top
end

page enlarged
  let title = place!(text_api::text("# Independent scaling"))
  let formula = place!(shared with { style with { scale = 2 } })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ formula.left == title.left
  ~ formula.top == title.bottom - 48
end

page combined
  let title = place!(text_api::text("# Reusable formula composition"))
  let summary = place!(text_api::text("Formulas: " ++ to_string(count(select<formulas::Latex>(current_page())))))
  let row = place!((shared || shared) with { gap = 64 })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ summary.left == title.left
  ~ summary.top == title.bottom - 32
  ~ row.left == title.left
  ~ row.top == summary.bottom - 48
end
