fn mark(doc: Document) -> Void
  doc.horizontal_center_offset = 42
end
fn apply_to(doc: Document, callback: Document -> Void) -> Void = callback(doc)
fn label(doc: Document) -> String
  if doc.horizontal_center_offset == 42
    return "marked"
  end
  return "missing"
end
page main
  text!(label(current_document()))
  apply_to(current_document(), mark)
end
