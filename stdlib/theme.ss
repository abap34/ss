import std:document/settings as settings
import std:theme/types as { ThemeOptions, Theme }

;; Sets the theme of a page or of the document. Pages without a theme of
;; their own read the document's: `page.theme` is the effective theme.
fn theme(value: Theme, target: Scope = current_scope()) -> Void
  target.theme = value
end
