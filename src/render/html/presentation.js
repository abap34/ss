import { element, setAttributes, svgElement, svgNamespace, svgPoint } from "@ss/dom";
import { SpeakerView, acceptsInput, toolLabels } from "@ss/speaker";

const minimumScale = 1;
const maximumScale = 6;
const pinchSensitivity = 0.004;
const wheelDeltaModeLine = 1;
const wheelDeltaModePage = 2;
const wheelLinePixels = 16;
const scrollNavigationThreshold = 180;
const scrollGestureIdleMs = 220;
const navigationCooldownMs = 450;
const fitMarginRatio = 0.02;
// Owner of strokes and pointers that come from the projected slide.
const projectionInput = "projection";
const defaultPenColor = "#ff3b30";
const controlsIntroHoldMs = 2000;
const controlsIntroFadeMs = 800;
const controlsIntroDurationMs = controlsIntroHoldMs + controlsIntroFadeMs;

export function createPresentationState() {
  return { active: false, pageId: null, speaker: false, tool: "none", penColor: defaultPenColor, strokes: new Map() };
}

// The host supplies page geometry and DOM content; no editor or transport state
// crosses this boundary. Dimensions are in points, matching the rendering IR.
//
// Annotations are one shared store in page coordinates: committed strokes per
// page, the stroke being drawn, and the laser pointer. The projected slide and
// every presenter preview of the current slide are views of that store, so
// input from either side is mapped into page points once and then drawn by
// every view at its own scale. The presenter window is a same-origin document
// driven by this controller, so no message transport is involved.
export class PresentationController {
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.speaker = new SpeakerView({
      getPages: () => this.actions.getPages(),
      getPageId: () => this.state.pageId,
      previewPage: (id) => this.actions.previewPage?.(id),
      renderPreview: (root) => this.actions.renderPreview?.(root),
      previous: () => this.previous(),
      next: () => this.next(),
      handleKeydown: (event) => this.handleKeydown(event),
      showSlides: () => {
        this.state.speaker = false;
        this.actions.render();
      },
      getTool: () => this.state.tool,
      hasInk: () => this.hasInk(),
      setTool: (tool) => this.setTool(tool),
      clearInk: () => this.clearInk(),
      mountAnnotations: (frame, page) => this.mountPreviewAnnotations(frame, page),
      previewPointer: (event, frame) => this.handlePreviewPointer(event, frame),
      allowWindow: actions.allowSpeakerWindow === true,
    });
    this.scale = minimumScale;
    this.pan = { x: 0, y: 0 };
    this.fit = null;
    this.dragPan = null;
    this.touches = new Map();
    this.touchPan = null;
    // { pointerId, owner, pageId, points } and { owner, pageId, x, y }, in
    // page points. The owner is the input surface (projectionInput or a
    // presenter preview frame), so input or a pointer leaving one surface
    // never ends a stroke or hides a pointer that another surface controls.
    this.stroke = null;
    this.pointer = null;
    this.lastNavAt = 0;
    this.lastWheelAt = 0;
    this.scrollAccumulator = 0;
    this.pageEl = null;
    this.stageEl = null;
    // The projected slide's annotation view: { svg, dot, page }.
    this.audience = null;
    this.controlsVisible = false;
    this.controlsIntroElapsed = controlsIntroDurationMs;
    this.controlsIntroAnimation = null;
    this.controlsIntroFrame = null;
    this.controlsBar = null;
    this.focusedControlKind = null;
    this.syncControlsIntroduction = this.syncControlsIntroduction.bind(this);
    this.handleKeydown = this.handleKeydown.bind(this);
    this.handleResize = this.handleResize.bind(this);
    this.handleWheel = this.handleWheel.bind(this);
    this.handlePointerDown = this.handlePointerDown.bind(this);
    this.handlePointerMove = this.handlePointerMove.bind(this);
    this.handlePointerUp = this.handlePointerUp.bind(this);
    this.handleContextMenu = this.handleContextMenu.bind(this);
    window.addEventListener("keydown", this.handleKeydown);
    window.addEventListener("resize", this.handleResize);
    window.addEventListener("focus", this.syncControlsIntroduction);
    window.addEventListener("blur", this.syncControlsIntroduction);
    document.addEventListener("visibilitychange", this.syncControlsIntroduction);
  }

  dispose() {
    this.speaker.close();
    window.removeEventListener("keydown", this.handleKeydown);
    window.removeEventListener("resize", this.handleResize);
    window.removeEventListener("focus", this.syncControlsIntroduction);
    window.removeEventListener("blur", this.syncControlsIntroduction);
    document.removeEventListener("visibilitychange", this.syncControlsIntroduction);
    this.stopControlsIntroduction();
    this.controlsBar = null;
    this.cleanupGestures();
  }

  start(pageId = null) {
    const pages = this.actions.getPages();
    if (pages.length === 0) return;
    const resolved = pageId != null && pages.some((page) => page.id === pageId)
      ? pageId
      : pages[0].id;
    this.state.active = true;
    this.state.speaker = false;
    this.speaker.start();
    this.state.pageId = resolved;
    this.state.tool = "none";
    this.pointer = null;
    this.controlsVisible = false;
    this.focusedControlKind = null;
    this.stopControlsIntroduction();
    this.controlsIntroElapsed = 0;
    this.resetView();
    this.actions.render();
  }

  exit() {
    if (!this.state.active) return;
    this.state.active = false;
    this.state.speaker = false;
    this.speaker.close();
    this.state.tool = "none";
    this.state.strokes = new Map();
    this.pointer = null;
    this.stopControlsIntroduction();
    this.controlsBar = null;
    this.cleanupGestures();
    this.actions.render();
    this.actions.onExit?.();
  }

  next() {
    this.step(1);
  }

  previous() {
    this.step(-1);
  }

  step(offset) {
    if (!this.state.active) return;
    const pages = this.actions.getPages();
    const index = pageIndex(pages, this.state.pageId);
    if (index < 0) return;
    const next = index + offset;
    if (next < 0 || next >= pages.length) return;
    this.goToIndex(next);
  }

  // A negative index (as passed by the "End" key handler) means "last page";
  // step() above clamps its own range and never forwards a negative index.
  goToIndex(index) {
    const pages = this.actions.getPages();
    if (pages.length === 0) return;
    const resolvedIndex = index < 0
      ? pages.length - 1
      : Math.min(pages.length - 1, index);
    const page = pages[resolvedIndex];
    if (!page || page.id === this.state.pageId) return;
    this.state.pageId = page.id;
    this.pointer = null;
    this.actions.onPageChange?.(page.id);
    this.resetView();
    this.actions.render();
  }

  // Tool and ink changes update the mounted views in place. A full render
  // would rebuild the presenter previews, re-rendering their embedded PDFs
  // and dropping focus from the button that was just pressed.
  setTool(tool) {
    if (!this.state.active) return;
    this.cancelStroke();
    this.state.tool = this.state.tool === tool
      ? "none"
      : tool;
    if (this.state.tool !== "laser") this.pointer = null;
    this.syncTool();
    this.syncPointer();
  }

  clearInk() {
    const pageId = this.state.pageId;
    if (pageId == null) return;
    this.state.strokes.delete(pageId);
    this.syncInk();
  }

  undoStroke() {
    const pageId = this.state.pageId;
    const list = this.state.strokes.get(pageId);
    if (!list || list.length === 0) return;
    list.pop();
    if (list.length === 0) this.state.strokes.delete(pageId);
    this.syncInk();
  }

  hasInk() {
    return Boolean(this.state.strokes.get(this.state.pageId)?.length);
  }

  resetView() {
    this.scale = minimumScale;
    this.pan = { x: 0, y: 0 };
    this.scrollAccumulator = 0;
  }

  render() {
    this.stopControlsIntroduction();
    this.cleanupGestures();
    // Hosts detach the previous overlay first, so a pointer owned by an inline
    // presenter preview that is being rebuilt has lost its input surface.
    if (this.pointer && this.pointer.owner !== projectionInput && !this.pointer.owner.isConnected) this.pointer = null;
    const overlay = element("div", "presentation-overlay");
    const pages = this.actions.getPages();
    const page = findPage(pages, this.state.pageId) || pages[0] || null;
    const stage = element("div", "presentation-stage");
    stage.tabIndex = -1;
    this.stageEl = stage;
    this.syncStageTool();
    stage.addEventListener("wheel", this.handleWheel, { passive: false });
    stage.addEventListener("pointerdown", this.handlePointerDown);
    stage.addEventListener("pointermove", this.handlePointerMove);
    stage.addEventListener("pointerup", this.handlePointerUp);
    stage.addEventListener("pointercancel", this.handlePointerUp);
    stage.addEventListener("contextmenu", this.handleContextMenu);
    stage.addEventListener("pointerleave", () => this.hidePointer(projectionInput));

    if (page) {
      this.fit = fitDimensions(page, viewportSize());
      const pageBox = element("div", "presentation-page");
      const surface = element("div", "presentation-page-surface");
      const content = element("div", "presentation-content");
      content.append(this.actions.renderPage(page.id));
      surface.append(content);
      const ink = svgElement("svg", "presentation-ink-layer");
      ink.setAttribute("viewBox", `0 0 ${page.width} ${page.height}`);
      surface.append(ink);
      // The dot lives in the page box, positioned in page percentages, so
      // zoom, pan and window resizes move it with the slide.
      const laser = element("div", "presentation-laser-dot");
      laser.hidden = true;
      pageBox.append(surface, laser);
      stage.append(pageBox);
      this.pageEl = pageBox;
      this.audience = { svg: ink, dot: laser, page };
      this.drawInk(this.audience);
      this.placePointer(this.audience);
      this.applyTransform();
    } else {
      this.fit = null;
      this.pageEl = null;
      this.audience = null;
    }

    const controls = this.controls(page, pages);
    overlay.append(stage, controls);
    if (this.state.speaker) {
      overlay.classList.add("presentation-speaker-active");
      overlay.append(this.speaker.render());
    } else this.speaker.releaseEmbedded();
    this.speaker.refresh();
    // The control bar's visibility (hover/focus) and focused button live on
    // this JS-tracked state rather than pure CSS :hover/:focus-within,
    // because every navigation click rebuilds the whole overlay: without
    // this, the freshly created bar would start unhovered/unfocused and
    // flash hidden for a frame even though the pointer never left it.
    if (this.focusedControlKind) {
      const kind = this.focusedControlKind;
      requestAnimationFrame(() => {
        if (!controls.isConnected) return;
        const target = controls.querySelector(`[data-control-kind="${kind}"]`);
        if (target && !target.disabled) target.focus();
      });
    }
    return overlay;
  }

  controls(page, pages) {
    const bar = element("div", "presentation-controls");
    bar.classList.toggle("is-visible", this.controlsVisible);
    bar.setAttribute("role", "toolbar");
    bar.setAttribute("aria-label", "Presentation controls");
    this.controlsBar = bar;
    this.startControlsIntroduction();
    const syncVisible = () => {
      if (bar !== this.controlsBar) return;
      this.controlsVisible = bar.matches(":hover") || bar.contains(document.activeElement);
      if (this.controlsVisible) {
        this.stopControlsIntroduction();
        this.controlsIntroElapsed = controlsIntroDurationMs;
      }
      bar.classList.toggle("is-visible", this.controlsVisible);
    };
    bar.addEventListener("pointerenter", syncVisible);
    bar.addEventListener("pointerleave", syncVisible);
    bar.addEventListener("focusin", (event) => {
      this.focusedControlKind = event.target.dataset.controlKind || null;
      syncVisible();
    });
    bar.addEventListener("focusout", () => {
      this.focusedControlKind = null;
      syncVisible();
    });
    const index = page ? pageIndex(pages, page.id) : -1;

    const previous = this.controlButton("prev", "Previous slide", () => this.previous());
    previous.disabled = index <= 0;
    const next = this.controlButton("next", "Next slide", () => this.next());
    next.disabled = index < 0 || index >= pages.length - 1;

    const laser = this.controlButton("laser", toolLabels.laser, () => this.setTool("laser"));
    const pen = this.controlButton("pen", toolLabels.pen, () => this.setTool("pen"));
    const clear = this.controlButton("clear", toolLabels.clear, () => this.clearInk());
    syncToolButton(laser, this.state.tool === "laser");
    syncToolButton(pen, this.state.tool === "pen");
    clear.disabled = !(page && this.state.strokes.get(page.id)?.length);

    const counter = element("span", "presentation-counter");
    counter.textContent = index >= 0 ? `${index + 1} / ${pages.length}` : "";

    const exit = this.controlButton("exit", "Exit presentation", () => this.exit());

    bar.append(previous, next, laser, pen, clear, counter);
    const speaker = this.controlButton("speaker", "Presenter view (S)", () => this.toggleSpeaker());
    speaker.setAttribute("aria-pressed", String(this.state.speaker));
    bar.append(speaker);
    if (this.actions.toggleFullscreen) {
      bar.append(this.controlButton("fullscreen", "Toggle full screen", this.actions.toggleFullscreen));
    }
    bar.append(exit);
    requestAnimationFrame(() => {
      if (bar.isConnected) syncVisible();
    });
    return bar;
  }

  startControlsIntroduction() {
    if (!this.controlsBar || this.controlsIntroElapsed >= controlsIntroDurationMs) return;
    const animation = this.controlsBar.animate([
      { opacity: 1 },
      { opacity: 1, offset: controlsIntroHoldMs / controlsIntroDurationMs, easing: "ease-out" },
      { opacity: 0 },
    ], { duration: controlsIntroDurationMs, fill: "both" });
    animation.pause();
    animation.currentTime = this.controlsIntroElapsed;
    this.controlsIntroAnimation = animation;
    animation.onfinish = () => this.stopControlsIntroduction();
    this.syncControlsIntroduction();
  }

  revealControls() {
    if (this.controlsVisible) return;
    this.controlsIntroElapsed = 0;
    if (this.controlsIntroAnimation) {
      this.controlsIntroAnimation.currentTime = 0;
      this.syncControlsIntroduction();
    } else {
      this.startControlsIntroduction();
    }
  }

  syncControlsIntroduction() {
    cancelAnimationFrame(this.controlsIntroFrame);
    this.controlsIntroFrame = null;
    const animation = this.controlsIntroAnimation;
    if (!animation) return;
    animation.pause();
    if (document.visibilityState !== "visible" || !document.hasFocus()) return;
    // Give the connected controls a paint before consuming their visible time.
    // A CLI-opened browser can load while its window is still in the background.
    this.controlsIntroFrame = requestAnimationFrame(() => {
      const bar = this.controlsBar;
      if (!bar?.isConnected || getComputedStyle(bar).visibility !== "visible") {
        this.syncControlsIntroduction();
        return;
      }
      this.controlsIntroFrame = requestAnimationFrame(() => {
        this.controlsIntroFrame = null;
        animation.play();
      });
    });
  }

  stopControlsIntroduction() {
    cancelAnimationFrame(this.controlsIntroFrame);
    this.controlsIntroFrame = null;
    const animation = this.controlsIntroAnimation;
    if (!animation) return;
    // Preserve progress when navigation rebuilds the overlay.
    this.controlsIntroElapsed = Math.min(Number(animation.currentTime ?? 0), controlsIntroDurationMs);
    animation.onfinish = null;
    animation.cancel();
    this.controlsIntroAnimation = null;
  }

  controlButton(kind, label, handler) {
    const button = element("button", "presentation-control");
    button.type = "button";
    button.title = label;
    button.setAttribute("aria-label", label);
    button.dataset.controlKind = kind;
    button.append(kind === "clear" ? clearInkIcon() : element("span", `presentation-icon presentation-icon--${kind}`));
    button.addEventListener("click", handler);
    return button;
  }

  strokeElement(doc, points, live = false) {
    const polyline = doc.createElementNS(svgNamespace, "polyline");
    polyline.setAttribute("class", live ? "presentation-ink-stroke presentation-ink-stroke--live" : "presentation-ink-stroke");
    polyline.style.stroke = this.state.penColor || defaultPenColor;
    polyline.setAttribute("points", pointsAttribute(points));
    return polyline;
  }

  // Every mounted view of the current slide: the projection and the current
  // slide preview of each open presenter view.
  annotationViews() {
    const views = this.speaker.annotationViews();
    if (this.audience) views.unshift(this.audience);
    return views;
  }

  mountPreviewAnnotations(frame, page) {
    const doc = frame.ownerDocument;
    const svg = doc.createElementNS(svgNamespace, "svg");
    setAttributes(svg, {
      class: "speaker-ink-layer",
      viewBox: `0 0 ${page.width} ${page.height}`,
      preserveAspectRatio: "none",
      "aria-hidden": "true",
    });
    const dot = doc.createElement("div");
    dot.className = "presentation-laser-dot";
    dot.hidden = true;
    frame.append(svg, dot);
    const view = { svg, dot, page };
    this.drawInk(view);
    this.placePointer(view);
    return view;
  }

  drawInk(view) {
    const doc = view.svg.ownerDocument;
    view.svg.replaceChildren(...(this.state.strokes.get(view.page.id) || []).map((points) => this.strokeElement(doc, points)));
    if (this.stroke?.pageId === view.page.id) view.svg.append(this.strokeElement(doc, this.stroke.points, true));
  }

  drawLiveStroke() {
    const stroke = this.stroke;
    if (!stroke) return;
    for (const view of this.annotationViews()) {
      if (view.page.id !== stroke.pageId) continue;
      let live = view.svg.querySelector(".presentation-ink-stroke--live");
      if (!live) {
        live = this.strokeElement(view.svg.ownerDocument, [], true);
        view.svg.append(live);
      }
      live.setAttribute("points", pointsAttribute(stroke.points));
    }
  }

  syncInk() {
    for (const view of this.annotationViews()) this.drawInk(view);
    const clear = this.controlsBar?.querySelector('[data-control-kind="clear"]');
    if (clear) clear.disabled = !this.hasInk();
    this.speaker.syncTools();
  }

  syncStageTool() {
    this.stageEl?.classList.toggle("presentation-stage--laser", this.state.tool === "laser");
    this.stageEl?.classList.toggle("presentation-stage--pen", this.state.tool === "pen");
  }

  syncTool() {
    this.syncStageTool();
    for (const tool of ["laser", "pen"]) {
      const button = this.controlsBar?.querySelector(`[data-control-kind="${tool}"]`);
      if (button) syncToolButton(button, this.state.tool === tool);
    }
    this.speaker.syncTools();
  }

  placePointer(view) {
    const pointer = this.pointer;
    const visible = pointer !== null && pointer.pageId === view.page.id;
    view.dot.hidden = !visible;
    if (!visible) return;
    view.dot.style.left = `${(pointer.x / view.page.width) * 100}%`;
    view.dot.style.top = `${(pointer.y / view.page.height) * 100}%`;
  }

  syncPointer() {
    for (const view of this.annotationViews()) this.placePointer(view);
  }

  showPointer(owner, pageId, point) {
    this.pointer = { owner, pageId, x: point.x, y: point.y };
    this.syncPointer();
  }

  hidePointer(owner) {
    if (this.pointer?.owner !== owner) return;
    this.pointer = null;
    this.syncPointer();
  }

  cleanupGestures() {
    this.dragPan = null;
    this.touchPan = null;
    this.touches.clear();
    this.stroke = null;
  }

  handleResize() {
    if (!this.state.active || !this.pageEl) return;
    const pages = this.actions.getPages();
    const page = findPage(pages, this.state.pageId);
    if (!page) return;
    this.fit = fitDimensions(page, viewportSize());
    this.applyTransform();
  }

  toggleSpeaker() {
    this.state.speaker = !this.state.speaker;
    this.actions.render();
  }

  handleKeydown(event) {
    if (!this.state.active || event.defaultPrevented || acceptsInput(event.target)) return;
    if (event.target?.closest?.("button") && (event.key === " " || event.key === "Enter")) return;
    if (
      (event.ctrlKey || event.metaKey) && !event.shiftKey && !event.altKey &&
      event.key.toLowerCase() === "z"
    ) {
      event.preventDefault();
      this.undoStroke();
      return;
    }
    if (event.ctrlKey || event.metaKey || event.altKey) return;
    switch (event.key) {
    case "s":
    case "S":
      event.preventDefault();
      this.toggleSpeaker();
      return;
    case "l":
    case "L":
      event.preventDefault();
      this.setTool("laser");
      return;
    case "p":
    case "P":
      event.preventDefault();
      this.setTool("pen");
      return;
    case "e":
    case "E":
      event.preventDefault();
      this.clearInk();
      return;
    case "f":
    case "F":
      if (this.actions.toggleFullscreen) {
        event.preventDefault();
        this.actions.toggleFullscreen();
      }
      return;
    case "Escape":
      event.preventDefault();
      this.exit();
      return;
    case "ArrowRight":
    case "ArrowDown":
    case "PageDown":
    case " ":
      event.preventDefault();
      this.next();
      return;
    case "ArrowLeft":
    case "ArrowUp":
    case "PageUp":
      event.preventDefault();
      this.previous();
      return;
    case "Home":
      event.preventDefault();
      this.goToIndex(0);
      return;
    case "End":
      event.preventDefault();
      this.goToIndex(-1);
      return;
    default:
      return;
    }
  }

  handleContextMenu(event) {
    if (!this.state.active) return;
    event.preventDefault();
  }

  handleWheel(event) {
    if (!this.state.active) return;
    event.preventDefault();
    if (event.ctrlKey) {
      const delta = normalizedWheelDelta(event);
      const factor = Math.exp(-delta * pinchSensitivity);
      this.zoomAt(event.clientX, event.clientY, factor);
      this.scrollAccumulator = 0;
      return;
    }
    const now = performance.now();
    if (now - this.lastNavAt < navigationCooldownMs) return;
    // Require a sustained scroll rather than reacting to a single wheel
    // tick: accumulate delta across the gesture and only advance once it
    // passes a real threshold. A pause resets the accumulator, so it
    // reflects one continuous gesture rather than scroll drift over time.
    if (now - this.lastWheelAt > scrollGestureIdleMs) this.scrollAccumulator = 0;
    this.lastWheelAt = now;
    this.scrollAccumulator += normalizedWheelDelta(event);
    if (this.scrollAccumulator > scrollNavigationThreshold) {
      this.scrollAccumulator = 0;
      this.lastNavAt = now;
      this.next();
    } else if (this.scrollAccumulator < -scrollNavigationThreshold) {
      this.scrollAccumulator = 0;
      this.lastNavAt = now;
      this.previous();
    }
  }

  handlePointerDown(event) {
    if (!this.state.active) return;
    if (event.pointerType === "touch") {
      this.touches.set(event.pointerId, { x: event.clientX, y: event.clientY });
      if (this.touches.size === 2) {
        this.cancelStroke();
        this.beginTouchPan();
      }
      return;
    }
    if (event.button === 2) {
      event.preventDefault();
      this.beginMousePan(event);
      return;
    }
    if (event.button !== 0 || this.dragPan || this.touchPan) return;
    if (this.state.tool === "pen" && this.audience) {
      event.preventDefault();
      this.beginStroke(event.pointerId, projectionInput, this.audience.page.id, svgPoint(this.audience.svg, event));
    }
  }

  handlePointerMove(event) {
    if (!this.state.active) return;
    if (event.pointerType !== "touch") this.revealControls();
    if (event.pointerType === "touch" && this.touches.has(event.pointerId)) {
      this.touches.set(event.pointerId, { x: event.clientX, y: event.clientY });
      this.updateTouchPan();
      return;
    }
    if (this.dragPan && event.pointerId === this.dragPan.pointerId) {
      this.updateMousePan(event);
      return;
    }
    if (this.ownsStroke(projectionInput, event)) {
      this.extendStroke(svgPoint(this.audience.svg, event));
      return;
    }
    if (this.state.tool === "laser" && event.pointerType !== "touch" && this.audience) {
      this.showPointer(projectionInput, this.audience.page.id, svgPoint(this.audience.svg, event));
    }
  }

  handlePointerUp(event) {
    if (!this.state.active) return;
    if (event.pointerType === "touch" && this.touches.has(event.pointerId)) {
      this.touches.delete(event.pointerId);
      if (this.touches.size < 2) this.touchPan = null;
      return;
    }
    if (this.dragPan && event.pointerId === this.dragPan.pointerId) {
      this.dragPan = null;
      return;
    }
    if (this.ownsStroke(projectionInput, event)) this.commitStroke();
  }

  // Pointer input on a presenter preview of the current slide. The preview
  // only receives events while a tool is active (see presentation.css).
  handlePreviewPointer(event, frame) {
    const view = frame.annotation;
    if (!this.state.active || !view || !event.isPrimary) return;
    const tool = this.state.tool;
    switch (event.type) {
    case "pointerdown":
      if (event.button !== 0) return;
      if (tool === "pen") {
        event.preventDefault();
        // Keep the stroke when the pointer leaves the preview mid-drag.
        frame.setPointerCapture?.(event.pointerId);
        this.beginStroke(event.pointerId, frame, view.page.id, svgPoint(view.svg, event));
      } else if (tool === "laser") {
        this.showPointer(frame, view.page.id, svgPoint(view.svg, event));
      }
      return;
    case "pointermove":
      if (this.ownsStroke(frame, event)) this.extendStroke(svgPoint(view.svg, event));
      else if (tool === "laser") this.showPointer(frame, view.page.id, svgPoint(view.svg, event));
      return;
    case "pointerup":
    case "pointercancel":
      if (this.ownsStroke(frame, event)) this.commitStroke();
      return;
    case "pointerleave":
      if (tool === "laser") this.hidePointer(frame);
      return;
    default:
      return;
    }
  }

  beginMousePan(event) {
    this.dragPan = {
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      originX: this.pan.x,
      originY: this.pan.y,
    };
  }

  updateMousePan(event) {
    const drag = this.dragPan;
    this.pan = {
      x: drag.originX + (event.clientX - drag.startX),
      y: drag.originY + (event.clientY - drag.startY),
    };
    this.applyTransform();
  }

  beginTouchPan() {
    const centroid = averageCentroid(this.touches);
    this.touchPan = {
      originX: this.pan.x,
      originY: this.pan.y,
      startX: centroid.x,
      startY: centroid.y,
    };
  }

  updateTouchPan() {
    if (!this.touchPan || this.touches.size < 2) return;
    const centroid = averageCentroid(this.touches);
    this.pan = {
      x: this.touchPan.originX + (centroid.x - this.touchPan.startX),
      y: this.touchPan.originY + (centroid.y - this.touchPan.startY),
    };
    this.applyTransform();
  }

  zoomAt(clientX, clientY, factor) {
    if (!this.pageEl || !this.fit) return;
    const nextScale = clamp(this.scale * factor, minimumScale, maximumScale);
    if (nextScale === this.scale) return;
    const rect = this.pageEl.getBoundingClientRect();
    if (rect.width > 0 && rect.height > 0) {
      // Recompute pan so the point under the cursor stays under the cursor
      // as the box grows/shrinks to its new (real, laid-out) size — see
      // applyTransform() for why this must be a real size change rather
      // than an extra transform: scale().
      const fractionX = (clientX - rect.left) / rect.width;
      const fractionY = (clientY - rect.top) / rect.height;
      const viewport = viewportSize();
      const nextWidth = this.fit.width * nextScale;
      const nextHeight = this.fit.height * nextScale;
      this.pan = {
        x: clientX - viewport.width / 2 + nextWidth * (0.5 - fractionX),
        y: clientY - viewport.height / 2 + nextHeight * (0.5 - fractionY),
      };
    }
    this.scale = nextScale;
    this.applyTransform();
  }

  applyTransform() {
    if (!this.pageEl || !this.fit) return;
    // Zoom is expressed as a real box resize (--page-width/--page-height,
    // which the shared page CSS turns into an actual --preview-scale
    // content transform), not an extra transform: scale() on this element.
    // A plain CSS scale would just stretch an already-rasterized layer —
    // blurry text/vectors, and stale-resolution embedded PDF/LaTeX canvases,
    // since their ResizeObserver-driven re-render never fires for a pure
    // transform. Only panning is a transform here, and it has no scale
    // component, so it stays pixel-exact at any zoom level.
    this.pageEl.style.setProperty("--page-width", `${this.fit.width * this.scale}px`);
    this.pageEl.style.setProperty("--page-height", `${this.fit.height * this.scale}px`);
    this.pageEl.style.setProperty("--preview-scale", String(this.fit.scale * this.scale));
    this.pageEl.style.transform = `translate(${this.pan.x}px, ${this.pan.y}px)`;
  }

  ownsStroke(owner, event) {
    return this.stroke !== null && this.stroke.owner === owner && this.stroke.pointerId === event.pointerId;
  }

  beginStroke(pointerId, owner, pageId, point) {
    this.stroke = { pointerId, owner, pageId, points: [point] };
    this.drawLiveStroke();
  }

  extendStroke(point) {
    if (!this.stroke) return;
    this.stroke.points.push(point);
    this.drawLiveStroke();
  }

  commitStroke() {
    const stroke = this.stroke;
    if (!stroke) return;
    this.stroke = null;
    if (stroke.points.length > 1) {
      const list = this.state.strokes.get(stroke.pageId) || [];
      list.push(stroke.points);
      this.state.strokes.set(stroke.pageId, list);
    }
    // Redraw committed ink everywhere and refresh the Clear affordances; the
    // live stroke was drawn directly while the pointer moved.
    this.syncInk();
  }

  cancelStroke() {
    if (!this.stroke) return;
    this.stroke = null;
    this.syncInk();
  }
}

function syncToolButton(button, active) {
  button.setAttribute("aria-pressed", String(active));
  button.classList.toggle("is-active", active);
}

function clearInkIcon() {
  const icon = svgElement("svg", "presentation-icon presentation-icon--clear");
  setAttributes(icon, {
    viewBox: "0 0 24 24",
    "aria-hidden": "true",
    focusable: "false",
  });
  const path = svgElement("path");
  path.setAttribute("d", "M13 4 3 14Q2 15 3 16L7 20H11L21 10Q22 9 21 8L17 4Q15 2 13 4ZM8 9l7 7M11 20H21");
  icon.append(path);
  return icon;
}

function findPage(pages, pageId) {
  return pages.find((page) => page.id === pageId) || null;
}

function pageIndex(pages, pageId) {
  return pages.findIndex((page) => page.id === pageId);
}

function fitDimensions(page, viewport) {
  const marginX = viewport.width * fitMarginRatio;
  const marginY = viewport.height * fitMarginRatio;
  const availableWidth = Math.max(80, viewport.width - marginX * 2);
  const availableHeight = Math.max(60, viewport.height - marginY * 2);
  const scale = Math.min(
    availableWidth / page.width,
    availableHeight / page.height,
  );
  return { width: page.width * scale, height: page.height * scale, scale };
}

function viewportSize() {
  return { width: window.innerWidth, height: window.innerHeight };
}

function averageCentroid(pointsMap) {
  let x = 0;
  let y = 0;
  for (const point of pointsMap.values()) {
    x += point.x;
    y += point.y;
  }
  const count = pointsMap.size || 1;
  return { x: x / count, y: y / count };
}

function pointsAttribute(points) {
  return points.map((point) => `${point.x},${point.y}`).join(" ");
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value));
}

function normalizedWheelDelta(event) {
  if (event.deltaMode === wheelDeltaModeLine) return event.deltaY * wheelLinePixels;
  if (event.deltaMode === wheelDeltaModePage) return event.deltaY * window.innerHeight;
  return event.deltaY;
}
