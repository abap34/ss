fn module_label!(content: String, color: Color = c"0.07,0.08,0.10") -> Placed<Text>
  return text!(content, with {
    size = 24
    color = color
  })
end
