import std:internal/kernel
import std:text/content as { Text, TextContent, text_content }
import std:text/types as { TextParseMode, SemanticRole, TextSemantics }
import std:text/style as { TextBlockStyle }

type PageNumber {
  format: (Page, Document) -> String = format_page_number
  style: Patch<TextBlockStyle> = with {}
}

fn format_page_number(page: Page, document: Document) -> String
  return to_string(page_index(page)) ++ "/" ++ to_string(page_count())
end

fn display(self: Placed<PageNumber>) -> Text
  return Text {
    content = TextContent { source = self.value.format(self.page, self.document) parse = TextParseMode.plain }
    style = self.page.theme.text with { size = 13 line_height = 16 } with self.value.style
  }
end

type Heading {
  title: String
  level: Number = 1
  style: Patch<TextBlockStyle> = with {}
}

fn heading_text(title: String, level: Number, style: Patch<TextBlockStyle> = with {}) -> Text
  return Text { content = TextContent { source = title parse = TextParseMode.inline heading_level = level } style = style }
end

fn display(self: Placed<Heading>) -> Text
  return heading_text(self.value.title, self.value.level, self.value.style) with {
    semantics = TextSemantics { role = SemanticRole.heading heading_level = self.value.level }
  }
end
