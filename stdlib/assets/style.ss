import std:layout/types as { BlockLayout }
import std:internal/style as { Align, BoxStyle }

type ImageStyle {
  scale: Number = 1
  align: Align? = none
  tint: Color? = none
  layout: BlockLayout = BlockLayout {}
  chrome: BoxStyle = BoxStyle {}
}
