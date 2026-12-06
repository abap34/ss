import "./components" as ui
import std:theme as appearance

const regular: Theme = Theme {} with {
  text.size = 21
  text.headings.h2 with { size = 27 }
  code.size = 17
  text.headings.h6 with { size = 13 }
}
const shared: Text = text("Shared")

page first
  place!(shared)
  heading!("Subsection", 2)
  place!(ui::Badge { label = "Badge" })
end

page second
  place!(shared)
  text!("Explicit", TextStyle {} with { size = 12 })
  place!(ui::Badge { label = "Badge" })
  code!("return 1")
  heading!("Subsection", 2)
  let large = current_document().theme with {
    text.size = 35
    text.headings.h2 with { size = 39 }
    code.size = 22
    text.headings.h6 with { size = 19 }
  }
  background(solid_fill(c"#445566"))
  ui::setup!(large)
end

page third
  place!(shared)
end

document
  appearance::theme(regular)
  background(solid_fill(c"#112233"))
end
