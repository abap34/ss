import "./theme" as deck

type Claim { title: String }

fn display(self: Placed<Claim>) -> Text
  let claims = select<Claim>(self.document)
  return text("Claim " ++ to_string(index_of(self, claims) ?? 0) ++ ": " ++ self.value.title)
end

fn footnote!(content: String) -> Placed<Text>
  let item = text!(content, deck::footnote_style(current_page().theme))
  ~ item.left == page.left + 72
  ~ item.bottom == page.bottom + 32
  return item
end

fn add_page_number!(target: Page) -> Void
  let item = place!(page_number(), target = target)
  ~ item.right == target.right - 32
  ~ item.bottom == target.bottom + 32
end

fn add_pageno_all!(doc: Document) -> Void
  let pages = pages()
  foreach(pages, (page: Page) |-> add_page_number!(page))
end
