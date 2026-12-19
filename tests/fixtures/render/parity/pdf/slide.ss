import std:assets using { pdf!, PdfBox }
import std:graphics using { BoxStyle }

page embedded_pdf
let picture = pdf!("asset.pdf", 2, PdfBox.crop, style = with { scale = 0.72, box = BoxStyle {} })
~ picture.left == page.left + 312
~ picture.top == page.top - 168
end

page embedded_pdf_media
let picture = pdf!("asset.pdf", 2, PdfBox.media, style = with { scale = 0.72, box = BoxStyle {} })
~ picture.left == page.left + 312
~ picture.top == page.top - 168
end
