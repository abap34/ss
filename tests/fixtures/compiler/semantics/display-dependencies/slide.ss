type Label { format: () -> String }
fn formatter(prefix: String) -> () -> String
  return () |-> prefix ++ to_string(current_document().layout_h_center_offset)
end
fn display(self: Placed<Label>) -> Text = text(self.value.format())
page main
  place!(Label { format = formatter("A") })
end
document
  current_document().layout_h_center_offset = 42
end
