// Pointer gestures on the editor's page overlay, expressed in page units so
// the checks do not depend on the preview scale.

/** Drags the selected placement's width handle to the given page width. */
export async function dragPlacementWidth(page, objectId, width) {
  await page.evaluate(({ objectId, width }) => {
    const group = document.querySelector(`.object-hit[data-object-id="${objectId}"]`);
    const handle = group?.querySelector(".component-width-handle");
    if (!handle) throw new Error(`placement ${objectId} has no width handle`);
    const frame = group.querySelector(".object-hit-rect");
    const svg = handle.ownerSVGElement;
    const rect = svg.getBoundingClientRect();
    const box = svg.viewBox.baseVal;
    const client = (x, y) => ({
      clientX: rect.left + ((x - box.x) / box.width) * rect.width,
      clientY: rect.top + ((y - box.y) / box.height) * rect.height,
    });
    const x = Number(frame.getAttribute("x"));
    const y = Number(frame.getAttribute("y")) + Number(frame.getAttribute("height")) / 2;
    const start = client(x + Number(frame.getAttribute("width")), y);
    const end = client(x + width, y);
    const pointer = { bubbles: true, pointerId: 41, button: 0, isPrimary: true };
    handle.dispatchEvent(new PointerEvent("pointerdown", { ...pointer, ...start }));
    window.dispatchEvent(new PointerEvent("pointermove", { ...pointer, ...end }));
    window.dispatchEvent(new PointerEvent("pointerup", { ...pointer, ...end }));
  }, { objectId, width });
}
