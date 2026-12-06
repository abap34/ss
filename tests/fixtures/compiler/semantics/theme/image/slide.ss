import std:themes/default as *

page ok
  image!("asset.svg", default_theme().image with {
    chrome.stroke = solid_stroke(c"#315ca8", 1)
    chrome.padding_x = 17
  })
end
