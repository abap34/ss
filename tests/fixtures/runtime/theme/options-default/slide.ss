import std:themes/default as base

const deck_theme: Theme = base::default_theme(ThemeOptions {
  font_family = "Fixture Sans"
  code_font_family = "Fixture Mono"
  text_color = c"#102030"
  accent_color = c"#2468ac"
  muted_color = c"#708090"
})

document
  theme(deck_theme)
end

page title_settings
  text!("SettingsTitle", deck_theme.text)
  text!("SettingsAuthor", deck_theme.text)
end
page body_settings
  let heading = heading!("SettingsHead", 1, deck_theme.text with { color = c"#2468ac" })
  let body = text!("## SettingsHeading
SettingsBody with `inline code`.", deck_theme.text)
  let original = text!("OriginalTheme", base::default_theme().text)
  let font_only = text!("FontOnly", base::default_theme(ThemeOptions { font_family = "Fixture Sans" }).text)
  ~ body.top == heading.bottom - 24
  ~ original.top == body.bottom - 24
  ~ font_only.top == original.bottom - 24
  let number = page_number!()
  ~ number.right == page.right - 24
  ~ number.bottom == page.bottom + 20
end
