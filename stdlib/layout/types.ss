import std:internal/style as { Align, WrapMode }

enum HorizontalFlow { left center right }

enum VerticalFlow { top center }

enum OverflowPolicy { warn error ignore }

type TextLayout {
  spacing_after: Number = 32
  wrap: WrapMode = WrapMode.on
}

type BlockLayout {
  spacing_after: Number = 32
}
