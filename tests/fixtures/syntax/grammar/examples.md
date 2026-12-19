# Syntax grammar examples

These parser fixtures remain available without the local design notes.

Quoted strings preserve backslashes and literal line feeds. Block text uses
`<<` and `>>`. The `std:text` constant `newline` contains exactly one line feed
and is also available through `std:prelude`.

<!-- syntax: accept module -->
```ss
import std:text using { newline }
const formula: String = "$L \to L$"
const lines: String = "First" ++ newline ++ "Second"
```

<!-- syntax: accept expression -->
```ss
style.marker?.nested?.width ?? 0
```

<!-- syntax: accept expression -->
```ss
(style.marker ?? Marker {}).width
```

<!-- syntax: reject expression ExpectedMemberName -->
```ss
style?.
```

<!-- syntax: accept expression -->
```ss
style with {}
```

<!-- syntax: accept expression -->
```ss
style with {
  ;; No fields are updated.
  ;; The closing brace is still required.
}
```

<!-- syntax: accept expression -->
```ss
style with { body.size = 20, body.color = c"#123456", }
```

A comma or a line break separates the fields of a patch or a record literal,
and a comma may follow the last field. A field that follows another on the
same line needs the comma.

<!-- syntax: accept expression -->
```ss
style with {
  body.size = 20
  body.color = c"#123456"
}
```

<!-- syntax: reject expression ExpectedFieldSeparator -->
```ss
style with { body.size = 20 body.color = c"#123456" }
```

<!-- syntax: reject expression ExpectedFieldSeparator -->
```ss
Card { title = "A" detail = "B" }
```

<!-- syntax: reject expression ExpectedIdentifier -->
```ss
style with {,}
```

<!-- syntax: reject module ExpectedPunctuation -->
```ss
page Incomplete
let value = style with {
```

A base-less `with { … }` is a patch: its record type comes from the expected
type. `path with patch` patches a field's current value, and `base with patch`
applies a patch value. `with` associates to the left.

<!-- syntax: accept expression -->
```ss
with { size = 20, font with { weight = 700 } }
```

<!-- syntax: accept expression -->
```ss
theme with overrides with { text.size = 20 }
```

<!-- syntax: accept expression -->
```ss
with { text with local.text, page.margin = 2 }
```

<!-- syntax: reject expression ExpectedPunctuation -->
```ss
with { size }
```

<!-- syntax: accept expression -->
```ss
text "A"
  ||
  (text <<
B
>>
    // text "C")
```

<!-- syntax: accept expression -->
```ss
a
;; Continue the same expression.
|=|
b |=| c
```

<!-- syntax: accept expression -->
```ss
a /=/ (b || c)
```

<!-- syntax: reject expression MixedCompositionDirections -->
```ss
a || b
// c
```

<!-- syntax: reject module ExpectedExpression -->
```ss
page Separate
let a = text("A");
|| text("B")
end
```

<!-- syntax: accept module -->
```ss
import std:prelude using { text, text!, place!, }
type Empty {}
type Style { size: Number = 20; color: Color = c"black" }
enum Align { left center right }
type Card {
  style: Style
}
const identity: (Number) -> Number = (x: Number) |-> x
fn consume(value: (Page -> Placed<Card>)?, items: Selection<Placed<Card>>) -> Void
  return
end
fn make(style: Style = Style {}) -> Style = style with {}
fn/! caption(label: String) -> Text = text(label)
document
end
page "Grammar examples"
  let a = text("A")
  let b = text "B"
  ~ a.left == page.left + 40
  ~ a.width == 100
  ~!~ a.top
  a.content = "Updated"
  if true
    text! // This is literal text.
  else
    place!(a || b)
  end
end
```

<!-- syntax: accept expression -->
```ss
text << ;; Header comment
A >> stays in the string
>> || text("B")
```

<!-- syntax: accept expression -->
```ss
text(<<
>>)
```

<!-- syntax: accept expression -->
```ss
<<
Literal text
>>
```

<!-- syntax: reject expression UnterminatedBlockString -->
```ss
text <<
Missing closing delimiter
```

<!-- syntax: accept expression -->
```ss
((x: Number, y: Number) |-> x + y)(1, 2)
```

<!-- syntax: accept expression -->
```ss
()
  |->
  text("A")
```

<!-- syntax: reject expression ExpectedIdentifier -->
```ss
[a, b]
```

<!-- syntax: reject module ImportMustBeAtTop -->
```ss
page First
end
import std:prelude
```

<!-- syntax: reject module ExpectedIdentifier -->
```ss
import std:prelude using {}
```

<!-- syntax: reject module RequiredParameterAfterDefault -->
```ss
fn invalid(a: Number = 1, b: Number) -> Number = a
```

<!-- syntax: reject module ExpectedReturn -->
```ss
fn invalid() -> Number
end
```

<!-- syntax: reject module ExpectedLineBreak -->
```ss
page Invalid
if true then
end
end
```

<!-- syntax: reject expression ExpectedIdentifier -->
```ss
.5
```

<!-- syntax: reject expression ExpectedIdentifier -->
```ss
+1
```

<!-- syntax: accept expression -->
```ss
c"#123456"
```

<!-- syntax: accept expression -->
```ss
a ?? b + c
```

<!-- syntax: accept expression -->
```ss
a + b ?? c
```

<!-- syntax: reject module ExpectedTypeAnnotation -->
```ss
type Direction = left |
right
```

<!-- syntax: reject expression ExpectedMemberName -->
```ss
value.
field
```

## Numeric comparisons

Numeric comparisons return `Bool` and bind less tightly than arithmetic.
Chained comparisons parse left to right and fail numeric type checking because
an intermediate result has type `Bool`. Constraint statements keep their
separate `~ target == source` syntax. Conditional blocks use a newline and `end`.

<!-- syntax: accept expression -->
```ss
phase + 1 == 2
```

<!-- syntax: accept expression -->
```ss
phase!=2
```

<!-- syntax: accept module -->
```ss
fn stop(phase: Number) -> Void
  if phase <= 2
    return
  end
end
```

`??` is right-associative and binds weaker than `++` and stronger than
comparisons, so `a ?? b ++ c` is `a ?? (b ++ c)` and `c + a ?? b` is
`(c + a) ?? b`.

<!-- syntax: accept expression -->
```ss
title ?? "Untitled" ++ suffix == "x"
```

Logical operators are the reserved words `and`, `or` and `not`. `and` and
`or` evaluate their right operand only when the left operand does not decide
the result. They bind weaker than selections and comparisons:
`or` < `and` < `not` < `|` < `&` < comparisons.

<!-- syntax: accept expression -->
```ss
not ready and count > 0 or fallback
```

<!-- syntax: reject expression PrefixBangNegation -->
```ss
!ready
```

Arguments are positional, then named: `name = value` after the positional
arguments. A named argument may skip parameters that have defaults; each
name occurs once.

<!-- syntax: accept expression -->
```ss
rectangle!(160, height = 100, style = with { fill = solid_fill(c"red") })
```

<!-- syntax: reject expression PositionalAfterNamedArgument -->
```ss
rectangle!(width = 160, 100)
```

<!-- syntax: reject expression DuplicateArgument -->
```ss
rectangle!(width = 160, width = 100)
```
