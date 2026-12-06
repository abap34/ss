import std:text/types as { FontFace }
import std:internal/style as { BoxStyle, Fill, FillKind }
import std:code/types as { CodeColors }

type CodeAppearance {
  font: FontFace = FontFace { family = "monospace" }
  size: Number = 16
  line_height: Number? = none
  chrome: BoxStyle = BoxStyle { padding_x = 12 padding_y = 10 }
  line_highlight_fill: Fill = Fill { kind = FillKind.solid color = c"#fff2a8" }
  colors: CodeColors = CodeColors {}
}
