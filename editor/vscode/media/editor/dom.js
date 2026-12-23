export * from "../../out/render/dom.js";

/** Whether a key pressed on `target` belongs to a text field. */
export function isTypingTarget(target) {
  return Boolean(target?.closest?.(
    "input, textarea, select, [contenteditable]:not([contenteditable='false'])",
  ));
}
