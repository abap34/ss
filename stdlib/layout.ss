import std:internal/kernel using { group, enclose!, constraints }
import std:internal/kernel using *
import std:internal/style using { Align, WrapMode, Insets, HorizontalFlow, VerticalFlow, OverflowPolicy }
import std:internal/settings as settings

;; Layout settings apply to the page or document block that calls them, or
;; to an explicit target.
fn hflow(flow: HorizontalFlow, center_offset: Number = 0, target: Scope = current_scope()) -> Void
  target.horizontal_flow = flow
  target.horizontal_center_offset = center_offset
end

fn vflow(flow: VerticalFlow, center_offset: Number = 0, target: Scope = current_scope()) -> Void
  target.vertical_flow = flow
  target.vertical_center_offset = center_offset
end

;; Updates the margins flowed objects keep from the page edges:
;; `margin(with { left = 64 })` changes only the left margin.
fn margin(value: Patch<Insets>, target: Scope = current_scope()) -> Void
  target.margin = target.margin with value
end

;; What to report when objects leave the page.
fn overflow(policy: OverflowPolicy, target: Scope = current_scope()) -> Void
  target.overflow = policy
end

fn place!<T>(value: T, target: Page = current_page()) -> Placed<T>
  return place_on!(target, value)
end
