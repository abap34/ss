page raster_image
let heading = heading!("Raster image", 1, TextStyle {})
let picture = image!("asset.png", ImageStyle {} with { scale = 0.7 })
~ heading.left == page.left + 96
~ heading.top == page.top - 72
~ picture.left == page.left + 256
~ picture.top == heading.bottom - 56
end
