import std:text/style as { TextBlockStyle }

type TocStyle {
  title: Patch<TextBlockStyle> = with {}
  entries: Patch<TextBlockStyle> = with {}
}
