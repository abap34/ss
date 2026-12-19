import std:prelude using *

fn make_body!(page_value: Page, label: String) -> Placed<Text>
  return place!(text(label), target = page_value)
end

fn add_to_pages!(doc: Document, label: String) -> Void
  foreach(pages(), (page_value: Page) |-> make_body!(page_value, label))
end
