import std:assets as assets
import std:text as text_api

const symbol: assets::Icon = assets::icon("fa-solid:star", assets::ImageStyle {} with { tint = c"#2563eb" })

type Badge { label: String symbol: assets::Icon }
fn display(self: Placed<Badge>) -> Group<assets::Icon, text_api::Text>
  return (self.value.symbol // text_api::text(self.value.label)) with { gap = 20 }
end

page styles
  let title = place!(text_api::text("# Immutable icons"))
  let original = place!(symbol)
  let changed = place!(symbol with { name = "fa-solid:heart", style with { tint = c"#db2777", scale = 1.5 } })
  let constrained = place!(symbol)
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ original.left == title.left
  ~ original.top == title.bottom - 48
  ~ changed.left == original.right + 64
  ~ changed.top == original.top
  ~ constrained.left == changed.right + 64
  ~ constrained.top == original.top
  ~ constrained.width == 36
  ~ constrained.height == 36
end

page reused
  let title = place!(text_api::text("# Reusable components"))
  let tally = place!(text_api::text("Icons: " ++ to_string(count(select<assets::Icon>(current_page())))))
  let badges = place!((
    Badge { label = "Original", symbol = symbol } ||
    Badge { label = "Independent copy", symbol = symbol }
  ) with { gap = 64 })
  ~ title.left == page.left + 64
  ~ title.top == page.top - 48
  ~ tally.left == title.left
  ~ tally.top == title.bottom - 32
  ~ badges.left == title.left
  ~ badges.top == tally.bottom - 48
end
