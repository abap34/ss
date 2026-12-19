;; Pages, headings, page numbers and the settings of pages and documents.
import std:internal/kernel using *
import std:internal/kernel using { current_page, current_document, current_scope, new_page, report_error, report_warning }
import std:internal/style using *
import std:internal/content as content
import std:internal/settings using *

;; Speaker notes of a page, or of the document for pages without their own.
fn speaker_notes(text: String, target: Scope = current_scope()) -> Void
  target.speaker_notes = text
end

;; The paint behind every object of a page, or of the document's pages.
fn background(fill: Fill, target: Scope = current_scope()) -> Void
  target.background = fill
end

;; A heading of level 1 to 6. Its style is the theme's text style with the
;; patch the text style's `headings` give its level, then `style`. Placing a
;; heading of another level reports `InvalidHeadingLevel`.
type Heading {
  title: String
  level: Number = 1
  style: Patch<TextStyle> = with {}
}

fn display(self: Placed<Heading>) -> content::Text
  return content::Text {
    content = content::TextContent { source = self.value.title, markup = TextMarkup.inline }
    style = content::heading_style(self.page.theme.text, self.value.level) with self.value.style
    semantics = content::TextSemantics { role = content::SemanticRole.heading, heading_level = self.value.level }
  }
end

fn/! heading(title: String, level: Number = 1, style: Patch<TextStyle> = with {}) -> Heading
  return Heading { title = title, level = level, style = style }
end

;; The page number of the page it is placed on. Its style is the theme's
;; text style with the theme's page_number patch, then `style`.
type PageNumber {
  format: Page -> String = format_page_number
  style: Patch<TextStyle> = with {}
}

;; "3/10": the page's position and the number of pages.
fn format_page_number(page: Page) -> String
  return to_string(page_index(page)) ++ "/" ++ to_string(page_count())
end

fn display(self: Placed<PageNumber>) -> content::Text
  let theme = self.page.theme
  return content::Text {
    content = content::TextContent { source = self.value.format(self.page), markup = TextMarkup.plain }
    style = theme.text with theme.page_number with self.value.style
  }
end

fn/! page_number(format: Page -> String = format_page_number, style: Patch<TextStyle> = with {}) -> PageNumber
  return PageNumber { format = format, style = style }
end
