;; Every display on the default theme, with nothing set.
page defaults
  heading!("DefaultHeading")
  text!(<<
DefaultBody with **bold** and a [link](https://example.com).

> DefaultQuote
>>)
  code!("let x = 1", "javascript")
  page_number!()
end
