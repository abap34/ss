fn/! body(content: String, style: TextStyle = presentation.text) -> Text
  return text(content, style)
end

page main
  body!("Forward theme")
end

const presentation: Theme = Theme {} with { text.size = 22 }
