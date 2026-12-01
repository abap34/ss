fn filter<T>(items: Selection<T>, predicate: T -> Bool) -> Selection<T>
  return selection_filter(items, predicate)
end
