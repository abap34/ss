import std:text as native_text
import std:text using { TextStyle }
import std:latex using { LatexConfig }
import std:assets using { read_text }

const accent: Color = c"#4682b4"
const theme: Theme = item061()
const latex_config: LatexConfig = LatexConfig { preamble = read_text("preamble.tex") }

fn item061() -> Theme
  let value = Theme {} with {
    text.font.family = "M PLUS 1p"
    text.color = c"#000009"
    text.markdown.link.color = accent
    text.markdown.quote.color = c"#808080"
    text.markdown.quote.bar.color = accent
    code.font.family = "JuliaMono"
    text.size = 28
    text.line_height = 36
    text.markdown.bold.color = c"#000009"
    text.headings.h1 with { size = 44, line_height = 52 }
    text.headings.h2 with { size = 34, line_height = 42 }
    text.headings.h3 with { size = 28, line_height = 36 }
    image.box.stroke = solid_stroke(c"#ffffff", 1)
  }
  return value
end

const head_style: TextStyle = theme.text with {
  size = 40
  line_height = 48
  color = accent
  spacing_after = 34
}

const item063: TextStyle = theme.text with {
  size = 60
  line_height = 68
  font.weight = 400
  color = accent
  spacing_after = 26
}

const item064: TextStyle = theme.text with {
  size = 34
  line_height = 42
  font.weight = 700
  color = accent
  spacing_after = 24
}

const item065: TextStyle = theme.text with {
  size = 22
  line_height = 28
  color = accent
}

fn/! text(content: String, style: TextStyle = theme.text, config: LatexConfig = latex_config) -> Text
  return native_text::text(content, style, latex_config = config)
end

fn item066!(title: String, level: Number = 3) -> Placed<Group<Heading, Shape>>
  let label = heading!(title, level, head_style)
  let item067 = line!(1136, 2, style = with { stroke = solid_stroke(accent, 2) })
  ~ label.left == page.left + 72
  ~ label.top == page.top - 56
  ~ item067.left == label.left
  ~ item067.right == page.right - 72
  ~ item067.top == label.bottom
  return enclose!(label, item067)
end

fn item068!(title: String) -> Placed<Group<Heading, Shape>>
  return item066!(title, 2)
end

fn item069!(title: String) -> Placed<Heading>
  let label = heading!(title, 1, item063)
  ~ label.left == page.left + 96
  ~ label.right == page.right - 96
  ~ label.center_y == page.center_y
  return label
end

fn item070!(title: String, subtitle: String, author: String) -> Placed<Group<Text, Text, Text, Shape>>
  let item071 = text!(title, item063)
  let item072 = text!(subtitle, item064)
  let item073 = text!(author, item065)
  let item067 = line!(160, 2, style = with { stroke = solid_stroke(accent, 2) })
  ~ item071.left == page.left + 72
  ~ item071.top == page.top - 148
  ~ item072.left == item071.left
  ~ item072.top == item071.bottom - 28
  ~ item073.left == item072.left
  ~ item073.top == item072.bottom - 40
  ~ item067.left == page.left + 72
  ~ item067.top == item073.bottom - 32
  return enclose!(item071, item072, item073, item067)
end

fn item074!(content: String) -> Placed<Text>
  let item075 = text!(content, theme.text with { size = 16, line_height = 20 })
  ~ item075.bottom == page.bottom + 20
  ~ item075.left == page.left + 60
  return item075
end

fn item076!(target: Page) -> Void
  let item075 = place!(page_number(style = theme.text), target = target)
  ~ item075.right == target.right - 24
  ~ item075.bottom == target.bottom + 20
end

fn/! item077(content: String, style: TextStyle = theme.text, config: LatexConfig = latex_config) -> Text
  let item078 = style with { color = c"#ff0000" }
  return native_text::text(content, item078, latex_config = config)
end