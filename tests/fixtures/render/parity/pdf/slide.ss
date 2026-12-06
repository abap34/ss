import std:assets as { pdf!, PdfPageBox }
import std:graphics as { BoxStyle }

page embedded_pdf
let picture = pdf!("asset.pdf", with { scale = 0.72 chrome = BoxStyle {} }, 2, PdfPageBox.crop)
~ picture.left == page.left + 312
~ picture.top == page.top - 168
end

page embedded_pdf_media
let picture = pdf!("asset.pdf", with { scale = 0.72 chrome = BoxStyle {} }, 2, PdfPageBox.media)
~ picture.left == page.left + 312
~ picture.top == page.top - 168
end
