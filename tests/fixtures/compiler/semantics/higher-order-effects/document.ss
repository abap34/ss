fn label(doc: Document) -> String
  if doc.horizontal_center_offset == 42
    return "marked"
  end
  return "missing"
end
document
  let callback = label
end
document
  let current = current_document()
  let value = callback(current)
  current.horizontal_center_offset = 42
  let output = text(value)
  place!(output, target = new_page("main"))
end
