;; Themes: the styles displays read from the page.
import std:internal/kernel using *
import std:internal/style using { Theme }
import std:internal/settings using *

;; Updates the theme of a page or of the document. A patch such as
;; `theme(with { text.size = 30 })` applies to the theme the target has so
;; far; a whole Theme replaces it. Calls apply in source order. Pages
;; without a theme of their own read the document's: `page.theme` is the
;; effective theme.
fn theme(value: Patch<Theme>, target: Scope = current_scope()) -> Void
  target.theme = target.theme with value
end
