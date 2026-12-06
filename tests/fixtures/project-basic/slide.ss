import "./parts" as *

page title
let heading = module_label!("Project fixture", c"#334455")
text!("ss.toml + LSP smoke", TextStyle {})
text!("v1", TextStyle {})
~ heading.top == page.top - 96
end
