// Placement of floating controls (the selection bar and the panels it opens).
//
// An element of the given size is placed beside an anchor box inside a view
// box. All boxes use one coordinate space ({ left, top, right, bottom }).
// The rules, in order:
//   1. try each side in `sides` (flip): the first side with room wins;
//   2. on a side, try each alignment in `aligns` against the visible part of
//      the anchor, clamped into the view (shift), and keep the first that
//      misses every box in `avoid` (guide labels);
//   3. when every alignment hits a label, move further out on that side,
//      past the labels;
//   4. when no side has room, pin the element inside the bottom edge of the
//      view, over the anchor.
// The result is null when the anchor is entirely outside the view.
export const floatingPolicy = Object.freeze({
  gap: 12,
  margin: 8,
  avoidPadding: 4,
  labelClearance: 6,
});

export function placeFloating(size, anchor, view, options = {}) {
  const gap = options.gap ?? floatingPolicy.gap;
  const margin = options.margin ?? floatingPolicy.margin;
  const sides = options.sides ?? ["below", "above"];
  const aligns = options.aligns ?? ["center", "start", "end"];
  const avoid = options.avoid ?? [];
  const { width, height } = size;
  if (anchor.right < view.left || anchor.left > view.right ||
      anchor.bottom < view.top || anchor.top > view.bottom) return null;

  const visibleLeft = Math.max(anchor.left, view.left);
  const visibleRight = Math.min(anchor.right, view.right);
  const clampX = (x) => Math.max(view.left + margin,
    Math.min(view.right - margin - width, x));
  const xs = aligns.map((align) => clampX(
    align === "start" ? visibleLeft
      : align === "end" ? visibleRight - width
      : (visibleLeft + visibleRight - width) / 2,
  ));
  const fits = (y) => y >= view.top + margin && y + height <= view.bottom - margin;
  const blocking = (x, y) => avoid.filter((box) =>
    x < box.right + floatingPolicy.avoidPadding &&
    x + width > box.left - floatingPolicy.avoidPadding &&
    y < box.bottom + floatingPolicy.avoidPadding &&
    y + height > box.top - floatingPolicy.avoidPadding
  );
  const start = (side) => side === "above"
    ? anchor.top - gap - height
    : anchor.bottom + gap;

  for (const side of sides) {
    const y = start(side);
    if (!fits(y)) continue;
    for (const x of xs) {
      if (blocking(x, y).length === 0) return { x, y, side };
    }
  }
  for (const side of sides) {
    let y = start(side);
    for (let step = 0; step < avoid.length; step += 1) {
      const hits = blocking(xs[0], y);
      if (hits.length === 0) break;
      y = side === "above"
        ? Math.min(...hits.map((box) => box.top)) -
          floatingPolicy.labelClearance - height
        : Math.max(...hits.map((box) => box.bottom)) +
          floatingPolicy.labelClearance;
    }
    if (fits(y) && blocking(xs[0], y).length === 0) return { x: xs[0], y, side };
  }
  return {
    x: xs[0],
    y: Math.max(view.top + margin, view.bottom - margin - height),
    side: "pinned",
  };
}
