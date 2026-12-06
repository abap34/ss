import std:themes/default as *

page ok
  let body = text!("## Heading", TextStyle {} with {
    size = 19
    headings.h2 = with { size = 35 color = c"#157a2b" }
    headings.h6 = with { size = 17 }
  })
end
