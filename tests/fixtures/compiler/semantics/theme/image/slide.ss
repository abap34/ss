import std:themes/default as *

page ok
  image!("asset.svg", default_theme().image with {
    box.stroke = solid_stroke(c"#315ca8", 1)
    box.padding_x = 17
  })
end
