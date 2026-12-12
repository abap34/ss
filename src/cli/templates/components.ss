import "./theme" as deck

fn cover!(title: String, author: String) -> Placed<Group<Text, Text>>
  let content = (text!(title, with { size = 56, line_height = 68 }) // text!(author)) with { gap = 32 }
  ~ content.left == page.left + 80
  ~ content.right == page.right - 80
  ~ content.center_y == page.center_y

  return content
end

fn footnote!(content: String) -> Placed<Text>
  let note = text!(content, deck::footnote_style)

  ~ note.left == page.left + 80
  ~ note.right == page.right - 80
  ~ note.bottom == page.bottom + 32

  return note
end
