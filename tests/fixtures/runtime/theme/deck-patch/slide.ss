const accent: Color = c"#2468ac"
const deck_theme: Theme = Theme {} with {
  text.font.family = "Fixture Sans"
  text.color = c"#102030"
  text.markdown.link.color = accent
  text.markdown.bold.color = accent
  text.markdown.quote.color = c"#708090"
  code.font.family = "Fixture Mono"
}

document
  theme(deck_theme)
end

page title_settings
  text!("SettingsTitle", deck_theme.text)
  text!("SettingsAuthor", deck_theme.text)
end
page body_settings
  let heading = heading!("SettingsHead", 1, deck_theme.text with { color = accent })
  let body = text!("## SettingsHeading
SettingsBody with `inline code`.", deck_theme.text)
  let original = text!("OriginalTheme", TextStyle {})
  let font_only = text!("FontOnly", TextStyle {} with { font.family = "Fixture Sans" })
  ~ body.top == heading.bottom - 24
  ~ original.top == body.bottom - 24
  ~ font_only.top == original.bottom - 24
  let number = page_number!()
  ~ number.right == page.right - 24
  ~ number.bottom == page.bottom + 20
end
