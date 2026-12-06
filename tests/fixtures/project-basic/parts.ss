fn module_label!(text_value: String, color_name: Color = c"0.07,0.08,0.10") -> Placed<Text>
  return text!(text_value, TextStyle {} with {
    size = 24
    color = color_name
  })
end
