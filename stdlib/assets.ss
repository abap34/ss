;; Images, PDF pages and icons, and the files of a project. The style patch
;; applies to the page theme's image style.
import std:internal/kernel as { read_text, asset_path }
import std:internal/style as { ImageStyle, PdfBox }
import std:internal/content as { Image }
import std:internal/content as content

type Pdf {
  path: String
  page: Number = 1
  box: PdfBox = PdfBox.crop
  style: Patch<ImageStyle> = with {}
}

;; A Font Awesome icon, named with its style, as "fa-solid:house",
;; "fa-regular:bell" or "fa-brands:github".
type Icon {
  name: String
  style: Patch<ImageStyle> = with {}
}

fn display(self: Placed<Pdf>) -> Image
  return Image {
    source = content::ImageSource {
      kind = content::ImageSourceKind.pdf
      source = self.value.path
      pdf_page = self.value.page
      pdf_box = self.value.box
    }
    style = self.value.style
  }
end

fn display(self: Placed<Icon>) -> Image
  return Image {
    source = content::ImageSource { kind = content::ImageSourceKind.icon, source = self.value.name }
    style = self.value.style
  }
end

fn/! image(path: String, style: Patch<ImageStyle> = with {}) -> Image
  return Image { source = content::ImageSource { source = path }, style = style }
end

fn/! pdf(path: String, page: Number = 1, box: PdfBox = PdfBox.crop, style: Patch<ImageStyle> = with {}) -> Pdf
  return Pdf { path = path, page = page, box = box, style = style }
end

fn/! icon(name: String, style: Patch<ImageStyle> = with {}) -> Icon
  return Icon { name = name, style = style }
end
