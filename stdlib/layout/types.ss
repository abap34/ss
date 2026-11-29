enum Align { left center right }

enum HorizontalFlow { left center right }

enum VerticalFlow { top center }

enum WrapMode { on off }

enum FitPolicy { warn error ignore }

type TextLayout {
  spacing_after: Number = 32
  left_inset: Number = 96
  right_inset: Number = 96
  wrap: WrapMode = WrapMode.on
}

type BlockLayout {
  spacing_after: Number = 32
  left_inset: Number = 96
  right_inset: Number = 96
}
