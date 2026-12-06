import std:code as code_api

const patch: String = <<
--- a/sample.txt
+++ b/sample.txt
@@ -1,2 +1,2 @@
-removed text
+added text
 unchanged context
!changed text
>>

page code
  code!(patch, "diff")
end

page markdown
  text!("```diff" ++ newline ++ patch ++ newline ++ "```")
end

page custom
  let colors = code_api::SyntaxColors {
    addition = c"#118833"
    deletion = c"#bb2233"
    change = c"#aa7700"
    addition_fill = c"#d5f5e3"
    deletion_fill = c"#fadbd8"
    change_fill = c"#fcf3cf"
  }
  code!(patch, "diff", CodeStyle {} with { colors = colors })
end

page dark
  code!(patch, "diff", CodeStyle {} with code_api::github_dark)
end

page no_background
  code!(patch, "diff", CodeStyle {} with {
    colors = code_api::SyntaxColors {}
  })
end
