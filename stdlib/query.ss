;; Queries over placements and pages. The prelude re-exports each of them.
import std:internal/kernel using {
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
  pages,
  previous_page,
  page_index,
  page_count,
}
import std:internal/numbering using { index_of }
