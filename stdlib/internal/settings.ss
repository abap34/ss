import std:theme/types as { Theme }
import std:layout/types as { HorizontalFlow, VerticalFlow, FitPolicy }

type PageSettings {
  theme: Theme = Theme {}
  fit: FitPolicy = FitPolicy.warn
  notes: String = ""
  layout_h: HorizontalFlow = HorizontalFlow.left
  layout_h_center_offset: Number = 0
  layout_v: VerticalFlow = VerticalFlow.center
  layout_v_center_offset: Number = 0
  background_fill: Color? = none
}
