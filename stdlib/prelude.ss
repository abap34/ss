;; The names every project and package module sees without an import.
;; The prelude re-exports them by selection only: open imports do not
;; re-export, so each name below is chosen explicitly.
import std:internal/kernel as {
  min,
  max,
}
import std:text as {
  Text,
  TextStyle,
  Font,
  TextMarkup,
  LatexConfig,
  Align,
  WrapMode,
  newline,
  link,
  text,
  text!,
}
import std:code as {
  Code,
  CodeStyle,
  code,
  code!,
  code_file,
  code_file!,
}
import std:latex as {
  Latex,
  latex,
  latex!,
}
import std:assets as {
  Image,
  ImageStyle,
  Pdf,
  PdfBox,
  Icon,
  image,
  image!,
  pdf,
  pdf!,
  icon,
  icon!,
}
import std:document as {
  current_page,
  current_document,
  current_scope,
  new_page,
  report_error,
  report_warning,
  format_page_number,
  speaker_notes,
  background,
  Heading,
  PageNumber,
  heading,
  heading!,
  page_number,
  page_number!,
}
import std:toc as {
  Toc,
  TocStyle,
  toc,
  toc!,
}
import std:graphics as {
  Shape,
  ShapeStyle,
  Stroke,
  Fill,
  Marker,
  shape,
  shape!,
  rectangle,
  rectangle!,
  circle,
  circle!,
  block_arrow,
  block_arrow!,
  speech_bubble,
  speech_bubble!,
  line,
  line!,
  elbow_line,
  elbow_line!,
  open_arrow_marker,
  no_fill,
  solid_fill,
  linear_fill,
  radial_fill,
  no_stroke,
  solid_stroke,
  dashed_stroke,
  dotted_stroke,
}
import std:layout as {
  place!,
  group,
  enclose!,
  constraints,
  hflow,
  vflow,
  margin,
  overflow,
  Insets,
  HorizontalFlow,
  VerticalFlow,
  OverflowPolicy,
}
import std:theme as {
  Theme,
  theme,
}
import std:query as {
  select,
  selection,
  filter,
  foreach,
  foreach_indexed,
  fold,
  join,
  first,
  count,
  is_empty,
  index_of,
  pages,
  previous_page,
  page_index,
  page_count,
}
import std:string as {
  to_string,
}
import std:themes/default as {
  ThemeOptions,
  default_theme,
}
