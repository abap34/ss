import std:assets as assets
import std:text as text_api

type Sheet {
  content: assets::Pdf
}

fn display(self: Placed<Sheet>) -> assets::Pdf = self.value.content

const content: assets::Pdf = assets::Pdf {
  path = "asset.pdf"
  page = 2
  style = assets::ImageStyle {} with {
    scale = 0.8
    box.padding_x = 8
    box.padding_y = 8
    box.stroke = solid_stroke(c"#334155", 1)
  }
}

page boxes
  let unused = assets::Pdf { path = "unplaced.pdf" }
  let title = place!(text_api::text("# PDF crop and media boxes"))
  let crop = place!(content)
  let media = place!(content with { box = assets::PdfBox.media })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ crop.left == title.left
  ~ crop.top == title.bottom - 32
  ~ media.left == crop.right + 48
  ~ media.top == crop.top
end

page first_sheet
  let title = place!(text_api::text("# First PDF page returned by a display"))
  let wrapped = place!(Sheet { content = content with { page = 1 } })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ wrapped.left == title.left
  ~ wrapped.top == title.bottom - 32
end
