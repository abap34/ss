import std:text as content
import std:text using { TextStyle }
import std:layout using { WrapMode }

type Heading {
  title: String
}

fn/! heading(title: String) -> Heading = Heading { title = title }

fn display(self: Placed<Heading>) -> content::Text
  return content::text(self.value.title ++ " / page " ++ to_string(page_index(self.page)), TextStyle { wrap = WrapMode.off })
end

page first
  let input = Heading { title = "**Typed** heading" }
  let a = place!(input)
  let b = place!(input)
  ~ a.left == page.left + 48
  ~ b.left == a.right + 24
  ~ b.center_y == a.center_y
end

page second
  let item = heading!("Second")
  ~ item.left == page.left + 48
end
