;; std:internal/kernel: the primitive operations of the ss kernel.
;;
;; Generated from src/language/registry.zig by `zig build kernel-source`;
;; do not edit. The module declares nothing in ss source: its exports are
;; the primitives below. Programs use them through the prelude and the
;; public modules named for each one; only the standard library imports
;; this module.

;; fn current_page() -> Page
;;   Return the page of the enclosing page block; a document block has none.
;;   Public in std:document.

;; fn current_document() -> Document
;;   Return the document.
;;   Public in std:document.

;; fn current_scope() -> Scope
;;   Return the page of the enclosing page block, or the document in a document block.
;;   Public in std:document.

;; fn select<T>(scope: Scope | Placed<Any>) -> Selection<Placed<T>>
;;   Select typed placements within a document, page, or placement subtree.
;;   Public in std:query.

;; fn selection<T>(placement: Placed<T>) -> Selection<Placed<T>>
;;   Return a placement as a one-element Selection of its own type.
;;   Public in std:query.

;; fn previous_page(page: Page) -> Page?
;;   Return the previous page, or none for the first page.
;;   Public in std:query.

;; fn pages() -> Selection<Page>
;;   Select all pages of the document in page order.
;;   Public in std:query.

;; fn min(a: Number, b: Number) -> Number
;;   Return the smaller number.
;;   Public in the prelude.

;; fn max(a: Number, b: Number) -> Number
;;   Return the larger number.
;;   Public in the prelude.

;; fn to_string(value: Number) -> String
;;   Convert a number to a string.
;;   Public in std:string.

;; fn replace(text: String, pattern: String, replacement: String) -> String
;;   Replace every occurrence of a string.
;;   Public in std:string.

;; fn contains(text: String, part: String) -> Bool
;;   Return whether a string contains another string.
;;   Public in std:string.

;; fn before(text: String, separator: String) -> String
;;   Return the text before the first occurrence of a separator, or the whole text.
;;   Public in std:string.

;; fn after(text: String, separator: String) -> String
;;   Return the text after the first occurrence of a separator, or the empty string.
;;   Public in std:string.

;; fn read_text(path: String) -> String
;;   Read a text file from the asset base directory.
;;   Public in std:assets.

;; fn asset_path(path: String) -> String
;;   Resolve a path relative to the current source module against the asset base directory.
;;   Public in std:assets.

;; fn foreach<T, U>(items: Selection<T>, action: T -> U) -> Selection<T>
;;   Call an action once for every item of a Selection snapshot and return the Selection.
;;   Public in std:query.

;; fn filter<T>(items: Selection<T>, predicate: T -> Bool) -> Selection<T>
;;   Keep the items of a Selection that satisfy a predicate, in order.
;;   Public in std:query.

;; fn foreach_indexed<T, U>(items: Selection<T>, action: (T, Number) -> U) -> Selection<T>
;;   Call an action once for every item of a Selection snapshot with its one-based index and return the Selection.
;;   Public in std:query.

;; fn fold<T, A>(items: Selection<T>, initial: A, step: (A, T) -> A) -> A
;;   Fold a Selection snapshot into a value of the initial value's type.
;;   Public in std:query.

;; fn join<T>(items: Selection<T>, separator: String, format: T -> String) -> String
;;   Format the items of a Selection snapshot as strings and join them with a separator.
;;   Public in std:query.

;; fn first<T>(items: Selection<T>) -> T
;;   Return the first item of a Selection; on an empty Selection the call fails with EmptySelection.
;;   Public in std:query.

;; fn page_index(page: Page) -> Number
;;   Return a page's one-based position in the document.
;;   Public in std:query.

;; fn page_count() -> Number
;;   Return the number of pages in the document.
;;   Public in std:query.

;; fn is_empty<T>(items: Selection<T>) -> Bool
;;   Return whether a Selection has no items.
;;   Public in std:query.

;; fn count<T>(items: Selection<T>) -> Number
;;   Return the number of items in a Selection.
;;   Public in std:query.

;; fn group(children...) -> Group<T1, ...>
;;   Combine unplaced presentation values, preserving each child type and position.
;;   Public in std:layout.

;; fn enclose!(placements...) -> Placed<Group<T1, ...>>
;;   Enclose existing placements of one page in a new group placement without copying their identities or constraints.
;;   Public in std:layout.

;; fn new_page(title: String) -> Page
;;   Create a page at the end of the document.
;;   Public in std:document.

;; fn place_on!<T>(page: Page, value: T) -> Placed<T>
;;   Place an immutable presentation value on a page; std:layout wraps it as place!.
;;   Internal: std:layout wraps it as place!.

;; fn constraints(rules: Constraints...) -> Constraints
;;   Bundle constraint relations into one Constraints value.
;;   Public in std:layout.

;; fn report_error(message: String) -> Void
;;   Report an error diagnostic from a user-defined check.
;;   Public in std:document.

;; fn report_warning(message: String) -> Void
;;   Report a warning diagnostic from a user-defined check.
;;   Public in std:document.

;; fn path(commands: PathCommand...) -> Path
;;   Build an immutable vector path from path commands.
;;   Public in std:graphics.
