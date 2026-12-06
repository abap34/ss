import std:internal/kernel
import std:document/settings as settings
import std:theme/types as { ThemeOptions, Theme }

;; Updates the theme of a page or of the document. A patch such as
;; `theme(with { text.size = 30 })` applies to the theme the target has so
;; far; a whole Theme replaces it. Calls apply in source order. Pages
;; without a theme of their own read the document's: `page.theme` is the
;; effective theme.
fn theme(value: Patch<Theme>, target: Scope = current_scope()) -> Void
  target.theme = target.theme with value
end
