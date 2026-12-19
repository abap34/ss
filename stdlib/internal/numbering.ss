;; std:internal/numbering: positions of placements in a selection.
import std:internal/kernel using *

type NumberingState {
  count: Number = 0
  result: Number? = none
}

fn step<T>(state: NumberingState, item: Placed<T>, target: Placed<T>) -> NumberingState
  let next = state.count + 1
  if item == target
    return NumberingState { count = next, result = next }
  end
  return state with { count = next }
end

;; One-based position of `target` in the construction-ordered selection.
fn index_of<T>(target: Placed<T>, items: Selection<Placed<T>>) -> Number?
  return fold(items, NumberingState {}, (state: NumberingState, item: Placed<T>) |-> step(state, item, target)).result
end
