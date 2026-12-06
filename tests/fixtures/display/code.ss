import std:code as code_api
import std:text as text_api
import std:themes/default as base

type Example {
  code: code_api::Code
}

fn display(self: Placed<Example>) -> code_api::Code = self.value.code

const sample: code_api::Code = code_api::Code {
  source = <<
def twice(n):
    # **Literal** $x$ ![image](missing.png)
    return n * 2
>>
  language = "python"
  style = base::default_theme().code with { size = 18 wrap = WrapMode.off }
}

page languages
  let title = place!(text_api::text("# Highlighted and plain source"))
  let highlighted = place!(sample)
  let plain = place!(sample with { language = "plain" style with { size = 22 } })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ highlighted.left == title.left
  ~ highlighted.top == title.bottom - 32
  ~ plain.left == highlighted.left
  ~ plain.top == highlighted.bottom - 48
end

page wrapped
  let dark = sample with { style with code_api::github_dark }
  let title = place!(text_api::text("# Code returned by a user display"))
  let example = place!(Example { code = dark })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ example.left == title.left
  ~ example.top == title.bottom - 32
end
