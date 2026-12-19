import "./parts" using *

page title
let heading = module_label!("Project fixture", c"#334455")
text!("ss.toml + LSP smoke", with { color = c"#556677" })
text!("v1", with { size = 18 })
~ heading.top == page.top - 96
end
