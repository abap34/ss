import { element } from "./dom.js";
import { renderObjectSheet, sourceButton, syncObjectSheetLocks } from "./details.js";
import {
  iconCatalogPolicy,
  shouldLoadMoreIcons,
} from "./icon-insertion.js";
import { InteractionController } from "./interaction.js";
import { releasePage, renderPage } from "./document.js";
import { placeFloating } from "./floating-placement.js";
import { formatNumber } from "./geometry.js";
import { colorControls, styleControls } from "./style-controls.js";
import { toolIcon } from "./tool-icons.js";

const rulerSize = 26;
const rulerInterval = 100;
const minimumRulerTickSpacing = 50;
const minimumPageCaptionWidth = 640;
const minimumPageCaptionHeight = 360;
const viewportMarginRatio = 0.04;
const wheelDeltaModeLine = 1;
const wheelDeltaModePage = 2;
export const zoomPolicy = Object.freeze({
  minimumScale: 0.1,
  maximumScale: 4,
  pinchSensitivity: 0.004,
  wheelLinePixels: 16,
});
export const buildStatusPresentation = {
  starting: { label: "Starting…", icon: "" },
  restarting: { label: "Restarting…", icon: "" },
  building: { label: "Building…", icon: "" },
  complete: { label: "Build complete", icon: "✓" },
  manual: { label: "Build required", icon: "↻" },
  failed: { label: "Build failed", icon: "!" },
  unavailable: { label: "Language server unavailable", icon: "×" },
};

export class WorkspaceView {
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.root = null;
    this.viewport = null;
    this.iconGalleryKey = null;
    this.iconGalleryScrollTop = 0;
    this.pan = null;
    this.sheetPositionFrame = null;
    this.pageEntries = new Map();
    this.pageWindowFrame = null;
    this.handlePinch = this.handlePinch.bind(this);
    this.beginPan = this.beginPan.bind(this);
    this.updatePan = this.updatePan.bind(this);
    this.finishPan = this.finishPan.bind(this);
    this.interaction = new InteractionController(state, {
      ...actions,
      relativeAdjustmentChanged: () => this.syncRelativeAdjustment(),
      selectionGeometryChanged: () => this.scheduleObjectSheetPosition(),
    });
  }

  resetInteractions() {
    this.interaction.reset();
    this.cleanupPan();
  }

  render(sidebar = null) {
    this.resetInteractions();
    const previousPages = this.pageEntries;
    this.pageEntries = new Map();
    const main = element("main", "workspace");
    main.append(this.toolbar());
    if (sidebar) {
      main.classList.add("has-sidebar");
      main.dataset.sidebar = this.state.sidebar;
      main.append(sidebar);
    }
    const viewport = element("div", "viewport");
    viewport.classList.toggle("viewport--pan", this.state.pointerMode === "pan");
    viewport.addEventListener("scroll", () => {
      this.scheduleObjectSheetPosition();
      this.schedulePageWindow();
    }, { passive: true });
    viewport.addEventListener("wheel", this.handlePinch, { passive: false });
    viewport.addEventListener("pointerdown", this.beginPan, true);
    viewport.addEventListener("pointerdown", (event) => {
      if (event.button !== 0 || this.state.pointerMode !== "select" ||
          this.state.shapeTool !== "select" || this.isPointerOperationActive() ||
          !event.target.matches(
            ".viewport, .pages-stage, .page-shell, .page-surface, .interaction-layer",
          )) return;
      this.actions.clearSelection();
    });
    viewport.addEventListener("click", (event) => {
      if (this.state.pointerMode !== "pan") return;
      event.preventDefault();
      event.stopPropagation();
    }, true);
    const pages = element("div", "pages-stage");
    if (this.state.snapshot) {
      for (const page of this.state.snapshot.layout.pages) {
        pages.append(this.pageShell(page));
        if (previousPages.get(page.id)?.preview &&
            previousPages.get(page.id).snapshot.display === this.state.snapshot.display) {
          this.mountPage(this.pageEntries.get(page.id));
        }
      }
    } else {
      const empty = element("div", "empty-state");
      empty.textContent = emptyPreviewMessage(this.state.buildStatus);
      pages.append(empty);
    }
    viewport.append(pages);
    main.append(viewport);
    const insertBar = this.insertStyleBar();
    if (insertBar) main.append(insertBar);
    const sheet = this.objectSheet();
    if (sheet) main.append(sheet);
    const toast = this.toast();
    if (toast) main.append(toast);
    this.root = main;
    this.viewport = viewport;
    this.syncRelativeAdjustment();
    this.scheduleObjectSheetPosition();
    if (this.state.iconPickerOpen) {
      requestAnimationFrame(() => {
        const search = this.root?.querySelector(".icon-picker-search");
        if (search) {
          search.focus();
          search.setSelectionRange(search.value.length, search.value.length);
        }
        const gallery = this.root?.querySelector(".icon-picker-gallery");
        if (!gallery) return;
        gallery.scrollTop = this.iconGalleryScrollTop;
        this.maybeLoadMoreIcons(gallery);
      });
    }
    return main;
  }

  reconcileRetainedSnapshot(
    previousSnapshot,
    translatedNodeIds = null,
    forceInteractionUpdate = false,
  ) {
    const snapshot = this.state.snapshot;
    if (!this.root?.isConnected || !this.viewport?.isConnected ||
        previousSnapshot?.entry_path !== snapshot?.entry_path ||
        !samePageGeometry(previousSnapshot, snapshot) ||
        !samePageEditingCapabilities(previousSnapshot, snapshot)) {
      return false;
    }
    const visiblePages = snapshot.layout.pages;
    const shells = [...this.viewport.querySelectorAll(".page-shell")];
    if (shells.length !== visiblePages.length) return false;
    const retainedPages = [];
    for (let index = 0; index < visiblePages.length; index += 1) {
      const page = visiblePages[index];
      const shell = shells[index];
      const surface = shell.querySelector(":scope > .page-surface");
      const preview = surface?.querySelector(":scope > .preview");
      const interaction = surface?.querySelector(":scope > .interaction-layer");
      if (Number(shell.dataset.pageId) !== page.id || !surface ||
          Boolean(preview) !== Boolean(interaction)) return false;
      const entry = this.pageEntries.get(page.id);
      if (entry) {
        entry.page = page;
        entry.snapshot = snapshot;
      }
      retainedPages.push({ page, shell, preview, interaction });
    }

    if (!forceInteractionUpdate && translatedNodeIds instanceof Set &&
        translatedNodeIds.size === 0 && sameEditingModel(previousSnapshot, snapshot)) {
      for (const { page, shell } of retainedPages) this.syncPageChrome(shell, page);
      this.updateBuildStatus();
      this.syncToast();
      return true;
    }

    const interactionPageIds = translatedInteractionPages(
      previousSnapshot,
      snapshot,
      translatedNodeIds,
    );
    this.interaction.reset();
    this.cleanupPan();
    for (const retained of retainedPages) {
      const { page, shell, preview, interaction } = retained;
      shell.dataset.pageWidth = String(page.width);
      shell.dataset.pageHeight = String(page.height);
      if (preview && (interactionPageIds == null || interactionPageIds.has(page.id))) {
        this.actions.translation.applyPreview(preview, page.id);
        this.actions.componentWidth.applyPreview(preview, page.id);
        this.actions.shape.applyPreview(preview, page.id);
        this.actions.componentDeletion.applyPreview(preview, page.id);
        interaction.replaceWith(this.interaction.renderLayer(page, preview));
      }
      this.syncPageChrome(shell, page);
    }
    this.updateBuildStatus();
    this.syncObjectSheet();
    this.syncToast();
    this.syncRelativeAdjustment();
    return true;
  }

  isPointerOperationActive() {
    return this.pan != null || this.interaction.isPointerOperationActive();
  }

  objectSheet() {
    const selected = this.selectedObject();
    if (!selected) {
      this.state.objectSheetSelection = null;
      this.state.objectSheetSections = {};
      return null;
    }
    return renderObjectSheet(this.state, selected, {
      revealSource: this.actions.revealSource,
      shape: this.actions.shape,
      translation: this.actions.translation,
      componentWidth: this.actions.componentWidth,
      objectLocks: this.actions.objectLocks,
      detailsChanged: () => this.syncRelativeAdjustment(),
    });
  }

  toast() {
    if (!this.state.toast) return null;
    const toast = element(
      "div",
      `toast toast--${this.state.toast.kind}`,
    );
    toast.setAttribute(
      "role",
      this.state.toast.kind === "error" ? "alert" : "status",
    );
    toast.textContent = this.state.toast.message;
    return toast;
  }

  syncObjectSheet() {
    const current = this.root.querySelector(":scope > .object-sheet");
    const next = this.objectSheet();
    if (current && next) {
      current.replaceWith(next);
    } else if (current) {
      current.remove();
    } else if (next) {
      const toast = this.root.querySelector(":scope > .toast");
      this.root.insertBefore(next, toast);
    }
    this.positionObjectSheet();
    this.scheduleObjectSheetPosition();
  }

  syncObjectLocks(nodeId) {
    if (!this.root?.isConnected || this.isPointerOperationActive()) return false;
    const target = this.actions.objectLocks.target(nodeId);
    const page = this.state.snapshot?.layout.pages.find((item) =>
      item.id === target?.page_id
    );
    const surface = page && this.viewport?.querySelector(
      `.page-shell[data-page-id="${page.id}"] > .page-surface`,
    );
    const preview = surface?.querySelector(":scope > .preview");
    const layer = surface?.querySelector(":scope > .interaction-layer");
    if (!preview || !layer) return false;
    layer.replaceWith(this.interaction.renderLayer(page, preview));
    const sheet = this.root.querySelector(":scope > .object-sheet");
    if (sheet) syncObjectSheetLocks(sheet, this.actions.objectLocks);
    this.positionObjectSheet();
    this.syncRelativeAdjustment();
    return true;
  }

  scheduleObjectSheetPosition() {
    if (this.sheetPositionFrame != null) return;
    this.sheetPositionFrame = requestAnimationFrame(() => {
      this.sheetPositionFrame = null;
      this.positionObjectSheet();
    });
  }

  positionObjectSheet() {
    this.positionInsertStyleBar();
    const sheet = this.root?.querySelector(":scope > .object-sheet");
    const object = this.selectedObject();
    if (!sheet || !object || !this.root.isConnected) {
      this.syncReadout(null);
      return;
    }
    const surface = this.viewport?.querySelector(
      `.page-shell[data-page-id="${object.page_id}"] > .page-surface`,
    );
    if (!surface) return;
    const page = this.state.snapshot.layout.pages.find((item) => item.id === object.page_id);
    const line = this.interaction.lineEndpointDrag;
    const lineFrame = line && {
      x: Math.min(line.start.x, line.end.x),
      y: Math.min(line.start.y, line.end.y),
      width: Math.abs(line.end.x - line.start.x),
      height: Math.abs(line.end.y - line.start.y),
    };
    const resizeBounds = this.interaction.shapeResizeDrag?.bounds ||
      this.interaction.componentWidthInteraction.drag?.bounds || null;
    const frame = resizeBounds || lineFrame ||
      this.actions.shape.pendingBounds(object.id)?.bounds ||
      this.interaction.frameByNode(page, object.id);
    const root = this.root.getBoundingClientRect();
    const viewRect = this.viewport.getBoundingClientRect();
    const rect = surface.getBoundingClientRect();
    const scale = rect.width / page.width;
    const anchor = {
      left: rect.left + frame.x * scale - root.left,
      top: rect.top + frame.y * scale - root.top,
    };
    anchor.right = anchor.left + frame.width * scale;
    anchor.bottom = anchor.top + frame.height * scale;
    const view = relativeBox(viewRect, root);
    const inset = 8;
    // The bar steps aside while the pointer moves, resizes, or pans; a resize
    // shows the size it would apply instead.
    if (this.isPointerOperationActive()) {
      sheet.style.visibility = "hidden";
      this.syncReadout(resizeBounds
        ? { text: `${formatNumber(resizeBounds.width)} × ${formatNumber(resizeBounds.height)}` }
        : this.interaction.dragReadout(), anchor, view);
      return;
    }
    this.syncReadout(null);
    const bar = sheet.querySelector(".sheet-heading");
    const placement = placeFloating(
      { width: bar.offsetWidth, height: bar.offsetHeight },
      anchor,
      view,
      { margin: inset, avoid: guideLabelBoxes(surface, root) },
    );
    sheet.style.visibility = placement ? "visible" : "hidden";
    if (!placement) return;
    sheet.dataset.side = placement.side;
    sheet.style.left = `${placement.x}px`;
    sheet.style.top = `${placement.y}px`;
    sheet.style.setProperty("--sheet-panel-max-width", `${view.right - view.left - 2 * inset}px`);
    sheet.style.setProperty("--sheet-panel-max-height", `${view.bottom - view.top - 2 * inset}px`);
    const panel = sheet.querySelector(".sheet-panel:not([hidden])");
    if (!panel) return;
    const button = sheet.querySelector(`[aria-controls="${panel.id}"]`) || bar;
    placePanel(panel, button, root, {
      left: placement.x,
      top: placement.y,
      right: placement.x + bar.offsetWidth,
      bottom: placement.y + bar.offsetHeight,
    }, view, placement.side === "below" ? ["below", "above"] : ["above", "below"]);
  }

  /**
   * The readout that stands in for the bar while the pointer resizes or moves
   * the selection: the size a resize applies, or what a move writes.
   */
  syncReadout(content, anchor = null, view = null) {
    let readout = this.root?.querySelector(":scope > .resize-readout");
    if (!content || !anchor || !view) {
      readout?.remove();
      return;
    }
    if (!readout) {
      readout = element("div", "resize-readout");
      readout.setAttribute("aria-hidden", "true");
      this.root.append(readout);
    }
    const value = element("span", "readout-value");
    value.textContent = content.text;
    readout.replaceChildren(value);
    if (content.hint) {
      const hint = element("span", "readout-hint");
      hint.textContent = content.hint;
      readout.append(hint);
    }
    const placement = placeFloating(
      { width: readout.offsetWidth, height: readout.offsetHeight },
      anchor,
      view,
    );
    readout.hidden = !placement;
    if (!placement) return;
    readout.style.left = `${placement.x}px`;
    readout.style.top = `${placement.y}px`;
  }

  insertStyleBar() {
    const tool = this.state.shapeTool;
    if (tool === "select") return null;
    const iconActive = tool === "icon";
    const line = tool === "line" || tool === "elbow_line";
    const bar = element("div", "insert-style-bar");
    bar.setAttribute("role", "toolbar");
    bar.setAttribute("aria-label", iconActive
      ? "Style of new icons"
      : line ? "Style of new lines" : "Style of new shapes");
    const draft = this.state.shapeStyle;
    const { items, panels } = iconActive
      ? colorControls("Icon color", this.state.iconDraft.color,
        (color) => this.actions.icon.setColor(color))
      : styleControls({
        line,
        fill: { ...draft.fill },
        stroke: { ...draft.stroke },
        arrowStart: draft.arrowStart,
        arrowEnd: draft.arrowEnd,
      }, {
        change: (next) => this.actions.shape.setDraft({
          fill: { enabled: next.fill.enabled, color: next.fill.color, opacity: next.fill.opacity },
          stroke: { ...next.stroke },
          arrowStart: next.arrowStart,
          arrowEnd: next.arrowEnd,
        }),
      });
    const open = this.state.insertStyleSection;
    for (const { key, button, panel } of panels) {
      panel.id = `insert-style-${key}`;
      panel.hidden = open !== key;
      button.setAttribute("aria-controls", panel.id);
      button.setAttribute("aria-expanded", String(!panel.hidden));
      button.addEventListener("click", () => {
        const opening = panel.hidden;
        for (const other of bar.querySelectorAll('[aria-expanded="true"]')) {
          if (other === button) continue;
          other.setAttribute("aria-expanded", "false");
          bar.querySelector(`#${other.getAttribute("aria-controls")}`).hidden = true;
        }
        panel.hidden = !opening;
        button.setAttribute("aria-expanded", String(opening));
        this.state.insertStyleSection = opening ? key : null;
        this.positionInsertStyleBar();
      });
    }
    bar.addEventListener("keydown", (event) => {
      if (event.key !== "Escape") return;
      const button = bar.querySelector('[aria-expanded="true"]');
      if (!button) return;
      event.preventDefault();
      event.stopPropagation();
      button.click();
      button.focus();
    });
    bar.append(...items, ...panels.map(({ panel }) => panel));
    return bar;
  }

  positionInsertStyleBar() {
    const bar = this.root?.querySelector(":scope > .insert-style-bar");
    if (!bar || !this.root.isConnected) return;
    const trigger = this.root.querySelector(this.state.shapeTool === "icon"
      ? ".icon-picker > summary"
      : ".shape-picker > summary");
    if (!trigger) return;
    const root = this.root.getBoundingClientRect();
    const view = { left: 0, top: 0, right: root.width, bottom: root.height };
    const placement = placeFloating(
      { width: bar.offsetWidth, height: bar.offsetHeight },
      relativeBox(trigger.getBoundingClientRect(), root),
      view,
      { gap: 6, sides: ["below"] },
    );
    bar.style.visibility = placement ? "visible" : "hidden";
    if (!placement) return;
    bar.style.left = `${placement.x}px`;
    bar.style.top = `${placement.y}px`;
    const panel = bar.querySelector(".sheet-panel:not([hidden])");
    if (!panel) return;
    const button = bar.querySelector(`[aria-controls="${panel.id}"]`);
    placePanel(panel, button, root, {
      left: placement.x,
      top: placement.y,
      right: placement.x + bar.offsetWidth,
      bottom: placement.y + bar.offsetHeight,
    }, view, ["below"]);
  }

  syncRelativeAdjustment() {
    if (!this.root) return;
    this.scheduleObjectSheetPosition();
    this.root.classList.toggle(
      "is-adjusting-relative",
      this.interaction.isRelativeAdjustmentActive(),
    );
    const object = this.selectedObject();
    const page = this.state.snapshot?.layout.pages.find((candidate) =>
      candidate.id === object?.page_id
    );
    const layer = page && this.viewport?.querySelector(
      `.page-shell[data-page-id="${page.id}"] .interaction-layer`,
    );
    if (layer) this.interaction.refreshConstraints(layer, page, object.id);
    if (this.interaction.drag &&
        Number(this.root.querySelector(":scope > .object-sheet")
          ?.dataset.objectId) !== this.state.selectedObjectId) {
      this.syncObjectSheet();
    }
  }

  syncSelection(pageId) {
    if (!this.root?.isConnected || !this.viewport?.isConnected) return false;
    const renderedSelection = [
      ...this.viewport.querySelectorAll(
        ".interaction-layer .object-hit.is-selected",
      ),
    ];
    if (renderedSelection.length !== 0 && renderedSelection.every((selected) =>
      Number(selected.dataset.objectId) === this.state.selectedObjectId &&
      Number(selected.closest(".page-shell")?.dataset.pageId) === pageId
    )) {
      if (Number(this.root.querySelector(":scope > .object-sheet")?.dataset.objectId) !==
          this.state.selectedObjectId) {
        this.syncObjectSheet();
      }
      this.syncRelativeAdjustment();
      return true;
    }
    const pageIds = new Set([pageId]);
    for (const selected of renderedSelection) {
      const selectedPageId = Number(selected.closest(".page-shell")?.dataset.pageId);
      if (Number.isSafeInteger(selectedPageId)) pageIds.add(selectedPageId);
    }
    for (const selectedPageId of pageIds) {
      const page = this.state.snapshot?.layout.pages.find((candidate) =>
        candidate.id === selectedPageId
      );
      const shell = this.viewport.querySelector(
        `.page-shell[data-page-id="${selectedPageId}"]`,
      );
      const surface = shell?.querySelector(":scope > .page-surface");
      const entry = this.pageEntries.get(selectedPageId);
      if (entry && !entry.preview) this.mountPage(entry);
      const preview = surface?.querySelector(":scope > .preview");
      const interaction = surface?.querySelector(":scope > .interaction-layer");
      if (!page || !preview || !interaction) return false;
      interaction.replaceWith(this.interaction.renderLayer(page, preview));
    }
    this.syncObjectSheet();
    this.syncRelativeAdjustment();
    return true;
  }

  syncToast() {
    if (!this.root?.isConnected) return false;
    const current = this.root.querySelector(":scope > .toast");
    const next = this.state.toast;
    if (!next) {
      current?.remove();
      return true;
    }
    if (!current) {
      this.root.append(this.toast());
      return true;
    }
    current.className = `toast toast--${next.kind}`;
    current.setAttribute("role", next.kind === "error" ? "alert" : "status");
    current.textContent = next.message;
    return true;
  }

  syncPageChrome(shell, page) {
    const currentSource = shell.querySelector(":scope > .page-source-button");
    if (page.location?.path) {
      let source = currentSource;
      if (!source) {
        source = sourceButton(page, () => {
          const current = this.state.snapshot?.layout.pages.find((item) => item.id === page.id);
          if (current) this.actions.revealSource(current);
        });
        source.classList.add("page-source-button");
        const caption = shell.querySelector(":scope > .page-caption");
        shell.insertBefore(source, caption);
      }
      const title = `Open ${page.name || `Page ${page.index}`} in Editor`;
      if (source.title !== title) {
        source.title = title;
        source.setAttribute("aria-label", title);
      }
    } else {
      currentSource?.remove();
    }
    const caption = shell.querySelector(":scope > .page-caption");
    if (caption && caption.textContent !== page.name) caption.textContent = page.name;
  }

  toolbar() {
    const bar = element("div", "toolbar");
    const start = element("div", "toolbar-start");
    start.setAttribute("role", "group");
    start.setAttribute("aria-label", "Sidebar views");
    start.append(
      this.sidebarButton("pages", "Pages"),
      this.sidebarButton("outline", "Outline"),
    );
    const tools = element("div", "shape-tools");
    tools.setAttribute("role", "group");
    tools.setAttribute("aria-label", "Drawing tools");
    tools.append(
      this.pointerModeButton("select", "Select"),
      this.pointerModeButton("pan", "Pan view"),
      this.shapePicker(),
      this.iconPicker(),
    );
    const end = element("div", "toolbar-end");
    const status = element("div", "build-status");
    status.setAttribute("role", "status");
    status.setAttribute("aria-live", "polite");
    status.setAttribute("aria-atomic", "true");
    applyBuildStatus(
      status,
      this.state.buildStatus,
      this.state.buildDurationMs,
    );
    const nextTheme = this.state.theme === "dark" ? "light" : "dark";
    const theme = element("button", "toolbar-button theme-toggle");
    theme.type = "button";
    theme.title = `Use ${nextTheme} theme`;
    theme.setAttribute("aria-label", theme.title);
    theme.append(toolIcon(`theme-${nextTheme}`));
    theme.addEventListener("click", () => this.actions.toggleTheme());
    const restart = element("button", "toolbar-button restart-button");
    restart.type = "button";
    restart.title = "Restart language server";
    restart.setAttribute("aria-label", restart.title);
    restart.disabled = this.state.buildStatus === "restarting";
    restart.append(toolIcon("restart"));
    restart.addEventListener("click", () => this.actions.restart());
    end.append(this.zoomControls(), status, theme, restart);
    if (this.state.snapshot?.layout.pages.length > 0) {
      const present = element("button", "present-button");
      present.type = "button";
      present.title = "Start presentation from the beginning";
      present.setAttribute("aria-label", present.title);
      const label = element("span", "present-label");
      label.textContent = "Present";
      present.append(toolIcon("present"), label);
      present.addEventListener("click", () => this.actions.presentation.start());
      end.append(present);
    }
    bar.append(start, tools, end);
    return bar;
  }

  sidebarButton(view, label) {
    const active = this.state.sidebar === view;
    const button = element("button", `toolbar-button sidebar-toggle${active ? " is-active" : ""}`);
    button.type = "button";
    button.title = label;
    button.setAttribute("aria-label", label);
    button.setAttribute("aria-pressed", String(active));
    button.append(toolIcon(view));
    button.addEventListener("click", () => this.actions.toggleSidebar(view));
    return button;
  }

  zoomControls() {
    const controls = element("div", "zoom-controls");
    controls.setAttribute("role", "group");
    controls.setAttribute("aria-label", "Zoom controls");
    const selection = element("select", "zoom-select");
    selection.setAttribute("aria-label", "Zoom");
    const fit = element("option");
    fit.value = "fit";
    const actual = element("option");
    actual.value = "actual";
    actual.textContent = "100%";
    selection.append(fit, actual);
    selection.addEventListener("change", () => {
      if (selection.value === "fit") this.setZoom("fit");
      else if (selection.value === "actual") this.setZoom("manual", 1);
    });
    controls.append(selection);
    this.updateZoomControls(this.state.previewScale, controls);
    return controls;
  }

  handlePinch(event) {
    if (!event.ctrlKey || !this.state.snapshot) return;
    event.preventDefault();
    const viewport = event.currentTarget;
    const delta = normalizedWheelDelta(event, viewport.clientHeight);
    const current = normalizedScale(this.state.previewScale, 1);
    const next = clampScale(current * Math.exp(
      -delta * zoomPolicy.pinchSensitivity,
    ));
    if (Math.abs(next - current) < 0.0005) return;
    this.setZoom("manual", next, {
      clientX: event.clientX,
      clientY: event.clientY,
    });
  }

  setZoom(mode, scale = this.state.zoomScale, point = null) {
    const viewport = this.viewport;
    const anchor = viewport
      ? viewportAnchor(viewport, point?.clientX, point?.clientY)
      : null;
    this.state.zoomMode = mode === "manual" ? "manual" : "fit";
    if (this.state.zoomMode === "manual") {
      this.state.zoomScale = clampScale(normalizedScale(scale, 1));
    }
    this.updateScale();
    if (!viewport || !anchor) return;
    restoreViewportAnchor(viewport, anchor);
    requestAnimationFrame(() => {
      if (this.viewport === viewport) restoreViewportAnchor(viewport, anchor);
    });
  }

  updateZoomControls(scale, root = this.root) {
    const controls = root?.classList?.contains("zoom-controls")
      ? root
      : root?.querySelector?.(".zoom-controls");
    if (!controls) return;
    const current = normalizedScale(scale, 1);
    const selection = controls.querySelector(".zoom-select");
    const fit = selection?.querySelector('option[value="fit"]');
    const actual = selection?.querySelector('option[value="actual"]');
    if (!selection || !fit || !actual) return;
    const percentage = formatZoomPercentage(current);
    fit.textContent = `Fit ${percentage}`;
    const unavailable = !this.state.snapshot;
    selection.disabled = unavailable;
    selection.querySelector('option[value="manual"]')?.remove();
    if (this.state.zoomMode === "manual" && Math.abs(current - 1) >= 0.0005) {
      const manual = element("option");
      manual.value = "manual";
      manual.textContent = percentage;
      selection.insertBefore(manual, actual);
      selection.value = "manual";
    } else {
      selection.value = this.state.zoomMode === "manual" ? "actual" : "fit";
    }
  }

  pointerModeButton(mode, label) {
    const button = element("button", "shape-tool");
    button.type = "button";
    button.title = label;
    button.setAttribute("aria-label", label);
    const active = this.state.pointerMode === mode &&
      (mode === "pan" || this.state.shapeTool === "select");
    button.setAttribute("aria-pressed", String(active));
    button.classList.toggle("is-active", active);
    button.append(toolIcon(mode));
    button.addEventListener("click", () => this.setPointerMode(mode));
    return button;
  }

  setPointerMode(mode) {
    this.state.pointerMode = mode === "pan" ? "pan" : "select";
    this.state.shapeTool = "select";
    this.actions.render();
  }

  beginPan(event) {
    if (this.state.pointerMode !== "pan" || event.button !== 0 || this.pan) {
      return;
    }
    const viewport = event.currentTarget;
    event.preventDefault();
    event.stopPropagation();
    this.pan = {
      pointerId: event.pointerId,
      viewport,
      startX: event.clientX,
      startY: event.clientY,
      scrollLeft: viewport.scrollLeft,
      scrollTop: viewport.scrollTop,
    };
    viewport.classList.add("viewport--panning");
    viewport.setPointerCapture(event.pointerId);
    viewport.addEventListener("pointermove", this.updatePan);
    viewport.addEventListener("pointerup", this.finishPan);
    viewport.addEventListener("pointercancel", this.finishPan);
  }

  updatePan(event) {
    const pan = this.pan;
    if (!pan || event.pointerId !== pan.pointerId) return;
    event.preventDefault();
    pan.viewport.scrollLeft = pan.scrollLeft - (event.clientX - pan.startX);
    pan.viewport.scrollTop = pan.scrollTop - (event.clientY - pan.startY);
  }

  finishPan(event) {
    if (!this.pan || event.pointerId !== this.pan.pointerId) return;
    event.preventDefault();
    this.cleanupPan();
    this.actions.pointerOperationFinished?.();
  }

  cleanupPan() {
    const pan = this.pan;
    if (!pan) return;
    const viewport = pan.viewport;
    viewport.removeEventListener("pointermove", this.updatePan);
    viewport.removeEventListener("pointerup", this.finishPan);
    viewport.removeEventListener("pointercancel", this.finishPan);
    if (viewport.hasPointerCapture?.(pan.pointerId)) {
      viewport.releasePointerCapture(pan.pointerId);
    }
    viewport.classList.remove("viewport--panning");
    this.pan = null;
  }

  shapePicker() {
    const groups = [
      {
        label: "Lines",
        choices: [
          ["line", "Line"],
          ["elbow_line", "Elbow line"],
        ],
      },
      {
        label: "Basic shapes",
        choices: [
          ["rectangle", "Rectangle"],
          ["circle", "Circle"],
          ["arrow", "Block arrow"],
          ["speech_bubble", "Speech bubble"],
        ],
      },
    ];
    const choices = groups.flatMap((group) => group.choices);
    const active = choices.find(([tool]) => this.state.shapeTool === tool);
    const picker = element("details", "shape-picker");
    const summary = element("summary");
    summary.setAttribute("aria-label", active?.[1] || "Shapes");
    summary.setAttribute("aria-pressed", String(Boolean(active)));
    summary.title = active?.[1] || "Shapes";
    const icon = element("span", "shape-picker-summary-icon");
    icon.append(shapePreview(active?.[0] || "rectangle"));
    const label = element("span", "shape-picker-label");
    label.textContent = active?.[1] || "Shapes";
    const chevron = element("span", "shape-picker-chevron");
    chevron.textContent = "⌄";
    summary.append(icon, label, chevron);

    const panel = element("div", "shape-picker-panel");
    for (const group of groups) {
      const section = element("section", "shape-picker-section");
      const heading = element("strong");
      heading.textContent = group.label;
      const gallery = element("div", "shape-picker-gallery");
      for (const [tool, name] of group.choices) {
        const button = element(
          "button",
          `shape-choice shape-choice--${tool}${
            this.state.shapeTool === tool ? " is-active" : ""
          }`,
        );
        button.type = "button";
        button.disabled = !this.actions.shape.supportsInsertion(
          this.state.currentPageId,
        );
        button.setAttribute("aria-label", name);
        button.setAttribute("aria-pressed", String(this.state.shapeTool === tool));
        if (tool === "line") button.title = "Line (L)";
        button.append(shapePreview(tool));
        const caption = element("span");
        caption.textContent = name;
        button.append(caption);
        if (tool === "line") {
          const shortcut = element("kbd", "shape-choice-shortcut");
          shortcut.textContent = "L";
          shortcut.setAttribute("aria-hidden", "true");
          button.append(shortcut);
        }
        button.addEventListener("click", () => {
          picker.open = false;
          this.actions.shape.selectTool(tool);
        });
        gallery.append(button);
      }
      section.append(heading, gallery);
      panel.append(section);
    }
    picker.append(summary, panel);
    return picker;
  }

  iconPicker() {
    const draft = this.state.iconDraft;
    const picker = element("details", "icon-picker");
    picker.open = this.state.iconPickerOpen;
    const summary = element("summary");
    summary.setAttribute("aria-label", draft.name ? `Icons: ${draft.name}` : "Icons");
    summary.setAttribute("aria-pressed", String(this.state.shapeTool === "icon"));
    summary.title = draft.name ? `Icon: ${draft.name}` : "Icons";
    const icon = element("span", "shape-picker-summary-icon icon-picker-summary-icon");
    icon.style.color = draft.color;
    if (draft.svg) appendTrustedSvg(icon, draft.svg);
    else icon.append(element("span", "icon-picker-placeholder"));
    const label = element("span", "shape-picker-label");
    label.textContent = "Icons";
    const chevron = element("span", "shape-picker-chevron");
    chevron.textContent = "⌄";
    summary.append(icon, label, chevron);

    const panel = element("div", "icon-picker-panel");
    const search = element("input", "icon-picker-search");
    search.type = "search";
    search.value = this.state.iconQuery;
    search.maxLength = iconCatalogPolicy.queryMaxLength;
    search.placeholder = "Search icon names";
    search.setAttribute("aria-label", "Search icon names");
    search.addEventListener("input", () => this.actions.icon.setQuery(search.value));
    const tabs = element("div", "icon-style-tabs");
    tabs.setAttribute("role", "group");
    tabs.setAttribute("aria-label", "Icon style");
    for (const [style, name] of [
      ["all", "All"],
      ["solid", "Solid"],
      ["regular", "Regular"],
      ["brands", "Brands"],
    ]) {
      const button = element(
        "button",
        `icon-style-tab${this.state.iconStyle === style ? " is-active" : ""}`,
      );
      button.type = "button";
      button.textContent = name;
      button.setAttribute("aria-pressed", String(this.state.iconStyle === style));
      button.addEventListener("click", () => this.actions.icon.setStyle(style));
      tabs.append(button);
    }
    const category = element("select", "icon-category-select");
    category.setAttribute("aria-label", "Icon category");
    category.append(modeOption("all", "All categories", this.state.iconCategory));
    for (const item of this.state.iconCategories || []) {
      category.append(modeOption(item.id, item.label, this.state.iconCategory));
    }
    category.addEventListener("change", () => {
      this.actions.icon.setCategory(category.value);
    });
    const status = element("div", "icon-catalog-status");
    const catalog = this.state.iconCatalog;
    if (this.state.iconCatalogError) {
      const message = element("span", "icon-catalog-error");
      message.textContent = this.state.iconCatalogError;
      const retry = element("button", "icon-catalog-retry");
      retry.type = "button";
      retry.textContent = "Retry";
      retry.addEventListener("click", () => this.actions.icon.retryCatalog());
      status.append(message, retry);
    } else if (this.state.iconCatalogPending && !catalog) {
      status.textContent = "Loading icons…";
    } else if (catalog) {
      const message = element("span");
      message.textContent = catalog.total_matches === 0
        ? "No matching icons"
        : `${catalog.icons.length} of ${catalog.total_matches} icons${
          this.state.iconCatalogPending ? " · Loading…" : ""
        }`;
      status.append(message);
    } else {
      status.textContent = "Open the picker to load icons";
    }
    const gallery = element("div", "icon-picker-gallery");
    const galleryKey = `${this.state.iconQuery}\u0000${this.state.iconStyle}\u0000${
      this.state.iconCategory
    }`;
    if (this.iconGalleryKey !== galleryKey) {
      this.iconGalleryKey = galleryKey;
      this.iconGalleryScrollTop = 0;
    }
    gallery.addEventListener("scroll", () => {
      this.iconGalleryScrollTop = gallery.scrollTop;
      this.maybeLoadMoreIcons(gallery);
    });
    for (const entry of catalog?.icons || []) {
      const button = element(
        "button",
        `icon-choice${draft.source === entry.id ? " is-active" : ""}`,
      );
      button.type = "button";
      button.disabled = !this.state.snapshot ||
        !this.state.snapshot.page_editing?.some((target) =>
          target.page_id === this.state.currentPageId && target.insert_icons
        );
      button.title = entry.id;
      button.setAttribute("aria-label", `${entry.name}, ${entry.style}`);
      const preview = element("span", "icon-choice-preview");
      preview.style.color = draft.color;
      appendTrustedSvg(preview, entry.svg);
      const caption = element("span", "icon-choice-name");
      caption.textContent = entry.name;
      button.append(preview, caption);
      button.addEventListener("click", () => this.actions.icon.select(entry));
      gallery.append(button);
    }
    panel.append(search, tabs, category, status, gallery);
    picker.append(summary, panel);
    picker.addEventListener("toggle", () => {
      if (picker.open !== this.state.iconPickerOpen) {
        this.actions.icon.setPickerOpen(picker.open);
      }
    });
    return picker;
  }

  maybeLoadMoreIcons(gallery) {
    if (!this.state.iconPickerOpen || this.state.iconCatalogPending ||
        !this.state.iconCatalog?.has_more || !shouldLoadMoreIcons(gallery)) {
      return false;
    }
    return this.actions.icon.loadMore();
  }

  updateBuildStatus() {
    const status = this.root?.querySelector(".build-status");
    if (!status) return false;
    const restart = this.root.querySelector(".restart-button");
    if (restart) restart.disabled = this.state.buildStatus === "restarting";
    applyBuildStatus(
      status,
      this.state.buildStatus,
      this.state.buildDurationMs,
    );
    const empty = this.root.querySelector(".empty-state");
    if (empty) empty.textContent = emptyPreviewMessage(this.state.buildStatus);
    return true;
  }

  pageShell(page) {
    const shell = element("article", "page-shell");
    shell.dataset.pageId = String(page.id);
    shell.dataset.pageWidth = String(page.width);
    shell.dataset.pageHeight = String(page.height);
    shell.append(this.ruler("horizontal", page.width));
    shell.append(this.ruler("vertical", page.height));
    const surface = element("div", "page-surface");
    this.pageEntries.set(page.id, {
      page, shell, surface, snapshot: this.state.snapshot, preview: null,
    });
    shell.append(surface);
    const caption = element("div", "page-caption");
    caption.textContent = page.name;
    shell.append(caption);
    this.syncPageChrome(shell, page);
    return shell;
  }

  mountPage(entry) {
    if (entry.preview) return;
    const { page, surface } = entry;
    const preview = renderPage(this.state.snapshot, page.id);
    this.actions.translation.applyPreview(preview, page.id);
    this.actions.componentWidth.applyPreview(preview, page.id);
    this.actions.shape.applyPreview(preview, page.id);
    this.actions.componentDeletion.applyPreview(preview, page.id);
    surface.append(preview, this.interaction.renderLayer(page, preview));
    entry.preview = preview;
    if (preview.isConnected) this.actions.previewMounted?.(preview);
  }

  schedulePageWindow() {
    if (this.pageWindowFrame != null) return;
    this.pageWindowFrame = requestAnimationFrame(() => {
      this.pageWindowFrame = null;
      this.refreshPageWindow();
    });
  }

  refreshPageWindow() {
    if (!this.viewport?.isConnected || this.state.presentation.active) return;
    const bounds = this.viewport.getBoundingClientRect();
    const margin = this.viewport.clientHeight * 2;
    // Read geometry before mounting pages, which changes their DOM contents.
    const visibility = [...this.pageEntries.values()].map((entry) => {
      const rect = entry.shell.getBoundingClientRect();
      return { entry, visible: rect.bottom >= bounds.top - margin &&
        rect.top <= bounds.bottom + margin };
    });
    const interacting = this.isPointerOperationActive();
    for (const { entry, visible } of visibility) {
      if (visible) this.mountPage(entry);
      else if (entry.preview && !interacting) {
        releasePage(entry.snapshot, entry.page.id);
        entry.surface.replaceChildren();
        entry.preview = null;
      }
    }
    this.scheduleObjectSheetPosition();
  }

  ruler(axis, extent) {
    const node = element("div", `ruler ruler--${axis}`);
    node.setAttribute("aria-hidden", "true");
    for (let value = 0; value <= extent; value += rulerInterval) {
      const major = value % (rulerInterval * 2) === 0;
      const tick = element(
        "span",
        `ruler-tick${major ? " ruler-tick--major" : ""}`,
      );
      const percent = `${(value / extent) * 100}%`;
      if (axis === "horizontal") tick.style.left = percent;
      else tick.style.bottom = percent;
      if (value !== 0) {
        const label = element("small");
        label.textContent = String(value);
        tick.append(label);
      }
      node.append(tick);
    }
    return node;
  }

  updateScale() {
    const viewport = this.viewport;
    if (!viewport || !this.state.snapshot) return;
    const shells = [...viewport.querySelectorAll(".page-shell")];
    if (shells.length === 0) return;
    const widths = shells.map((shell) => Number(shell.dataset.pageWidth));
    const viewportMarginX = viewport.clientWidth * viewportMarginRatio;
    const viewportMarginY = viewport.clientHeight * viewportMarginRatio;
    viewport.style.setProperty("--viewport-margin-x", `${viewportMarginX}px`);
    viewport.style.setProperty("--viewport-margin-y", `${viewportMarginY}px`);
    const horizontalMargin = viewportMarginX * 2;
    const fitScale = (reservedRulerSpace) => {
      const availableWidth = Math.max(
        80,
        viewport.clientWidth - horizontalMargin - reservedRulerSpace,
      );
      return Math.min(1, availableWidth / Math.max(...widths));
    };
    const scaleWithRulers = fitScale(rulerSize);
    const automaticRulers = scaleWithRulers * rulerInterval >=
      minimumRulerTickSpacing;
    const automaticScale = automaticRulers ? scaleWithRulers : fitScale(0);
    const manual = this.state.zoomMode === "manual";
    const scale = manual
      ? clampScale(normalizedScale(this.state.zoomScale, 1))
      : automaticScale;
    const showRulers = manual
      ? scale * rulerInterval >= minimumRulerTickSpacing
      : automaticRulers;
    this.state.previewScale = scale;
    viewport.classList.toggle("viewport--rulers-hidden", !showRulers);
    for (const shell of shells) {
      const width = Number(shell.dataset.pageWidth);
      const height = Number(shell.dataset.pageHeight);
      shell.style.setProperty("--page-width", `${width * scale}px`);
      shell.style.setProperty("--page-height", `${height * scale}px`);
      shell.style.setProperty("--preview-scale", String(scale));
      const showCaption = width * scale >= minimumPageCaptionWidth &&
        height * scale >= minimumPageCaptionHeight;
      shell.querySelector(":scope > .page-caption").hidden = !showCaption;
      shell.style.setProperty("--page-gap-before",
        !showRulers && !showCaption ? "20px" : "52px");
    }
    this.updateZoomControls(scale);
    this.refreshPageWindow();
    this.scheduleObjectSheetPosition();
    return scale;
  }

  selectedObject() {
    return this.state.snapshot?.layout.objects.find(
      (object) => object.id === this.state.selectedObjectId,
    ) || null;
  }
}

function samePageGeometry(previous, current) {
  const before = previous?.layout?.pages;
  const after = current?.layout?.pages;
  if (!Array.isArray(before) || !Array.isArray(after) ||
      before.length !== after.length) return false;
  return before.every((page, index) => {
    const next = after[index];
    return page.id === next.id &&
      page.width === next.width &&
      page.height === next.height;
  });
}

function samePageEditingCapabilities(previous, current) {
  const before = previous?.page_editing || [];
  const after = current?.page_editing || [];
  if (before.length !== after.length) return false;
  return before.every((capability, index) => {
    const next = after[index];
    return capability.page_id === next.page_id &&
      capability.insert_shapes === next.insert_shapes &&
      capability.insert_icons === next.insert_icons;
  });
}

function sameEditingModel(previous, current) {
  return ["layout", "outline", "editing", "shape_editing"].every((key) =>
    JSON.stringify(previous[key]) === JSON.stringify(current[key])
  );
}

function translatedInteractionPages(previous, current, translatedNodeIds) {
  if (!(translatedNodeIds instanceof Set) || translatedNodeIds.size === 0) {
    return null;
  }
  const beforePages = new Map(
    (previous?.layout?.objects || []).map((object) => [object.id, object.page_id]),
  );
  const afterPages = new Map(
    (current?.layout?.objects || []).map((object) => [object.id, object.page_id]),
  );
  const pages = new Set();
  for (const nodeId of translatedNodeIds) {
    const before = beforePages.get(nodeId);
    const after = afterPages.get(nodeId);
    if (before == null && after == null) return null;
    if (before != null) pages.add(before);
    if (after != null) pages.add(after);
  }
  return pages;
}

function normalizedScale(value, fallback) {
  return Number.isFinite(value) && value > 0 ? value : fallback;
}

function clampScale(value) {
  return Math.min(
    zoomPolicy.maximumScale,
    Math.max(zoomPolicy.minimumScale, value),
  );
}

function formatZoomPercentage(scale) {
  return `${Math.round(scale * 100)}%`;
}

function normalizedWheelDelta(event, viewportHeight) {
  if (event.deltaMode === wheelDeltaModeLine) {
    return event.deltaY * zoomPolicy.wheelLinePixels;
  }
  if (event.deltaMode === wheelDeltaModePage) {
    return event.deltaY * viewportHeight;
  }
  return event.deltaY;
}

function viewportAnchor(viewport, clientX, clientY) {
  const rect = viewport.getBoundingClientRect();
  const viewportX = Number.isFinite(clientX)
    ? Math.min(viewport.clientWidth, Math.max(0, clientX - rect.left))
    : viewport.clientWidth / 2;
  const viewportY = Number.isFinite(clientY)
    ? Math.min(viewport.clientHeight, Math.max(0, clientY - rect.top))
    : viewport.clientHeight / 2;
  return {
    x: (viewport.scrollLeft + viewportX) /
      Math.max(viewport.scrollWidth, 1),
    y: (viewport.scrollTop + viewportY) /
      Math.max(viewport.scrollHeight, 1),
    viewportX,
    viewportY,
  };
}

function restoreViewportAnchor(viewport, anchor) {
  const maximumLeft = Math.max(0, viewport.scrollWidth - viewport.clientWidth);
  const maximumTop = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
  viewport.scrollLeft = Math.min(
    maximumLeft,
    Math.max(0, anchor.x * viewport.scrollWidth - anchor.viewportX),
  );
  viewport.scrollTop = Math.min(
    maximumTop,
    Math.max(0, anchor.y * viewport.scrollHeight - anchor.viewportY),
  );
}

function applyBuildStatus(node, status, durationMs) {
  const presentation = buildStatusPresentation[status] ||
    buildStatusPresentation.starting;
  node.className = `build-status build-status--${status}`;
  node.title = presentation.label;
  const icon = element("span", "build-status-icon");
  icon.setAttribute("aria-hidden", "true");
  icon.textContent = presentation.icon;
  const label = element("span", "build-status-label");
  label.textContent = presentation.label;
  const duration = formatBuildDuration(durationMs);
  if (duration == null) {
    node.replaceChildren(icon, label);
    return;
  }
  const timing = element("span", "build-status-duration");
  timing.textContent = duration;
  timing.title = `Build time: ${duration}`;
  node.replaceChildren(icon, label, timing);
}

export function formatBuildDuration(durationMs) {
  if (!Number.isFinite(durationMs) || durationMs < 0) return null;
  if (durationMs < 1) return "<1 ms";
  if (durationMs < 999.5) return `${Math.round(durationMs)} ms`;
  return `${Number((durationMs / 1000).toFixed(1))} s`;
}

export function emptyPreviewMessage(status) {
  switch (status) {
  case "starting": return "Starting WYSIWYG preview…";
  case "restarting": return "Restarting WYSIWYG preview…";
  case "building": return "Building WYSIWYG preview…";
  case "manual":
    return "Run “ss: Build WYSIWYG Preview” to build the preview.";
  case "unavailable": return "Language server unavailable.";
  case "failed": return "No preview is available.";
  default: return "No preview is available.";
  }
}

function modeOption(value, label, current) {
  const option = element("option");
  option.value = value;
  option.textContent = label;
  option.selected = value === current;
  return option;
}

function relativeBox(rect, root) {
  return {
    left: rect.left - root.left,
    top: rect.top - root.top,
    right: rect.right - root.left,
    bottom: rect.bottom - root.top,
  };
}

// Constraint offsets drawn on a page; floating controls keep clear of them.
function guideLabelBoxes(surface, root) {
  return [...surface.querySelectorAll(".constraint-offset")]
    .map((label) => relativeBox(label.getBoundingClientRect(), root))
    .filter((box) => box.right > box.left && box.bottom > box.top);
}

// A panel opens beside the bar, aligned with the button that opened it.
function placePanel(panel, button, root, barBox, view, sides) {
  const buttonBox = relativeBox(button.getBoundingClientRect(), root);
  const placement = placeFloating(
    { width: panel.offsetWidth, height: panel.offsetHeight },
    { left: buttonBox.left, right: buttonBox.right, top: barBox.top, bottom: barBox.bottom },
    view,
    { gap: 6, sides, aligns: ["start", "center", "end"] },
  );
  if (!placement) return;
  panel.style.left = `${placement.x - barBox.left}px`;
  panel.style.top = `${placement.y - barBox.top}px`;
}

function shapePreview(tool) {
  const preview = element("span", `shape-choice-preview shape-choice-preview--${tool}`);
  preview.setAttribute("aria-hidden", "true");
  return preview;
}

function appendTrustedSvg(target, source) {
  const template = document.createElement("template");
  template.innerHTML = source;
  target.append(template.content.cloneNode(true));
}
