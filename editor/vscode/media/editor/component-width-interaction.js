import { setRect, svgPoint } from "./dom.js";
import { followPointer } from "./follow-pointer.js";
import { clampPoint } from "./geometry.js";
import { componentWidthPolicy } from "./component-width.js";
import {
  createResizeHandle,
  setResizeHandlePosition,
} from "./resize-handle.js";

const resizeDirection = "right";

export class ComponentWidthInteraction {
  constructor(controller, actions) {
    this.controller = controller;
    this.actions = actions;
    this.drag = null;
  }

  isActive() {
    return this.drag != null;
  }

  handle(bounds, editable, page, target, outline, previewRoot) {
    const handle = createResizeHandle(
      "component-width",
      "Resize placement width",
      resizeDirection,
      bounds,
      editable,
    );
    if (editable) {
      handle.addEventListener("pointerdown", (event) => {
        if (event.button !== 0) return;
        event.stopPropagation();
        this.begin(
          event,
          page,
          target,
          bounds,
          outline,
          handle,
          previewRoot,
        );
      });
    }
    return handle;
  }

  begin(event, page, target, bounds, outline, handle, previewRoot) {
    const minimumWidth = this.controller.minimum(target.id);
    if (minimumWidth == null) return;
    event.preventDefault();
    const group = handle.parentElement;
    this.drag = {
      page,
      target,
      svg: handle.ownerSVGElement,
      group,
      handle,
      outline,
      previewRoot,
      minimumWidth,
      original: { ...bounds },
      bounds: { ...bounds },
      stopFollowing: followPointer(handle, event, {
        move: (next) => this.update(next),
        finish: (next) => this.finish(next),
        cancel: () => this.cancel(),
      }),
    };
    group.classList.add("is-editing-component-width");
    this.actions.stateChanged?.();
  }

  update(event) {
    const drag = this.drag;
    if (!drag) return;
    const point = clampPoint(svgPoint(drag.svg, event), drag.page);
    drag.bounds = {
      ...drag.original,
      width: Math.max(
        drag.minimumWidth,
        point.x - drag.original.x,
      ),
    };
    setRect(drag.outline, drag.bounds);
    setResizeHandlePosition(drag.handle, resizeDirection, drag.bounds);
    this.controller.applyNodeWidth(
      drag.previewRoot,
      drag.target.id,
      drag.bounds.width,
    );
    this.actions.geometryChanged?.();
  }

  finish(event) {
    const drag = this.drag;
    if (!drag) return;
    this.update(event);
    const changed = Math.abs(drag.bounds.width - drag.original.width) >=
      componentWidthPolicy.changeTolerance;
    this.cleanup();
    if (!changed || !this.controller.submit({
      nodeId: drag.target.id,
      pageId: drag.target.page_id,
      fromBounds: drag.original,
      toBounds: drag.bounds,
    })) {
      this.actions.render();
    }
    this.actions.finish();
  }

  cancel() {
    if (!this.drag) return false;
    this.cleanup();
    this.actions.render();
    this.actions.finish();
    return true;
  }

  cleanup() {
    const drag = this.drag;
    if (!drag) return;
    drag.group.classList.remove("is-editing-component-width");
    drag.stopFollowing();
    this.drag = null;
    this.actions.stateChanged?.();
  }
}
