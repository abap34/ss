;; A table of contents: the headings of the document that `include`
;; selects, with the pages `format` names.
import std:internal/kernel using *
import std:internal/style using *
import std:internal/style using { TocStyle }
import std:internal/content as content
import std:document using *
import std:text using *

;; The title patches the style of a level 1 heading and the entries the text
;; style, after the theme's toc style and then `style`.
type Toc {
  title: String = "Contents"
  style: Patch<TocStyle> = with {}
  format: Page -> String = format_page_number
  include: Placed<Heading> -> Bool = (item: Placed<Heading>) |-> item.value.level == 1
}

fn display(self: Placed<Toc>) -> Group<content::Text, content::Text>
  let text_style = self.page.theme.text
  let style = self.page.theme.toc with self.value.style
  let headings = filter(select<Heading>(self.document), self.value.include)
  let format = self.value.format
  let separator = style.separator
  let body = join(headings, newline, (item: Placed<Heading>) |-> item.value.title ++ separator ++ format(item.page))
  let title = content::Text {
    content = content::TextContent { source = self.value.title, markup = TextMarkup.inline }
    style = content::heading_style(text_style, 1) with style.title
  }
  let entries = content::Text {
    content = content::TextContent { source = body, markup = TextMarkup.plain }
    style = text_style with style.entry
  }
  return title // entries
end

fn/! toc(title: String = "Contents", style: Patch<TocStyle> = with {}, format: Page -> String = format_page_number, include: Placed<Heading> -> Bool = (item: Placed<Heading>) |-> item.value.level == 1) -> Toc
  return Toc { title = title, style = style, format = format, include = include }
end
