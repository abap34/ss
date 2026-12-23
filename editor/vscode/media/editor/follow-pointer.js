/**
 * Follows the pointer that `event` pressed on `element` until the returned
 * function is called. Capturing the pointer keeps its cursor and its click on
 * the element; the listeners are on the window because a browser may refuse
 * the capture, and because rendering may replace the element.
 */
export function followPointer(element, event, { move, finish, cancel }) {
  const { pointerId } = event;
  try {
    element.setPointerCapture(pointerId);
  } catch {
    // The window listeners follow the pointer without the capture.
  }
  const listeners = Object.entries({
    pointermove: move,
    pointerup: finish,
    pointercancel: cancel,
  }).map(([type, handle]) => [type, (next) => {
    if (next.pointerId === pointerId) handle(next);
  }]);
  for (const [type, listener] of listeners) window.addEventListener(type, listener);
  return () => {
    for (const [type, listener] of listeners) window.removeEventListener(type, listener);
  };
}
