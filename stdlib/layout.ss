import std:internal/kernel as { group, enclose!, constraints }
import std:internal/kernel
import std:layout/types as { HorizontalFlow, VerticalFlow, FitPolicy, TextLayout, BlockLayout }
import std:internal/style as { Align, WrapMode, Insets }
import std:internal/settings as settings

;; Flow settings apply to the page or document block that calls them, or to
;; an explicit target.
fn hflow(policy: HorizontalFlow, center_offset: Number = 0, target: Scope = current_scope()) -> Void
  target.layout_h = policy
  target.layout_h_center_offset = center_offset
end

fn vflow(policy: VerticalFlow, center_offset: Number = 0, target: Scope = current_scope()) -> Void
  target.layout_v = policy
  target.layout_v_center_offset = center_offset
end

fn place!<T>(value: T, target: Page = current_page()) -> Placed<T>
  return place_on!(target, value)
end
