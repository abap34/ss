type Badge { label: String }

;; A badge reads the theme of the page it is placed on.
fn display(self: Placed<Badge>) -> Text
  let style = self.page.theme.text
  return text(self.value.label, style with style.headings.h6)
end

fn setup!(value: Theme) -> Void
  text!("Same unit")
  theme(value)
end
