;; std:internal/settings: the settings of a page, or of the document for
;; pages without their own. A page reads its own value, then the document's,
;; then the default below. The kernel reads every field but `theme`, which
;; only displays read.
import std:internal/style using *

type PageSettings {
  theme: Theme = Theme {}
  background: Fill = Fill { kind = FillKind.solid, color = c"#ffffff" }
  ;; Flowed objects lie between the left and right margins; vertical flow
  ;; starts below the top margin and centers between the top and bottom.
  margin: Insets = Insets { left = 80, right = 80, top = 60, bottom = 60 }
  horizontal_flow: HorizontalFlow = HorizontalFlow.left
  horizontal_center_offset: Number = 0
  vertical_flow: VerticalFlow = VerticalFlow.center
  vertical_center_offset: Number = 0
  overflow: OverflowPolicy = OverflowPolicy.warn
  speaker_notes: String = ""
}
