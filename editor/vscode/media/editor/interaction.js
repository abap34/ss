import { setRect, svgElement, svgPoint } from "./dom.js";
import { ComponentWidthInteraction } from "./component-width-interaction.js";
import {
  clampPoint,
  editableAncestorNodeId,
  formatNumber,
  previewFrame,
  subtreeNodeIds,
} from "./geometry.js";
import { renderConstraints } from "./constraints.js";
import { worstSeverity } from "./problems.js";
import { collectSnapTargets, snapBounds } from "./snapping.js";
import { updateSnapGuides } from "./snap-guides.js";
import {
  createResizeHandle,
  setResizeHandlePosition,
} from "./resize-handle.js";

const minimumPlacementLength = 4;
const minimumEditedLineLength = 0.25;
const minimumResizedShapeExtent = 4;
const pointerMovementTolerance = 0.25;
// Use CSS pixels so click jitter has the same tolerance at every preview zoom.
const objectDragStartDistance = 5;
const nudgeStep = 1;
const nudgeLargeStep = 10;
const nudgeDirections = Object.freeze({
  ArrowLeft: { x: -1, y: 0 },
  ArrowRight: { x: 1, y: 0 },
  ArrowUp: { x: 0, y: -1 },
  ArrowDown: { x: 0, y: 1 },
});
const pageKeyOffsets = Object.freeze({ ArrowUp: -1, ArrowDown: 1, PageUp: -1, PageDown: 1 });
// The anchors of an axis in the order snapping numbers them: start, center, end.
const alignmentAnchors = Object.freeze({
  horizontal: ["left", "center_x", "right"],
  vertical: ["top", "center_y", "bottom"],
});
const defaultLineLength = 160;
const lineSnapAngle = Math.PI / 12;
const lineArrowMinimumSize = 8;
const lineArrowStrokeScale = 4;
const lineArrowInsetRatio = 0.72;
const lineArrowHalfHeightRatio = 0.45;
const defaultLineStrokeWidth = 1.6;
const resizeDirections = [
  "top-left",
  "top",
  "top-right",
  "right",
  "bottom-right",
  "bottom",
  "bottom-left",
  "left",
];

export class InteractionController {
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.drag = null;
    this.shiftPressed = false;
    this.shiftKeys = new Set();
    this.placement = null;
    this.lineEndpointDrag = null;
    this.shapeResizeDrag = null;
    this.componentWidthInteraction = new ComponentWidthInteraction(
      actions.componentWidth,
      {
        render: actions.render,
        finish: () => this.notifyPointerOperationFinished(),
        stateChanged: () => this.actions.relativeAdjustmentChanged?.(),
        geometryChanged: () => this.actions.selectionGeometryChanged?.(),
      },
    );
    this.updateDrag = this.updateDrag.bind(this);
    this.finishDrag = this.finishDrag.bind(this);
    this.cancelDrag = this.cancelDrag.bind(this);
    this.updatePlacement = this.updatePlacement.bind(this);
    this.finishPlacement = this.finishPlacement.bind(this);
    this.cancelPlacement = this.cancelPlacement.bind(this);
    this.updateLineEndpoint = this.updateLineEndpoint.bind(this);
    this.finishLineEndpoint = this.finishLineEndpoint.bind(this);
    this.cancelLineEndpoint = this.cancelLineEndpoint.bind(this);
    this.updateShapeResize = this.updateShapeResize.bind(this);
    this.finishShapeResize = this.finishShapeResize.bind(this);
    this.cancelShapeResize = this.cancelShapeResize.bind(this);
    this.handleKeydown = this.handleKeydown.bind(this);
    this.handleKeyup = this.handleKeyup.bind(this);
    this.handleBlur = this.handleBlur.bind(this);
    window.addEventListener("keydown", this.handleKeydown);
    window.addEventListener("keyup", this.handleKeyup);
    window.addEventListener("blur", this.handleBlur);
    window.addEventListener("focusin", () => this.actions.relativeAdjustmentChanged?.());
    window.addEventListener("focusout", () => queueMicrotask(() =>
      this.actions.relativeAdjustmentChanged?.()
    ));
  }

  renderLayer(page, previewRoot) {
    const svg = svgElement("svg", "interaction-layer");
    svg.setAttribute("viewBox", `0 0 ${page.width} ${page.height}`);
    const pendingShapes = [
      ...this.actions.shape.pendingInsertions(page.id),
      ...this.actions.icon.pendingInsertions(page.id),
      ...(this.actions.image?.pendingInsertions(page.id) || []),
    ];
    if (this.state.pointerMode === "pan") {
      for (const object of this.state.snapshot.layout.objects) {
        if (object.page_id !== page.id ||
            this.actions.componentDeletion.isDeleting(object.id)) continue;
        const preview = this.pendingEditedShape(page, object);
        if (preview) svg.append(preview);
      }
      for (const pending of pendingShapes) {
        svg.append(this.pendingShape(pending));
      }
      return svg;
    }
    const objects = this.state.snapshot.layout.objects
      .filter((object) => object.page_id === page.id &&
        !this.actions.componentDeletion.isDeleting(object.id))
      .sort((left, right) =>
        right.width * right.height - left.width * left.height
      );
    for (const object of objects) {
      svg.append(this.hitTarget(page, object, previewRoot));
    }
    for (const pending of pendingShapes) {
      svg.append(this.pendingShape(pending));
    }
    if (
      selectedObjectBelongsToPage(
        this.state.snapshot,
        this.state.selectedObjectId,
        page.id,
      )
    ) {
      this.refreshConstraints(svg, page, this.state.selectedObjectId);
    }
    if (this.state.shapeTool !== "select" &&
        this.canInsert(page.id)) {
      svg.append(this.placementTarget(page));
    }
    return svg;
  }

  reset() {
    this.cleanup();
    this.cleanupPlacement();
    this.cleanupLineEndpoint();
    this.cleanupShapeResize();
    this.componentWidthInteraction.cleanup();
  }

  isPointerOperationActive() {
    return this.drag != null || this.placement != null ||
      this.lineEndpointDrag != null || this.shapeResizeDrag != null ||
      this.componentWidthInteraction.isActive();
  }

  /**
   * Whether the relations of the selection are on show for adjustment: while
   * a drag keeps them, or while Shift previews what a drag would keep.
   */
  isRelativeAdjustmentActive() {
    const active = this.drag ? this.dragMode() === "relative" : this.shiftPressed;
    return active && this.state.pointerMode === "select" &&
      this.state.shapeTool === "select" && !this.state.presentation?.active &&
      !this.placement && !this.lineEndpointDrag && !this.shapeResizeDrag &&
      !this.componentWidthInteraction.isActive() &&
      (this.drag != null || !isTypingTarget(document.activeElement)) &&
      this.isMovable(this.state.selectedObjectId);
  }

  /**
   * Whether a move can keep the placement's relations: a placement without a
   * binding has none in source, so it is placed from the page instead.
   */
  canKeepRelations(nodeId) {
    const target = this.state.snapshot?.editing.find((candidate) => candidate.node_id === nodeId);
    return target != null && !target.binding_required;
  }

  /** How the drag in progress edits the source: "relative" keeps relations. */
  dragMode() {
    return this.drag ? this.dragModeOf(this.drag) : null;
  }

  dragModeOf(drag) {
    return drag.placeFromPage || !this.canKeepRelations(drag.object.id) ? "absolute" : "relative";
  }

  /**
   * The anchors a drag that keeps relations holds where it snaps: to the page,
   * or to a named placement that is not placed from the dragged one.
   */
  dragAlignment(drag) {
    if (this.dragModeOf(drag) !== "relative") return null;
    const alignment = {};
    const labels = {};
    for (const [axis, name] of [["x", "horizontal"], ["y", "vertical"]]) {
      const snap = drag.snaps?.[axis];
      if (!snap) continue;
      const anchors = alignmentAnchors[name];
      const sourceId = snap.target.nodeId;
      const page = sourceId === drag.page.id;
      let label = "page";
      if (!page) {
        const source = this.state.snapshot.editing.find((candidate) => candidate.node_id === sourceId);
        if (!source || source.binding_required ||
            placedFrom(this.state.snapshot, sourceId, drag.object.id, name)) continue;
        label = source.binding;
      }
      alignment[name] = {
        anchor: anchors[snap.anchor],
        source_anchor: anchors[snap.targetAnchor],
        ...(page ? {} : { source_node_id: sourceId }),
      };
      labels[name] = `${anchors[snap.anchor]} to ${label}.${anchors[snap.targetAnchor]}`;
    }
    return Object.keys(alignment).length ? { alignment, labels } : null;
  }

  /** What the drag in progress would write, for the readout beside it. */
  dragReadout() {
    const drag = this.drag;
    if (!drag?.active) return null;
    if (this.dragMode() === "relative") {
      const aligned = this.dragAlignment(drag);
      return {
        text: aligned ? `Aligns ${Object.values(aligned.labels).join(", ")}` : "Keeps relations",
        hint: "⌥ Place from page",
      };
    }
    return {
      text: `From page ${formatNumber(drag.to.x)}, ${formatNumber(drag.to.y)}`,
      hint: this.canKeepRelations(drag.object.id) ? "Release ⌥ to keep relations" : null,
    };
  }

  setPlaceFromPage(pressed) {
    const drag = this.drag;
    if (!drag || drag.placeFromPage === pressed) return;
    drag.placeFromPage = pressed;
    this.refreshDragConstraints();
    this.actions.relativeAdjustmentChanged?.();
  }

  setShiftPressed(pressed) {
    if (this.shiftPressed === pressed) return;
    this.shiftPressed = pressed;
    if (pressed && this.drag) this.refreshDragConstraints();
    this.actions.relativeAdjustmentChanged?.();
  }

  handleKeyup(event) {
    if (event.key === "Alt") this.setPlaceFromPage(false);
    if (event.key === "Shift") this.shiftKeys.delete(event.code || event.key);
    this.setShiftPressed(event.shiftKey || this.shiftKeys.size > 0);
  }

  handleBlur() {
    this.shiftKeys.clear();
    this.setShiftPressed(false);
  }

  placementTarget(page) {
    const target = svgElement("rect", "shape-placement-hit");
    setRect(target, { x: 0, y: 0, width: page.width, height: page.height });
    target.addEventListener("pointerdown", (event) => {
      if (event.button === 0) this.beginPlacement(event, page, target);
    });
    target.addEventListener("contextmenu", (event) => {
      event.preventDefault();
      this.cleanupPlacement();
      this.activeInsertionController().cancel();
      this.notifyPointerOperationFinished();
    });
    return target;
  }

  beginPlacement(event, page, target) {
    if (!this.canInsert(page.id)) return;
    event.preventDefault();
    const svg = target.ownerSVGElement;
    const start = clampPoint(svgPoint(svg, event), page);
    const ghost = this.placementGhost(this.state.shapeTool);
    if (this.state.shapeTool === "icon") {
      applyIconPreview(ghost, this.state.iconDraft.svg, this.state.iconDraft.color);
    } else {
      applyShapeStyle(ghost, this.state.shapeTool, this.state.shapeStyle);
    }
    svg.insertBefore(ghost, target);
    this.placement = {
      pointerId: event.pointerId,
      page,
      target,
      svg,
      start,
      current: start,
      ghost,
      kind: this.state.shapeTool,
    };
    target.setPointerCapture(event.pointerId);
    target.addEventListener("pointermove", this.updatePlacement);
    target.addEventListener("pointerup", this.finishPlacement);
    target.addEventListener("pointercancel", this.cancelPlacement);
    this.updatePlacementGhost();
  }

  updatePlacement(event) {
    const placement = this.placement;
    if (!placement || event.pointerId !== placement.pointerId) return;
    placement.current = placementPoint(placement, event);
    this.updatePlacementGhost();
  }

  finishPlacement(event) {
    const placement = this.placement;
    if (!placement || event.pointerId !== placement.pointerId) return;
    placement.current = placementPoint(placement, event);
    const geometry = isLineKind(placement.kind)
      ? lineGeometry(placement.start, placement.current, placement.page)
      : {
        bounds: shapeBounds(
          placement.start,
          placement.current,
          placement.kind,
          placement.page,
        ),
      };
    const pageId = placement.page.id;
    this.cleanupPlacement();
    this.activeInsertionController().insert(pageId, geometry);
    this.notifyPointerOperationFinished();
  }

  cancelPlacement() {
    if (!this.placement) return;
    this.cleanupPlacement();
    this.actions.render();
    this.notifyPointerOperationFinished();
  }

  cleanupPlacement() {
    const placement = this.placement;
    if (!placement) return;
    placement.target.removeEventListener("pointermove", this.updatePlacement);
    placement.target.removeEventListener("pointerup", this.finishPlacement);
    placement.target.removeEventListener("pointercancel", this.cancelPlacement);
    placement.ghost.remove();
    this.placement = null;
  }

  handleKeydown(event) {
    if (event.key === "Alt" && this.drag) {
      event.preventDefault();
      this.setPlaceFromPage(true);
    }
    if (event.key === "Shift") this.shiftKeys.add(event.code || event.key);
    this.setShiftPressed(event.shiftKey || this.shiftKeys.size > 0);
    if (event.key === "Escape") {
      if (this.drag) {
        event.preventDefault();
        this.cancelDrag();
        return;
      }
      if (this.lineEndpointDrag) {
        event.preventDefault();
        this.cancelLineEndpoint();
        return;
      }
      if (this.shapeResizeDrag) {
        event.preventDefault();
        this.cancelShapeResize();
        return;
      }
      if (this.componentWidthInteraction.isActive()) {
        event.preventDefault();
        this.componentWidthInteraction.cancel();
        return;
      }
      if (this.placement) {
        event.preventDefault();
        this.cleanupPlacement();
        this.activeInsertionController().cancel();
        this.notifyPointerOperationFinished();
        return;
      }
      if (this.cancelInsertion()) event.preventDefault();
      else if (!isTypingTarget(event.target) && this.state.selectedObjectId != null) {
        event.preventDefault();
        this.state.selectedObjectId = null;
        this.actions.render();
      }
      return;
    }
    if ((event.key === "Delete" || event.key === "Backspace") &&
        !event.defaultPrevented && !event.metaKey && !event.ctrlKey &&
        !event.altKey && !event.shiftKey && !this.drag && !this.placement &&
        !this.lineEndpointDrag && !this.shapeResizeDrag &&
        !this.componentWidthInteraction.isActive() &&
        !isTypingTarget(event.target) &&
        !this.actions.objectLocks.isLocked(this.state.selectedObjectId) &&
        this.actions.componentDeletion.deleteSelected()) {
      event.preventDefault();
      return;
    }
    if (this.nudgeFromKey(event)) return;
    if (this.navigatePageFromKey(event)) return;
    // A presentation owns "l" (laser pointer) and marks the key as handled.
    if (event.key.toLowerCase() !== "l" || event.defaultPrevented || event.metaKey || event.ctrlKey ||
        event.altKey || this.placement || this.lineEndpointDrag ||
        this.componentWidthInteraction.isActive() ||
        isTypingTarget(event.target) ||
        this.state.shapeTool === "icon" ||
        !this.actions.shape.supportsInsertion(this.state.currentPageId)) return;
    event.preventDefault();
    this.actions.shape.selectTool("line");
  }

  /**
   * Arrow keys move the selection by 1pt, or 10pt with Shift, keeping its
   * relations like a drag. A selection takes the arrow keys even when it
   * cannot move, so they never switch pages under it.
   */
  nudgeFromKey(event) {
    const direction = nudgeDirections[event.key];
    const nodeId = this.state.selectedObjectId;
    if (!direction || nodeId == null || event.defaultPrevented || event.metaKey ||
        event.ctrlKey || event.altKey || this.isPointerOperationActive() ||
        this.state.pointerMode !== "select" || this.state.shapeTool !== "select" ||
        isTypingTarget(event.target)) {
      return false;
    }
    const object = this.state.snapshot?.layout.objects.find((candidate) => candidate.id === nodeId);
    const page = object && this.state.snapshot.layout.pages.find((candidate) => candidate.id === object.page_id);
    if (!page) return false;
    event.preventDefault();
    if (!this.isMovable(nodeId)) return true;
    const step = event.shiftKey ? nudgeLargeStep : nudgeStep;
    const from = this.actions.translation.frame(page, object);
    const to = { ...from, x: from.x + direction.x * step, y: from.y + direction.y * step };
    this.actions.translation.submit({
      snapshotId: this.state.snapshot.snapshot_id,
      nodeId,
      pageId: object.page_id,
      mode: this.canKeepRelations(nodeId) ? "relative" : "absolute",
      fromBounds: from,
      toBounds: to,
    });
    this.actions.render();
    return true;
  }

  /**
   * Up and down switch pages when nothing is selected; Page Up and Page Down
   * always do.
   */
  navigatePageFromKey(event) {
    const offset = pageKeyOffsets[event.key] ?? 0;
    const arrow = event.key === "ArrowUp" || event.key === "ArrowDown";
    if (offset === 0 || (arrow && this.state.selectedObjectId != null) ||
        event.defaultPrevented || event.metaKey ||
        event.ctrlKey || event.altKey || event.shiftKey || this.drag ||
        this.placement || this.lineEndpointDrag || this.shapeResizeDrag ||
        this.componentWidthInteraction.isActive() ||
        isTypingTarget(event.target)) {
      return false;
    }
    const pages = this.state.snapshot?.layout.pages || [];
    const current = pages.findIndex((page) =>
      page.id === this.state.currentPageId
    );
    if (current < 0) return false;
    event.preventDefault();
    const next = pages[current + offset];
    if (next) this.actions.navigatePage(next.id);
    return true;
  }

  placementGhost(kind) {
    if (kind === "icon") return svgElement("image", "icon-placement-ghost");
    if (kind === "image") return svgElement("image", "image-placement-ghost");
    if (isLineKind(kind)) return svgElement("path", "shape-placement-ghost");
    if (kind === "circle") return svgElement("ellipse", "shape-placement-ghost");
    if (kind === "arrow") return svgElement("polygon", "shape-placement-ghost");
    if (kind === "speech_bubble") return svgElement("path", "shape-placement-ghost");
    return svgElement("rect", "shape-placement-ghost");
  }

  pendingShape(preview) {
    const shape = this.placementGhost(preview.kind);
    shape.classList.add("shape-placement-preview");
    setShapeGeometry(shape, preview.kind, preview);
    if (preview.kind === "icon") {
      applyIconPreview(shape, preview.svg, preview.color);
    } else if (preview.kind === "image") {
      shape.setAttribute("href", preview.url);
      shape.setAttribute("preserveAspectRatio", "none");
    } else {
      applyShapeStyle(shape, preview.kind, preview);
    }
    return shape;
  }

  updatePlacementGhost() {
    const placement = this.placement;
    if (!placement) return;
    const geometry = isLineKind(placement.kind)
      ? {
        start: placement.start,
        end: placement.current,
        arrowStart: this.state.shapeStyle.arrowStart,
        arrowEnd: this.state.shapeStyle.arrowEnd,
        stroke: this.state.shapeStyle.stroke,
      }
      : {
        bounds: placementBounds(
          placement.start,
          placement.current,
          placement.kind,
        ),
      };
    setShapeGeometry(placement.ghost, placement.kind, geometry);
  }

  isMovable(nodeId) {
    return Boolean(
      !this.actions.objectLocks.isLocked(nodeId) &&
        this.state.snapshot?.editing.some((target) =>
          target.node_id === nodeId
        ),
    );
  }

  hitTarget(page, object, previewRoot) {
    const editableNodeId = editableAncestorNodeId(
      this.state.snapshot,
      object.id,
    );
    const editableObject = editableNodeId == null
      ? null
      : this.state.snapshot.layout.objects.find((candidate) =>
        candidate.id === editableNodeId
      );
    const target = editableObject || object;
    const translatedFrame = this.actions.translation.frame(page, object);
    const directTarget = target.id === object.id;
    const widthFrame = directTarget
      ? this.actions.componentWidth.frame(page, target, translatedFrame)
      : translatedFrame;
    const selected = target.id === this.state.selectedObjectId;
    const userLocked = editableObject != null &&
      this.actions.objectLocks.isLocked(editableObject.id);
    const movable = editableObject != null && this.isMovable(editableObject.id);
    const shapeTarget = this.actions.shape.styleTarget(target.id);
    const pendingShapeEdit = this.actions.shape.hasPendingEdit(target.id);
    const pendingBounds = shapeTarget?.kind !== "line"
      ? this.actions.shape.pendingBounds(target.id)
      : null;
    const frame = pendingBounds?.bounds || widthFrame;
    const pendingLineGeometry = shapeTarget?.kind === "line"
      ? this.actions.shape.pendingLineGeometry(target.id)
      : null;
    const group = svgElement(
      "g",
      `object-hit${selected ? " is-selected" : ""}${
        movable ? " is-movable" : " is-locked"
      }${userLocked ? " is-user-locked" : ""}`,
    );
    group.dataset.objectId = String(object.id);
    if (userLocked) group.dataset.objectLocked = "true";
    if (shapeTarget?.kind === "line") {
      const targetFrame = this.actions.translation.frame(page, target);
      const segment = pendingLineGeometry ||
        lineTargetSegment(targetFrame, shapeTarget);
      const preview = this.pendingEditedShape(
        page,
        target,
        shapeTarget,
        frame,
        segment,
      );
      if (preview) group.append(preview);
      const hit = svgElement("path", "object-hit-line");
      const outline = svgElement("path", "object-hit-line-outline");
      setLineShape(hit, segment.start, segment.end, shapeTarget);
      setLineShape(outline, segment.start, segment.end, shapeTarget);
      group.append(hit, outline);
      if (selected) {
        const geometryEditable = !userLocked &&
          this.actions.shape.canEdit(shapeTarget);
        group.classList.toggle(
          "is-line-geometry-pending",
          pendingLineGeometry != null,
        );
        group.append(
          this.lineEndpointHandle(
            "start",
            segment.start,
            geometryEditable,
            page,
            shapeTarget,
            segment,
            hit,
            outline,
          ),
          this.lineEndpointHandle(
            "end",
            segment.end,
            geometryEditable,
            page,
            shapeTarget,
            segment,
            hit,
            outline,
          ),
        );
      }
    } else {
      if (pendingShapeEdit) {
        const preview = this.pendingEditedShape(
          page,
          target,
          shapeTarget,
          frame,
        );
        if (preview) {
          if (pendingBounds) preview.classList.add("shape-resize-preview");
          group.append(preview);
        }
      }
      const rect = svgElement("rect", "object-hit-rect");
      setRect(rect, frame);
      group.append(rect);
      const problems = this.state.problems?.get(object.id);
      if (problems?.length) group.append(problemMarker(frame, problems));
      if (selected && shapeTarget?.resize) {
        const resizeEditable = !userLocked &&
          this.actions.shape.canEdit(shapeTarget);
        group.classList.toggle("is-shape-resize-pending", pendingBounds != null);
        for (const direction of resizeDirections) {
          group.append(this.shapeResizeHandle(
            direction,
            frame,
            resizeEditable,
            page,
            shapeTarget,
            rect,
          ));
        }
      } else if (selected && directTarget && !shapeTarget &&
          this.actions.componentWidth.canEdit(target.id)) {
        const widthEditable = !userLocked;
        group.classList.toggle(
          "is-component-width-pending",
          this.actions.componentWidth.isPending(target.id),
        );
        group.append(this.componentWidthInteraction.handle(
          frame,
          widthEditable,
          page,
          target,
          rect,
          previewRoot,
        ));
      }
    }
    group.addEventListener("click", (event) => {
      event.stopPropagation();
      this.actions.selectObject(target.id, target.page_id);
    });
    group.addEventListener("dblclick", () => {
      const current = this.state.snapshot?.layout.objects.find((candidate) =>
        candidate.id === target.id
      );
      this.actions.revealSource(current || target);
    });
    group.addEventListener(
      "pointerdown",
      (event) => this.beginDrag(
        event,
        page,
        target,
        group,
        this.actions.translation.frame(page, target),
        previewRoot,
      ),
    );
    return group;
  }

  pendingEditedShape(page, target, knownShape = null, knownFrame = null,
    knownSegment = null) {
    const shape = knownShape || this.actions.shape.styleTarget(target.id);
    if (!shape || !this.actions.shape.hasPendingEdit(target.id)) return null;
    const frame = knownFrame || this.actions.translation.frame(page, target);
    const geometry = shape.kind === "line"
      ? {
        ...shape,
        kind: shape.route === "elbow" ? "elbow_line" : "line",
        ...(knownSegment || lineTargetSegment(frame, shape)),
      }
      : {
        ...shape,
        bounds: this.actions.shape.pendingBounds(target.id)?.bounds || frame,
      };
    const preview = this.pendingShape(geometry);
    preview.classList.add("shape-edit-preview");
    return preview;
  }

  lineEndpointHandle(
    endpoint,
    point,
    editable,
    page,
    target,
    segment,
    hit,
    outline,
  ) {
    const handle = svgElement(
      "g",
      `line-endpoint-handle${editable ? "" : " is-disabled"}`,
    );
    handle.dataset.endpoint = endpoint;
    handle.setAttribute("aria-label", `Move line ${endpoint} point`);
    handle.setAttribute("aria-disabled", String(!editable));
    const targetCircle = svgElement("circle", "line-endpoint-hit");
    targetCircle.setAttribute("r", "18");
    const marker = svgElement("circle", "line-endpoint-marker");
    marker.setAttribute("r", "8");
    setCirclePoint(targetCircle, point);
    setCirclePoint(marker, point);
    handle.append(targetCircle, marker);
    if (editable) {
      handle.addEventListener("pointerdown", (event) => {
        if (event.button !== 0) return;
        event.stopPropagation();
        this.beginLineEndpoint(
          event,
          endpoint,
          page,
          target,
          segment,
          hit,
          outline,
          handle,
        );
      });
    }
    return handle;
  }

  shapeResizeHandle(direction, bounds, editable, page, target, outline) {
    const handle = createResizeHandle(
      "shape-resize",
      `Resize shape ${direction}`,
      direction,
      bounds,
      editable,
    );
    handle.dataset.direction = direction;
    if (editable) {
      handle.addEventListener("pointerdown", (event) => {
        if (event.button !== 0) return;
        event.stopPropagation();
        this.beginShapeResize(
          event,
          direction,
          page,
          target,
          bounds,
          outline,
          handle,
        );
      });
    }
    return handle;
  }

  beginShapeResize(event, direction, page, target, bounds, outline, handle) {
    event.preventDefault();
    const svg = handle.ownerSVGElement;
    const group = handle.parentElement;
    const ghost = this.placementGhost(target.kind);
    ghost.classList.add("shape-resize-preview");
    applyShapeStyle(ghost, target.kind, target);
    setShapeGeometry(ghost, target.kind, { bounds });
    group.insertBefore(ghost, outline);
    this.shapeResizeDrag = {
      pointerId: event.pointerId,
      direction,
      page,
      target,
      svg,
      group,
      handle,
      outline,
      ghost,
      original: { ...bounds },
      bounds: { ...bounds },
    };
    group.classList.add("is-editing-shape-bounds");
    try {
      handle.setPointerCapture(event.pointerId);
    } catch {
      // Window listeners below keep the drag active when SVG capture is absent.
    }
    window.addEventListener("pointermove", this.updateShapeResize);
    window.addEventListener("pointerup", this.finishShapeResize);
    window.addEventListener("pointercancel", this.cancelShapeResize);
    this.actions.relativeAdjustmentChanged?.();
  }

  updateShapeResize(event) {
    const drag = this.shapeResizeDrag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    drag.bounds = resizedBounds(
      drag.original,
      drag.direction,
      clampPoint(svgPoint(drag.svg, event), drag.page),
      drag.page,
    );
    setRect(drag.outline, drag.bounds);
    setShapeGeometry(drag.ghost, drag.target.kind, { bounds: drag.bounds });
    for (const handle of drag.group.querySelectorAll(".shape-resize-handle")) {
      setResizeHandlePosition(handle, handle.dataset.direction, drag.bounds);
    }
    this.actions.selectionGeometryChanged?.();
  }

  finishShapeResize(event) {
    const drag = this.shapeResizeDrag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    this.updateShapeResize(event);
    const changed = boundsDistance(drag.original, drag.bounds) >=
      pointerMovementTolerance;
    this.cleanupShapeResize();
    if (!changed || !this.actions.shape.editBounds(drag.target, drag.bounds)) {
      this.actions.render();
    }
    this.notifyPointerOperationFinished();
  }

  cancelShapeResize() {
    if (!this.shapeResizeDrag) return;
    this.cleanupShapeResize();
    this.actions.render();
    this.notifyPointerOperationFinished();
  }

  cleanupShapeResize() {
    const drag = this.shapeResizeDrag;
    if (!drag) return;
    drag.group.classList.remove("is-editing-shape-bounds");
    drag.ghost.remove();
    window.removeEventListener("pointermove", this.updateShapeResize);
    window.removeEventListener("pointerup", this.finishShapeResize);
    window.removeEventListener("pointercancel", this.cancelShapeResize);
    this.shapeResizeDrag = null;
  }

  beginLineEndpoint(
    event,
    endpoint,
    page,
    target,
    segment,
    hit,
    outline,
    handle,
  ) {
    event.preventDefault();
    const svg = handle.ownerSVGElement;
    const group = handle.parentElement;
    this.lineEndpointDrag = {
      pointerId: event.pointerId,
      endpoint,
      page,
      target,
      svg,
      group,
      handle,
      hit,
      outline,
      original: endpoint === "start" ? { ...segment.start } : { ...segment.end },
      start: { ...segment.start },
      end: { ...segment.end },
    };
    group.classList.add("is-editing-line-geometry");
    try {
      handle.setPointerCapture(event.pointerId);
    } catch {
      // Window listeners below keep the drag active when SVG capture is absent.
    }
    window.addEventListener("pointermove", this.updateLineEndpoint);
    window.addEventListener("pointerup", this.finishLineEndpoint);
    window.addEventListener("pointercancel", this.cancelLineEndpoint);
    this.actions.relativeAdjustmentChanged?.();
  }

  updateLineEndpoint(event) {
    const drag = this.lineEndpointDrag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    const fixed = drag.endpoint === "start" ? drag.end : drag.start;
    let current = clampPoint(svgPoint(drag.svg, event), drag.page);
    if (event.shiftKey) current = snapLineEnd(fixed, current, drag.page);
    if (drag.endpoint === "start") drag.start = current;
    else drag.end = current;
    setLineShape(drag.hit, drag.start, drag.end, drag.target);
    setLineShape(drag.outline, drag.start, drag.end, drag.target);
    for (const circle of drag.handle.querySelectorAll("circle")) {
      setCirclePoint(circle, current);
    }
    this.actions.selectionGeometryChanged?.();
  }

  finishLineEndpoint(event) {
    const drag = this.lineEndpointDrag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    this.updateLineEndpoint(event);
    const current = drag.endpoint === "start" ? drag.start : drag.end;
    const moved = Math.hypot(
      current.x - drag.original.x,
      current.y - drag.original.y,
    );
    const length = Math.hypot(
      drag.end.x - drag.start.x,
      drag.end.y - drag.start.y,
    );
    this.cleanupLineEndpoint();
    if (moved < pointerMovementTolerance || length < minimumEditedLineLength ||
        !this.actions.shape.editLineGeometry(
          drag.target,
          drag.start,
          drag.end,
        )) {
      this.actions.render();
    }
    this.notifyPointerOperationFinished();
  }

  cancelLineEndpoint() {
    if (!this.lineEndpointDrag) return;
    this.cleanupLineEndpoint();
    this.actions.render();
    this.notifyPointerOperationFinished();
  }

  cleanupLineEndpoint() {
    const drag = this.lineEndpointDrag;
    if (!drag) return;
    drag.group.classList.remove("is-editing-line-geometry");
    window.removeEventListener("pointermove", this.updateLineEndpoint);
    window.removeEventListener("pointerup", this.finishLineEndpoint);
    window.removeEventListener("pointercancel", this.cancelLineEndpoint);
    this.lineEndpointDrag = null;
  }

  beginDrag(event, page, object, group, frame, previewRoot) {
    if (event.button !== 0 || this.lineEndpointDrag || this.shapeResizeDrag ||
        this.componentWidthInteraction.isActive()) return;
    event.preventDefault();
    if (this.actions.objectLocks.isLocked(object.id)) return;
    this.actions.selectObject(object.id, object.page_id, false);
    if (!this.isMovable(object.id)) return;
    const svg = group.ownerSVGElement;
    const snapTargets = collectSnapTargets(
      this.state.snapshot,
      page,
      object.id,
      (nodeId) => this.actions.shape.pendingBounds(nodeId)?.bounds ||
        this.frameByNode(page, nodeId),
      (nodeId) => this.actions.componentDeletion.isDeleting(nodeId),
    );
    const guideLayer = svgElement("g", "snap-guide-layer");
    svg.append(guideLayer);
    this.drag = {
      pointerId: event.pointerId,
      page,
      object,
      group,
      svg,
      previewRoot,
      start: svgPoint(svg, event),
      startClient: { x: event.clientX, y: event.clientY },
      active: false,
      from: frame,
      base: previewFrame(page, object),
      to: { ...frame },
      placeFromPage: event.altKey,
      nodeIds: subtreeNodeIds(this.state.snapshot, object.id),
      snapTargets,
      snaps: {},
      guideLayer,
    };
    group.setPointerCapture(event.pointerId);
    group.addEventListener("pointermove", this.updateDrag);
    group.addEventListener("pointerup", this.finishDrag);
    group.addEventListener("pointercancel", this.cancelDrag);
    this.setShiftPressed(event.shiftKey);
    this.refreshDragConstraints();
    this.actions.relativeAdjustmentChanged?.();
  }

  updateDrag(event) {
    const drag = this.drag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    this.setShiftPressed(event.shiftKey);
    this.setPlaceFromPage(event.altKey);
    if (!drag.active) {
      const distance = Math.hypot(
        event.clientX - drag.startClient.x,
        event.clientY - drag.startClient.y,
      );
      if (distance < objectDragStartDistance) return;
      drag.active = true;
      drag.group.classList.add("is-dragging");
    }
    const point = svgPoint(drag.svg, event);
    const dx = point.x - drag.start.x;
    const dy = point.y - drag.start.y;
    const rect = drag.svg.getBoundingClientRect();
    const scale = { x: rect.width / drag.page.width, y: rect.height / drag.page.height };
    const snapped = snapBounds(
      { ...drag.from, x: drag.from.x + dx, y: drag.from.y + dy },
      drag.snapTargets,
      scale,
      drag.snaps,
    );
    drag.to = snapped.bounds;
    drag.snaps = snapped.snaps;
    updateSnapGuides(drag.guideLayer, snapped.guides, scale);
    const totalX = drag.to.x - drag.base.x;
    const totalY = drag.to.y - drag.base.y;
    drag.group.setAttribute("transform", `translate(${totalX} ${totalY})`);
    for (const nodeId of drag.nodeIds) {
      for (
        const item of drag.previewRoot.querySelectorAll(
          `[data-ss-node-id="${nodeId}"]`,
        )
      ) {
        const baseX = Number(item.dataset.ssBaseTranslationX || 0);
        const baseY = Number(item.dataset.ssBaseTranslationY || 0);
        item.style.translate = `${baseX + totalX}pt ${baseY + totalY}pt`;
        item.dataset.ssPendingTranslation = "true";
      }
    }
    if (this.isRelativeAdjustmentActive()) this.refreshDragConstraints();
    this.actions.selectionGeometryChanged?.();
  }

  refreshDragConstraints() {
    const drag = this.drag;
    if (!drag) return;
    this.refreshConstraints(drag.svg, drag.page, drag.object.id);
  }

  refreshConstraints(svg, page, objectId) {
    const current = svg.querySelector(":scope > .constraint-layer");
    if (!this.state.objectSheetSections?.constraints &&
        !this.isRelativeAdjustmentActive()) {
      current?.remove();
      return;
    }
    const editable = !this.drag && this.isMovable(objectId);
    // Focus changes ask for the layer too; rebuilding it under the pointer
    // would split a click on an offset label between two elements.
    const key = JSON.stringify([
      this.state.snapshot.snapshot_id,
      objectId,
      editable,
      this.frameByNode(page, objectId),
    ]);
    if (current?.dataset.key === key) return;
    const next = renderConstraints(
      this.state.snapshot,
      page,
      objectId,
      (nodeId) => this.frameByNode(page, nodeId),
      editable ? (relation, label) => this.editOffset(page, objectId, relation, label) : null,
    );
    next.dataset.key = key;
    // Above the hit targets, so that offset labels take clicks; everything
    // else in the layer lets them through.
    if (current) current.replaceWith(next);
    else svg.append(next);
  }

  /** Opens a field over an offset label; Enter or leaving it applies the value. */
  editOffset(page, objectId, relation, label) {
    const root = label.closest(".workspace");
    if (!root) return;
    root.querySelector(":scope > .offset-editor")?.remove();
    const box = label.getBoundingClientRect();
    const rootBox = root.getBoundingClientRect();
    const input = document.createElement("input");
    input.className = "offset-editor";
    input.type = "text";
    input.inputMode = "decimal";
    input.spellcheck = false;
    input.value = formatNumber(relation.offset);
    input.setAttribute("aria-label", `Offset of ${relation.expression}`);
    input.style.left = `${box.left + box.width / 2 - rootBox.left}px`;
    input.style.top = `${box.top + box.height / 2 - rootBox.top}px`;
    root.append(input);
    input.focus();
    input.select();
    let finished = false;
    const finish = (apply) => {
      if (finished) return;
      finished = true;
      const text = input.value;
      input.remove();
      if (apply) this.applyOffset(page, objectId, relation, text);
    };
    input.addEventListener("keydown", (event) => {
      if (event.key === "Enter") {
        event.preventDefault();
        finish(true);
      } else if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        finish(false);
      }
    });
    input.addEventListener("blur", () => finish(true));
  }

  /**
   * Moves the placement so that the relation's offset becomes `text`. The move
   * keeps relations, so the edit rewrites the offsets of that axis.
   */
  applyOffset(page, objectId, relation, text) {
    const value = Number(text.trim().replace(/^\+/, ""));
    if (!text.trim() || !Number.isFinite(value)) {
      this.actions.reportError?.(`"${text.trim()}" is not a number.`);
      return;
    }
    const change = value - relation.offset;
    if (Math.abs(change) < pointerMovementTolerance / 100) return;
    const object = this.state.snapshot?.layout.objects.find((candidate) => candidate.id === objectId);
    if (!object || !this.isMovable(objectId)) return;
    const from = this.actions.translation.frame(page, object);
    // Offsets read upward on the vertical axis, as the source writes them.
    const to = relation.axis === "horizontal"
      ? { ...from, x: from.x + change }
      : { ...from, y: from.y - change };
    this.actions.translation.submit({
      snapshotId: this.state.snapshot.snapshot_id,
      nodeId: objectId,
      pageId: object.page_id,
      mode: this.canKeepRelations(objectId) ? "relative" : "absolute",
      fromBounds: from,
      toBounds: to,
    });
    this.actions.render();
  }

  finishDrag(event) {
    const drag = this.drag;
    if (!drag || event.pointerId !== drag.pointerId) return;
    this.updateDrag(event);
    this.cleanup();
    if (!drag.active) {
      this.notifyPointerOperationFinished();
      return;
    }
    const dx = drag.to.x - drag.from.x;
    const dy = drag.to.y - drag.from.y;
    if (Math.abs(dx) < pointerMovementTolerance &&
        Math.abs(dy) < pointerMovementTolerance) {
      this.actions.render();
      this.notifyPointerOperationFinished();
      return;
    }
    const aligned = this.dragAlignment(drag);
    this.actions.translation.submit({
      snapshotId: this.state.snapshot.snapshot_id,
      nodeId: drag.object.id,
      pageId: drag.object.page_id,
      mode: aligned ? "align" : this.dragModeOf(drag),
      fromBounds: drag.from,
      toBounds: drag.to,
      ...(aligned ? { alignment: aligned.alignment } : {}),
    });
    this.notifyPointerOperationFinished();
  }

  cancelDrag() {
    this.cleanup();
    this.actions.render();
    this.notifyPointerOperationFinished();
  }

  notifyPointerOperationFinished() {
    this.actions.relativeAdjustmentChanged?.();
    this.actions.pointerOperationFinished?.();
  }

  cleanup() {
    const drag = this.drag;
    if (!drag) return;
    drag.group.classList.remove("is-dragging");
    drag.group.removeEventListener("pointermove", this.updateDrag);
    drag.group.removeEventListener("pointerup", this.finishDrag);
    drag.group.removeEventListener("pointercancel", this.cancelDrag);
    drag.guideLayer.remove();
    this.drag = null;
  }

  frameByNode(page, nodeId) {
    if (nodeId === page.id) {
      return { x: 0, y: 0, width: page.width, height: page.height };
    }
    const object = this.state.snapshot.layout.objects.find((candidate) =>
      candidate.id === nodeId
    );
    if (!object) return null;
    const translated = this.actions.translation.frame(page, object);
    const frame = this.actions.componentWidth.frame(page, object, translated);
    if (this.drag?.page.id === page.id && this.drag.nodeIds.includes(nodeId)) {
      return {
        ...frame,
        x: frame.x + this.drag.to.x - this.drag.from.x,
        y: frame.y + this.drag.to.y - this.drag.from.y,
      };
    }
    return frame;
  }

  activeInsertionController() {
    return this.state.shapeTool === "icon" ? this.actions.icon : this.actions.shape;
  }

  cancelInsertion() {
    for (const controller of [this.actions.shape, this.actions.icon, this.actions.image]) {
      if (controller?.isBusy() && controller.cancel()) return true;
    }
    return this.activeInsertionController().cancel();
  }

  canInsert(pageId) {
    return this.activeInsertionController().canInsert(pageId);
  }
}

export function resizedBounds(original, direction, point, page) {
  let left = original.x;
  let right = original.x + original.width;
  let top = original.y;
  let bottom = original.y + original.height;
  if (direction.includes("left")) {
    left = Math.min(right - minimumResizedShapeExtent, point.x);
  }
  if (direction.includes("right")) {
    right = Math.max(left + minimumResizedShapeExtent, point.x);
  }
  if (direction.includes("top")) {
    top = Math.min(bottom - minimumResizedShapeExtent, point.y);
  }
  if (direction.includes("bottom")) {
    bottom = Math.max(top + minimumResizedShapeExtent, point.y);
  }
  left = Math.max(0, left);
  top = Math.max(0, top);
  right = Math.min(page.width, right);
  bottom = Math.min(page.height, bottom);
  return {
    x: left,
    y: top,
    width: right - left,
    height: bottom - top,
  };
}

function boundsDistance(left, right) {
  return Math.max(
    Math.abs(left.x - right.x),
    Math.abs(left.y - right.y),
    Math.abs(left.width - right.width),
    Math.abs(left.height - right.height),
  );
}

function placementPoint(placement, event) {
  const point = clampPoint(svgPoint(placement.svg, event), placement.page);
  if (!isLineKind(placement.kind) || !event.shiftKey) return point;
  return snapLineEnd(placement.start, point, placement.page);
}

function snapLineEnd(start, current, page) {
  const dx = current.x - start.x;
  const dy = current.y - start.y;
  const length = Math.hypot(dx, dy);
  if (length === 0) return current;
  const angle = Math.round(Math.atan2(dy, dx) / lineSnapAngle) * lineSnapAngle;
  const vector = { x: Math.cos(angle) * length, y: Math.sin(angle) * length };
  const scale = Math.min(1, vectorBoundaryScale(start, vector, page));
  return {
    x: start.x + vector.x * scale,
    y: start.y + vector.y * scale,
  };
}

function vectorBoundaryScale(start, vector, page) {
  let scale = Infinity;
  if (vector.x > 0) scale = Math.min(scale, (page.width - start.x) / vector.x);
  else if (vector.x < 0) scale = Math.min(scale, -start.x / vector.x);
  if (vector.y > 0) scale = Math.min(scale, (page.height - start.y) / vector.y);
  else if (vector.y < 0) scale = Math.min(scale, -start.y / vector.y);
  return Number.isFinite(scale) ? Math.max(0, scale) : 1;
}

function lineGeometry(start, end, page) {
  if (Math.hypot(end.x - start.x, end.y - start.y) >= minimumPlacementLength) {
    return { start: { ...start }, end: { ...end } };
  }
  const availableRight = page.width - start.x;
  const availableLeft = start.x;
  const direction = availableRight >= defaultLineLength ||
      availableRight >= availableLeft
    ? 1
    : -1;
  const available = direction > 0 ? availableRight : availableLeft;
  const offset = direction * Math.min(defaultLineLength, available);
  return {
    start: { ...start },
    end: { x: start.x + offset, y: start.y },
  };
}

function shapeBounds(start, current, kind, page) {
  const bounds = placementBounds(start, current, kind);
  if (bounds.width >= minimumPlacementLength &&
      bounds.height >= minimumPlacementLength) return bounds;
  return defaultBounds(start, page, kind);
}

function placementBounds(start, current, kind) {
  const dx = current.x - start.x;
  const dy = current.y - start.y;
  if (kind === "circle") {
    const size = Math.min(Math.abs(dx), Math.abs(dy));
    return {
      x: dx < 0 ? start.x - size : start.x,
      y: dy < 0 ? start.y - size : start.y,
      width: size,
      height: size,
    };
  }
  return {
    x: Math.min(start.x, current.x),
    y: Math.min(start.y, current.y),
    width: Math.abs(dx),
    height: Math.abs(dy),
  };
}

function defaultBounds(point, page, kind) {
  const size = kind === "icon"
    ? { width: 72, height: 72 }
    : kind === "circle"
    ? { width: 120, height: 120 }
    : kind === "arrow"
    ? { width: 170, height: 90 }
    : kind === "speech_bubble"
    ? { width: 180, height: 120 }
    : { width: 160, height: 100 };
  return {
    x: Math.min(page.width - size.width, Math.max(0, point.x - size.width / 2)),
    y: Math.min(page.height - size.height, Math.max(0, point.y - size.height / 2)),
    ...size,
  };
}

function arrowPoints(bounds) {
  const x = bounds.x;
  const y = bounds.y;
  const width = bounds.width;
  const height = bounds.height;
  return [
    [x, y + height * 0.25],
    [x + width * 0.66, y + height * 0.25],
    [x + width * 0.66, y],
    [x + width, y + height * 0.5],
    [x + width * 0.66, y + height],
    [x + width * 0.66, y + height * 0.75],
    [x, y + height * 0.75],
  ].map((point) => point.join(",")).join(" ");
}

function speechBubblePath(bounds) {
  const x = bounds.x;
  const y = bounds.y;
  const width = bounds.width;
  const height = bounds.height;
  return [
    `M ${x + width * 0.12} ${y + height * 0.05}`,
    `L ${x + width * 0.88} ${y + height * 0.05}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.98} ${y + height * 0.15}`,
    `L ${x + width * 0.98} ${y + height * 0.68}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.88} ${y + height * 0.78}`,
    `L ${x + width * 0.48} ${y + height * 0.78}`,
    `L ${x + width * 0.28} ${y + height * 0.98}`,
    `L ${x + width * 0.31} ${y + height * 0.78}`,
    `L ${x + width * 0.12} ${y + height * 0.78}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.02} ${y + height * 0.68}`,
    `L ${x + width * 0.02} ${y + height * 0.15}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.12} ${y + height * 0.05}`,
    "Z",
  ].join(" ");
}

function setShapeGeometry(shape, kind, geometry) {
  if (isLineKind(kind)) {
    setLineShape(shape, geometry.start, geometry.end, {
      route: kind === "elbow_line" ? "elbow" : geometry.route,
      arrow_start: geometry.arrow_start ?? geometry.arrowStart,
      arrow_end: geometry.arrow_end ?? geometry.arrowEnd,
      stroke: geometry.stroke,
    });
    return;
  }
  const bounds = geometry.bounds;
  if (kind === "icon" || kind === "image") {
    setRect(shape, bounds);
  } else if (kind === "circle") {
    shape.setAttribute("cx", String(bounds.x + bounds.width / 2));
    shape.setAttribute("cy", String(bounds.y + bounds.height / 2));
    shape.setAttribute("rx", String(bounds.width / 2));
    shape.setAttribute("ry", String(bounds.height / 2));
  } else if (kind === "arrow") {
    shape.setAttribute("points", arrowPoints(bounds));
  } else if (kind === "speech_bubble") {
    shape.setAttribute("d", speechBubblePath(bounds));
  } else {
    setRect(shape, bounds);
  }
}

function setLineShape(path, start, end, style = {}) {
  path.setAttribute("d", linePathData(start, end, style));
  path.setAttribute("fill", "none");
}

function setCirclePoint(circle, point) {
  circle.setAttribute("cx", String(point.x));
  circle.setAttribute("cy", String(point.y));
}

function applyShapeStyle(shape, kind, style) {
  if (isLineKind(kind)) {
    shape.style.fill = "none";
  } else {
    shape.style.fill = style.fill.enabled ? style.fill.color : "none";
    shape.style.fillOpacity = String(style.fill.opacity);
  }
  shape.style.stroke = isLineKind(kind) || style.stroke.enabled
    ? style.stroke.color
    : "none";
  shape.style.strokeWidth = String(style.stroke.width);
  applyStrokeStyle(shape, style.stroke);
}

function applyIconPreview(image, svg, color) {
  if (!svg) return;
  const source = svg.split("currentColor").join(color);
  image.setAttribute("href", `data:image/svg+xml,${encodeURIComponent(source)}`);
}

function lineTargetSegment(frame, target) {
  return {
    start: {
      x: frame.x + target.start.x * frame.width,
      y: frame.y + target.start.y * frame.height,
    },
    end: {
      x: frame.x + target.end.x * frame.width,
      y: frame.y + target.end.y * frame.height,
    },
  };
}

function linePathData(start, end, style) {
  const elbow = style.route === "elbow";
  const bend = elbow ? { x: end.x, y: start.y } : null;
  const points = bend && pointsDiffer(start, bend) && pointsDiffer(bend, end)
    ? [start, bend, end]
    : [start, end];
  const commands = [`M ${start.x} ${start.y}`];
  for (const point of points.slice(1)) commands.push(`L ${point.x} ${point.y}`);
  const arrowSize = Math.max(
    lineArrowMinimumSize,
    Number(style.stroke?.width || defaultLineStrokeWidth) * lineArrowStrokeScale,
  );
  if (style.arrow_start && points.length > 1) {
    commands.push(arrowHeadPath(points[0], points[1], arrowSize));
  }
  if (style.arrow_end && points.length > 1) {
    commands.push(arrowHeadPath(points.at(-1), points.at(-2), arrowSize));
  }
  return commands.join(" ");
}

function arrowHeadPath(tip, tangent, size) {
  const dx = tip.x - tangent.x;
  const dy = tip.y - tangent.y;
  const length = Math.hypot(dx, dy) || 1;
  const ux = dx / length;
  const uy = dy / length;
  const px = -uy;
  const py = ux;
  const inset = size * lineArrowInsetRatio;
  const halfHeight = size * lineArrowHalfHeightRatio;
  const baseX = tip.x - ux * inset;
  const baseY = tip.y - uy * inset;
  return `M ${baseX + px * halfHeight} ${baseY + py * halfHeight} ` +
    `L ${tip.x} ${tip.y} ` +
    `L ${baseX - px * halfHeight} ${baseY - py * halfHeight}`;
}

function pointsDiffer(left, right) {
  return left.x !== right.x || left.y !== right.y;
}

function isLineKind(kind) {
  return kind === "line" || kind === "elbow_line";
}

function applyStrokeStyle(shape, stroke) {
  shape.style.strokeLinecap = stroke.style === "dotted" ||
      stroke.style === "dash_dot"
    ? "round"
    : "butt";
  if (stroke.style === "dashed") {
    shape.style.strokeDasharray = "8 5";
  } else if (stroke.style === "dotted") {
    shape.style.strokeDasharray = `${stroke.width} 4`;
  } else if (stroke.style === "dash_dot") {
    shape.style.strokeDasharray = `8 4 ${stroke.width} 4`;
  } else {
    shape.style.strokeDasharray = "none";
  }
}

function isTypingTarget(target) {
  return Boolean(target?.closest?.(
    "input, textarea, select, [contenteditable]:not([contenteditable='false'])",
  ));
}

export function selectedObjectBelongsToPage(snapshot, objectId, pageId) {
  return objectId != null &&
    snapshot.layout.objects.some((object) =>
      object.id === objectId && object.page_id === pageId
    );
}

/** A marker at the top-right corner of a placement with layout problems. */
function problemMarker(frame, problems) {
  const marker = svgElement("g", `problem-marker problem-marker--${worstSeverity(problems)}`);
  marker.style.transform =
    `translate(${frame.x + frame.width}px, ${frame.y}px) scale(calc(1 / var(--preview-scale, 1)))`;
  const circle = svgElement("circle");
  circle.setAttribute("r", "7");
  const mark = svgElement("text");
  mark.setAttribute("text-anchor", "middle");
  mark.setAttribute("dominant-baseline", "central");
  mark.textContent = "!";
  const title = svgElement("title");
  title.textContent = problems.map((problem) => problem.message).join("\n");
  marker.append(title, circle, mark);
  return marker;
}

/**
 * Whether `nodeId`'s position on `axis` follows `dependencyId`'s through the
 * snapshot's relations, so holding one to the other would form a cycle.
 */
function placedFrom(snapshot, nodeId, dependencyId, axis) {
  const pending = [nodeId];
  const visited = new Set();
  while (pending.length) {
    const current = pending.pop();
    if (current === dependencyId) return true;
    if (visited.has(current)) continue;
    visited.add(current);
    for (const relation of snapshot.layout.relations) {
      if (relation.target?.node_id === current && relation.axis === axis &&
          relation.source?.type === "node") {
        pending.push(relation.source.node_id);
      }
    }
  }
  return false;
}
