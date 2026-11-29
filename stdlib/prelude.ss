;; Common authoring functions. Implementation callbacks stay in their modules.
import std:graphics/types
import std:math/types
import std:assets/types
import std:layout/types
import std:code/style
import std:assets/style
import std:text/style
import std:components/toc/style
import std:code/types
import std:text/types
import std:graphics/paint/types
import std:theme as { theme!, document_theme, theme_for }
import std:theme/types
import std:layout as {
  place!,
  hflow,
  hflow_doc,
  vflow,
  vflow_doc,
}
import std:text as {
  Text,
  TextContent,
  TextContentKind,
  text_content,
  TextSemantics,
  SemanticRole,
  default_text_style,
  NEWLINE,
  text,
  text!,
}
import std:code as {
  Code,
  code,
  code!,
  code_file,
  code_file!,
}
import std:math as {
  Latex,
  Math,
  math,
  math!,
  latex,
  latex!,
}
import std:assets as {
  Image,
  ImageSource,
  ImageSourceKind,
  image_source,
  Pdf,
  Icon,
  image,
  image!,
  pdf,
  pdf!,
  icon,
  icon!,
}
import std:components/toc as {
  toc,
  toc!,
  Toc,
}
import std:document as {
  Heading,
  PageNumber,
  note!,
  heading,
  heading!,
  number_of,
  pageno,
  pageno!,
}
import std:themes/default as {
  default_theme,
}
import std:query as {
  previous_page,
  selection,
  filter,
  doc_pages,
  pages,
}
import std:graphics as {
  PathShape,
  rectangle,
  rectangle!,
  circle,
  circle!,
  line,
  line!,
}
import std:graphics/paint as {
  no_stroke,
  solid_stroke,
  vector_style,
  no_fill,
  solid_fill,
}
