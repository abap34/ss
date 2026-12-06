import std:text/types as { MarkdownAppearance, TableAppearance, ListAppearance, QuoteAppearance, InlineCodeAppearance }

fn link(label: String, href: String) -> String
  return "[" ++ label ++ "](" ++ href ++ ")"
end
