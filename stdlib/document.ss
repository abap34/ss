import std:internal/kernel as { current_page, current_document, current_scope, new_page, report_error, report_warning }
import std:document/numbering as { number_of }
import std:document/content as { PageNumber, format_page_number, Heading }
import std:internal/settings
import std:text/style

;; Speaker notes of a page, or of the document for pages without their own.
fn speaker_notes(text: String, target: Scope = current_scope()) -> Void
  target.notes = text
end

fn/! pageno(style: Patch<TextBlockStyle> = with {}, format: (Page, Document) -> String = format_page_number) -> PageNumber
  return PageNumber { style = style format = format }
end

fn/! heading(title: String, level: Number = 1, style: Patch<TextBlockStyle> = with {}) -> Heading
  return Heading { title = title level = level style = style }
end
