page vector_image
let heading = heading!("Explicit SVG resource", 1, TextStyle {})
let picture = image!("asset.svg", ImageStyle {} with { scale = 0.72 })
~ heading.left == page.left + 96
~ heading.top == page.top - 72
~ picture.left == page.left + 208
~ picture.top == heading.bottom - 56
end
