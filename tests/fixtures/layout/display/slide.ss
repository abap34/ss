import std:prelude using *
import std:text using { TextStyle }

const body: TextStyle = TextStyle {} with {
  size = 28
  line_height = 36
  spacing_after = 28
}
const asset: ImageStyle = ImageStyle {} with {
  box.fill = solid_fill(c"1,1,1")
  box.padding_x = 12
  box.padding_y = 10
}

fn head!(title: String) -> Placed<Group<Heading, Shape>>
  let label = heading!(title, 3, body with { size = 40, line_height = 48 })
  let rule = line!(1136, 2)
  ~ label.left == page.left + 72
  ~ label.top == page.top - 56
  ~ rule.left == label.left
  ~ rule.top == label.bottom
  return enclose!(label, rule)
end

page list_and_pdf
  vflow(VerticalFlow.center)
  head!("Reachability analysis")
  text!("## Context-free conditions in program analysis", body)
  text!(<<
1. Analysis conditions often describe matching pairs of operations.
   - Examples include allocating and freeing memory, or acquiring and releasing a lock.
2. Function calls and returns also form matching pairs.
   - Conditions for analysis inside one procedure can be extended to analysis across procedure boundaries.
>>, body)
  |=|
  pdf!("list.pdf", style = asset with { scale = 0.75 })
end

page code_and_pdf
  vflow(VerticalFlow.center)
  head!("Field-sensitive analysis")
  text!("A false positive reports a leak even though no password can escape.", body)
  text!(<<
```c
struct Box { int f; int g; struct Box *next;};

int p = require_password();
struct Box *b = calloc(1, sizeof(struct Box));
b->g = 0;
b->f = p;
log(b->g);   // OK
log(b->f);   // Leak
```
>>, body)
  |=|
  pdf!("code.pdf", style = asset)
end
