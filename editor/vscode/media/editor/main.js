import { element } from "./dom.js";
import { alignTextBaselines } from "../../out/render/text.js";
import {
  buildFailureMessage,
  reconciliationFailureMessage,
} from "./diagnostics.js";
import { ComponentDeletionController } from "./component-deletion.js";
import { ComponentWidthController } from "./component-width.js";
import {
  applyDisplayTranslationPatch,
  composeDisplayTranslations,
  disposePages,
  previewPage,
  renderPage,
} from "./document.js";
import { defaultIconDraft, IconController } from "./icon-insertion.js";
import { ImageController } from "./image-insertion.js";
import { EditorNavigation } from "./navigation.js";
import { ObjectLockController } from "./object-locks.js";
import { problemsByNode } from "./problems.js";
import { disposePdfItems, disposePdfRuntime, refreshPdfItems, renderPdfItems } from "./pdf.js";
import { PresentationController, createPresentationState } from "../../out/render/presentation.js";
import {
  reconcileSidebarSnapshot,
  renderSidebar,
  syncSidebarLocks,
} from "./sidebar.js";
import { defaultShapeStyle, ShapeController } from "./shape-insertion.js";
import { PageOperationsController } from "./page-operations.js";
import { TranslationController } from "./translation.js";
import { WorkspaceView } from "./workspace.js";

const vscode = acquireVsCodeApi();
const narrowWebviewWidth = 600;
let persistedState = vscode.getState() || {};
const state = {
  snapshot: null,
  documentVersion: undefined,
  revision: -1,
  buildRevision: -1,
  buildStatus: "starting",
  buildDurationMs: null,
  // A narrow webview starts with the page list folded behind its toggle.
  sidebar: window.innerWidth < narrowWebviewWidth ? null : "pages",
  zoomMode: "fit",
  zoomScale: 1,
  previewScale: 1,
  currentPageId: null,
  selectedObjectId: null,
  objectSheetSections: {},
  pointerMode: "select",
  shapeTool: "select",
  shapeStyle: structuredClone(defaultShapeStyle),
  insertStyleSection: null,
  /** Whether ss.toml asks for layout problem markers. */
  showProblems: false,
  /** Layout problems of the snapshot's placements, by node id; empty unless shown. */
  problems: new Map(),
  iconPickerOpen: false,
  iconQuery: "",
  iconStyle: "all",
  iconCategory: "all",
  iconCategories: [],
  iconCatalog: null,
  iconCatalogPending: false,
  iconCatalogError: null,
  iconDraft: structuredClone(defaultIconDraft),
  presentation: createPresentationState(),
  theme: persistedState.theme === "light" || persistedState.theme === "dark"
    ? persistedState.theme
    : initialTheme(),
  toast: null,
};
const app = document.getElementById("app");
document.documentElement.dataset.theme = state.theme;
let toastTimer = null;
let renderGeneration = 0;
let textAlignmentFailed = false;
let renderDeferred = false;
let deferredSnapshot = null;
const sidebarScrollPositions = new Map();
const successToastDuration = 2500;
const errorToastDuration = 5000;

const translation = new TranslationController(state, {
  post: (message) => vscode.postMessage(message),
  render,
});
const componentWidth = new ComponentWidthController(state, {
  post: (message) => vscode.postMessage(message),
  render,
});
const componentDeletion = new ComponentDeletionController(state, {
  post: (message) => vscode.postMessage(message),
  render,
  cancelEdits: (target) => {
    translation.cancelNode(target.node_id);
    componentWidth.cancelTarget(target);
    shape.cancelTarget(target);
  },
});
const pageOperations = new PageOperationsController(state, {
  post: (message) => vscode.postMessage(message),
  render,
});
const shape = new ShapeController(state, {
  post: (message) => vscode.postMessage(message),
  render,
  selectObject,
});
const icon = new IconController(state, {
  post: (message) => vscode.postMessage(message),
  reportError: showError,
  render,
  selectObject,
});
const image = new ImageController(state, {
  post: (message) => vscode.postMessage(message),
  reportError: showError,
  render,
  selectObject,
});
const objectLocks = new ObjectLockController(state, {
  persist: (value) => persistWebviewState({ objectLocks: value }),
  changed: (nodeId) => {
    if (!workspace.syncObjectLocks(nodeId)) render();
    syncSidebarLocks(app, state, objectLocks);
  },
}, persistedState.objectLocks);
const presentation = new PresentationController(state.presentation, {
  render,
  getPages: () => state.snapshot?.layout.pages || [],
  renderPage: (id) => renderPage(state.snapshot, id),
  previewPage: (id) => previewPage(state.snapshot, id),
  renderPreview: (root) => ({
    ready: renderPdfItems(root, { textLayer: false, annotationLayer: false }),
    refresh: () => refreshPdfItems(root),
    dispose: () => disposePdfItems(root),
  }),
});
const actions = {
  restart: () => vscode.postMessage({ type: "restart" }),
  render,
  revealSource,
  selectObject,
  clearSelection,
  selectPage,
  navigatePage,
  translation,
  componentWidth,
  componentDeletion,
  pages: pageOperations,
  shape,
  icon,
  image,
  objectLocks,
  presentation,
  pointerOperationFinished: () => {
    flushDeferredSnapshots();
    workspace.schedulePageWindow();
    workspace.scheduleObjectSheetPosition();
  },
  toggleSidebar,
  toggleTheme,
  reportError: (message) => showError(message),
  previewMounted: (preview) => {
    void alignTextBaselines(preview).catch(() => {});
  },
};
const navigation = new EditorNavigation(state);
const workspace = new WorkspaceView(state, actions);
const resizeObserver = new ResizeObserver(() => workspace.updateScale());

app.addEventListener("ss-pdf-error", (event) => {
  vscode.postMessage({
    type: "pdfPreviewError",
    snapshotId: state.snapshot?.snapshot_id,
    message: event.detail?.message || "PDF preview rendering failed.",
    diagnostics: event.detail?.diagnostics,
  });
  // Replacing the viewport would retry a failed PDF and repeat this event.
  state.toast = {
    kind: "error",
    message: event.detail?.message || "PDF preview rendering failed.",
  };
  syncToast();
  scheduleToastClear(errorToastDuration);
});

// Pasting an image saves it into the project (the host asks where) and places
// it on the current page. Text fields such as the icon search keep normal paste.
document.addEventListener("paste", (event) => {
  if (isEditableTarget(event.target) || state.presentation.active) return;
  const file = ImageController.imageFile(event.clipboardData);
  if (!file) return;
  event.preventDefault();
  image.paste(file).then((outcome) => {
    if (outcome.status === "failed") showError(outcome.message);
  }, (error) => showError(`The pasted image could not be read: ${String(error)}`));
});

// Undo and redo act on the source edits this editor applied. Text fields keep
// their own undo.
document.addEventListener("keydown", (event) => {
  const direction = historyDirection(event);
  if (!direction || isEditableTarget(event.target) || state.presentation.active ||
      workspace.isPointerOperationActive()) return;
  event.preventDefault();
  vscode.postMessage({ type: direction });
});

/** @param {KeyboardEvent} event */
function historyDirection(event) {
  const command = event.metaKey || event.ctrlKey;
  if (!command || event.altKey) return null;
  const key = event.key.toLowerCase();
  if (key === "z") return event.shiftKey ? "redo" : "undo";
  if (key === "y" && event.ctrlKey && !event.metaKey && !event.shiftKey) return "redo";
  return null;
}

function isEditableTarget(target) {
  return target instanceof HTMLElement &&
    (target.isContentEditable || target.closest("input, textarea, select") != null);
}

window.addEventListener("message", (event) => {
  const message = event.data || {};
  if (message.type === "serverRestarting") {
    if (!Number.isSafeInteger(message.revision) || message.revision < state.buildRevision) return;
    navigation.pendingPageReveal = null;
    workspace.resetInteractions();
    deferredSnapshot = null;
    translation.cancel();
    componentWidth.cancel();
    componentDeletion.cancel();
    pageOperations.cancel();
    shape.reset();
    icon.reset();
    image.reset();
    if (state.snapshot) disposePages(state.snapshot);
    disposePdfItems(app);
    state.snapshot = null;
    state.problems = new Map();
    state.documentVersion = undefined;
    state.revision = message.revision;
    setBuildStatus("restarting", message.revision);
    clearToast();
    if (state.presentation.active) presentation.exit();
    else render();
  } else if (message.type === "settings") {
    state.showProblems = message.showProblems === true;
    state.problems = state.showProblems && state.snapshot ? problemsByNode(state.snapshot) : new Map();
    render();
  } else if (message.type === "snapshot") {
    if (workspace.isPointerOperationActive()) deferSnapshot(message);
    else acceptSnapshot(message);
    reportSnapshotResources(message.snapshot?.snapshot_id);
  } else if (message.type === "buildStatus") {
    acceptBuildStatus(message);
  } else if (message.type === "error") {
    if (!Number.isSafeInteger(message.revision) ||
        message.revision <= state.revision ||
        message.revision < state.buildRevision) return;
    state.revision = message.revision;
    setBuildStatus("failed", message.revision, message.buildDurationMs);
    showPersistentError(message.message || "WYSIWYG preview update failed.");
  } else if (message.type === "historyResult") {
    if (message.status === "empty") {
      showNotice(message.direction === "undo"
        ? "Nothing to undo from the canvas."
        : "Nothing to redo from the canvas.");
    } else if (message.status === "diverged") {
      showError(`The source changed outside the canvas. ${
        message.direction === "undo" ? "Undo" : "Redo"
      } in the source editor.`);
    } else if (message.status === "failed") {
      showError(`VS Code rejected the ${message.direction}.`);
    }
  } else if (message.type === "editResult") {
    const editOutcome = acceptEditResult(translation, message);
    if (editOutcome?.status === "applied") {
      showSuccess("Constraint applied to source.");
    } else if (editOutcome?.status === "failed") {
      showError(editFailureMessage(editOutcome.message));
    }
  } else if (message.type === "shapeEditResult") {
    const editOutcome = acceptEditResult(shape, message);
    if (editOutcome?.status === "failed") {
      showError(editFailureMessage(editOutcome.message));
    }
  } else if (message.type === "componentDeleteResult") {
    const editOutcome = acceptEditResult(componentDeletion, message);
    if (editOutcome?.status === "failed") {
      showError(editFailureMessage(editOutcome.message));
    }
  } else if (message.type === "pageEditResult") {
    const editOutcome = acceptEditResult(pageOperations, message);
    if (editOutcome?.status === "failed") {
      showError(editFailureMessage(editOutcome.message));
    }
  } else if (message.type === "componentWidthEditResult") {
    const editOutcome = acceptEditResult(componentWidth, message);
    if (editOutcome?.status === "failed") {
      showError(editFailureMessage(editOutcome.message));
    }
  } else if (message.type === "iconCatalog" ||
      message.type === "iconCatalogError") {
    const outcome = icon.acceptCatalog(message);
    if (outcome?.status === "failed") showError(outcome.message);
  } else if (message.type === "iconEditResult") {
    const outcome = acceptEditResult(icon, message);
    if (outcome?.status === "failed") showError(editFailureMessage(outcome.message));
  } else if (message.type === "imagePasteResult") {
    const outcome = image.acceptPasteResult(message);
    if (outcome?.status === "failed") showError(outcome.message);
  } else if (message.type === "imageEditResult") {
    const outcome = acceptEditResult(image, message);
    if (outcome?.status === "failed") showError(editFailureMessage(outcome.message));
  } else if (message.type === "startPresentation") {
    presentation.start();
  } else if (message.type === "revealPage") {
    navigation.requestPageReveal(message);
    if (!workspace.isPointerOperationActive()) revealRequestedPage();
  }
});

function acceptSnapshot(message) {
  if (!Number.isSafeInteger(message.revision) ||
      message.revision <= state.revision ||
      message.revision < state.buildRevision || !message.snapshot) return;
  const materialized = materializeSnapshotDisplay(message.snapshot);
  if (!materialized) {
    vscode.postMessage({ type: "refreshFull" });
    return;
  }
  const { snapshot, translatedNodeIds } = materialized;
  const previousSnapshot = state.snapshot;
  if (state.toast?.kind === "error") clearToast();
  const preservesDisplay = previousSnapshot?.display === snapshot.display;
  if (!preservesDisplay) textAlignmentFailed = false;
  if (previousSnapshot && !preservesDisplay) disposePages(previousSnapshot);
  if (!preservesDisplay) disposePdfItems(app);
  state.revision = message.revision;
  state.snapshot = snapshot;
  state.problems = state.showProblems ? problemsByNode(snapshot) : new Map();
  state.documentVersion = message.documentVersion;
  const pendingEditsBeforeReconciliation = hasPendingEdits();
  const editOutcome = translation.reconcile(
    snapshot,
    message.documentVersion,
  );
  const widthOutcome = componentWidth.reconcile(
    snapshot,
    message.documentVersion,
  );
  const buildFailure = buildFailureMessage(snapshot);
  setBuildStatus(
    buildFailure ? "failed" : "complete",
    message.revision,
    message.buildDurationMs,
  );
  let toastDuration = null;
  if (buildFailure) {
    state.toast = { kind: "error", message: buildFailure };
  }
  let renderStyle = document.getElementById("ss-render-style");
  if (!renderStyle) {
    renderStyle = document.createElement("style");
    renderStyle.id = "ss-render-style";
    document.head.append(renderStyle);
  }
  if (renderStyle.textContent !== state.snapshot.display.css) {
    renderStyle.textContent = state.snapshot.display.css;
  }
  navigation.reconcile(state.snapshot, previousSnapshot);
  objectLocks.reconcile(state.snapshot);
  const shapeOutcome = shape.reconcile(state.snapshot, message.documentVersion);
  const iconOutcome = icon.reconcile(state.snapshot, message.documentVersion);
  const imageOutcome = image.reconcile(state.snapshot, message.documentVersion);
  const deletionOutcome = componentDeletion.reconcile(
    state.snapshot,
    message.documentVersion,
  );
  const pageOutcome = pageOperations.reconcile(state.snapshot, message.documentVersion);
  const reconciliationFailure = reconciliationFailureMessage([
    editOutcome,
    widthOutcome,
    shapeOutcome,
    iconOutcome,
    imageOutcome,
    deletionOutcome,
  ]);
  if (!buildFailure && reconciliationFailure) {
    state.toast = { kind: "error", message: reconciliationFailure };
    toastDuration = errorToastDuration;
  } else if (!buildFailure && shapeOutcome?.status === "applied") {
    state.toast = {
      kind: "success",
      message: shapeOutcome.operation === "insert"
        ? "Shape inserted into source."
        : shapeOutcome.operation === "geometry"
        ? "Line geometry applied to source."
        : shapeOutcome.operation === "resize"
        ? "Shape size applied to source."
        : "Shape style applied to source.",
    };
    toastDuration = successToastDuration;
  } else if (!buildFailure && widthOutcome?.status === "applied") {
    state.toast = { kind: "success", message: "Placement width applied to source." };
    toastDuration = successToastDuration;
  } else if (!buildFailure && iconOutcome?.status === "applied") {
    state.toast = { kind: "success", message: "Icon inserted into source." };
    toastDuration = successToastDuration;
  } else if (!buildFailure && imageOutcome?.status === "applied") {
    state.toast = { kind: "success", message: "Image inserted into source." };
    toastDuration = successToastDuration;
  } else if (!buildFailure && deletionOutcome?.status === "applied") {
    state.toast = { kind: "success", message: "Placement deleted from source." };
    toastDuration = successToastDuration;
  } else if (!buildFailure && pageOutcome?.status === "applied") {
    state.toast = { kind: "success", message: pageMessages[pageOutcome.operation] };
    toastDuration = successToastDuration;
  }
  const retained = preservesDisplay &&
    reconcileSidebarSnapshot(app, state, previousSnapshot) &&
    workspace.reconcileRetainedSnapshot(
      previousSnapshot,
      translatedNodeIds,
      pendingEditsBeforeReconciliation || hasPendingEdits(),
    );
  if (!retained) render();
  revealRequestedPage();
  if (pageOutcome?.revealPageId != null) navigatePage(pageOutcome.revealPageId);
  if (toastDuration != null) scheduleToastClear(toastDuration);
}

const pageMessages = Object.freeze({
  add: "Page added to source.",
  duplicate: "Page duplicated in source.",
  delete: "Page deleted from source.",
  move: "Page moved in source.",
});

function hasPendingEdits() {
  return pendingEditCount() > 0;
}

function pendingEditCount() {
  return translation.pending.size + componentWidth.pending.size +
    componentDeletion.pending.size + pageOperations.pending.size +
    Number(shape.isBusy()) + Number(icon.isBusy()) +
    Number(image.isBusy());
}

function acceptEditResult(controller, message) {
  const countBefore = pendingEditCount();
  const outcome = controller.acceptResult(message);
  // A snapshot can arrive before the acknowledgement for the source edit.
  // Reconcile it again now that the applied document version is known.
  const reconciled = state.snapshot
    ? controller.reconcile(state.snapshot, state.documentVersion)
    : null;
  if (!state.presentation.active &&
      (reconciled || countBefore !== pendingEditCount())) {
    if (workspace.isPointerOperationActive() ||
        !workspace.reconcileRetainedSnapshot(state.snapshot, null, true)) render();
  }
  return reconciled?.status === "failed" ? reconciled : outcome || reconciled;
}

function deferSnapshot(message) {
  if (!Number.isSafeInteger(message.revision) || !message.snapshot ||
      message.revision <= state.revision ||
      message.revision < state.buildRevision ||
      message.revision <= (deferredSnapshot?.revision ?? -1)) return;
  deferredSnapshot = composeDeferredSnapshot(deferredSnapshot, message);
}

function flushDeferredSnapshots() {
  const snapshot = deferredSnapshot;
  deferredSnapshot = null;
  if (snapshot) acceptSnapshot(snapshot);
  if (renderDeferred) render();
  revealRequestedPage();
  if (snapshot) reportSnapshotResources(snapshot.snapshot?.snapshot_id);
}

function reportSnapshotResources(observedSnapshotId) {
  if (typeof observedSnapshotId !== "string") return;
  vscode.postMessage({
    type: "snapshotResources",
    observedSnapshotId,
    retainedSnapshotIds: [...new Set([
      state.snapshot?.snapshot_id,
      deferredSnapshot?.snapshot?.snapshot_id,
    ].filter((id) => typeof id === "string"))],
  });
}

function editFailureMessage(fallback) {
  return buildFailureMessage(state.snapshot) ||
    (state.buildStatus === "failed" && state.toast?.kind === "error" ? state.toast.message : null) || fallback ||
    "The source edit could not be applied.";
}

function materializeSnapshotDisplay(snapshot) {
  if (snapshot.display?.kind !== "translation_patch") {
    return { snapshot, translatedNodeIds: null };
  }
  if (
    !state.snapshot ||
    state.snapshot.snapshot_id !== snapshot.display.base_snapshot_id ||
    state.snapshot.display?.schema !== 2
  ) return null;

  const translatedNodeIds = applyDisplayTranslationPatch(
    state.snapshot.display,
    snapshot.display.translations || [],
  );
  return {
    snapshot: {
      ...snapshot,
      display: state.snapshot.display,
    },
    translatedNodeIds,
  };
}

function composeDeferredSnapshot(previous, message) {
  const patch = message.snapshot.display;
  if (patch?.kind !== "translation_patch") return message;
  const base = previous?.snapshot;
  if (!base || patch.base_snapshot_id !== base.snapshot_id) return message;

  let display;
  if (base.display?.kind === "translation_patch") {
    display = {
      ...patch,
      base_snapshot_id: base.display.base_snapshot_id,
      translations: composeDisplayTranslations(
        base.display.translations,
        patch.translations,
      ),
    };
  } else if (base.display?.schema === 2) {
    display = {
      ...base.display,
      translations: composeDisplayTranslations(
        base.display.translations,
        patch.translations,
      ),
    };
  } else {
    return message;
  }
  return {
    ...message,
    snapshot: {
      ...message.snapshot,
      display,
    },
  };
}

function acceptBuildStatus(message) {
  if (!setBuildStatus(message.status, message.revision)) return;
  const clearedError = (
    message.status === "starting" ||
    message.status === "building" ||
    message.status === "manual"
  ) &&
    state.toast?.kind === "error";
  if (clearedError) clearToast();
  workspace.updateBuildStatus();
  syncToast();
}

function setBuildStatus(status, revision, durationMs = null) {
  if (!buildStatuses.has(status) || !Number.isSafeInteger(revision) ||
      revision < state.buildRevision) return false;
  if (revision === state.buildRevision &&
      terminalBuildStatuses.has(state.buildStatus)) return false;
  if (revision === state.buildRevision && status === state.buildStatus) {
    return false;
  }
  state.buildRevision = revision;
  state.buildStatus = status;
  state.buildDurationMs = validBuildDuration(durationMs) ? durationMs : null;
  return true;
}

function validBuildDuration(value) {
  return Number.isFinite(value) && value >= 0;
}

function showNotice(message) {
  if (state.buildStatus === "failed") return;
  state.toast = { kind: "notice", message };
  syncToast();
  scheduleToastClear(successToastDuration);
}

function showSuccess(message) {
  if (state.buildStatus === "failed") return;
  state.toast = { kind: "success", message };
  syncToast();
  scheduleToastClear(successToastDuration);
}

function showError(message) {
  if (state.buildStatus === "failed") {
    showPersistentError(message);
    return;
  }
  state.toast = { kind: "error", message };
  syncToast();
  scheduleToastClear(errorToastDuration);
}

function showPersistentError(message) {
  if (toastTimer != null) clearTimeout(toastTimer);
  toastTimer = null;
  state.toast = { kind: "error", message };
  workspace.updateBuildStatus();
  syncToast();
}

function clearToast() {
  if (toastTimer != null) clearTimeout(toastTimer);
  toastTimer = null;
  state.toast = null;
}

function scheduleToastClear(duration) {
  if (toastTimer != null) clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    toastTimer = null;
    state.toast = null;
    syncToast();
  }, duration);
}

function syncToast() {
  if (workspace.syncToast()) return;
  const current = app.querySelector(":scope > .toast");
  const next = workspace.toast();
  if (current) {
    if (next) current.replaceWith(next);
    else current.remove();
  } else if (next) {
    app.append(next);
  }
}

function render() {
  if (!state.presentation.active && workspace.isPointerOperationActive()) {
    renderDeferred = true;
    return;
  }
  renderDeferred = false;
  const generation = ++renderGeneration;
  navigation.rememberViewport(workspace.viewport);
  rememberSidebarScroll();
  resizeObserver.disconnect();
  app.replaceChildren();
  delete app.dataset.ssTextAligned;
  if (state.presentation.active) {
    app.append(presentation.render());
    void alignTextBaselines(app).then(() => {
      if (generation !== renderGeneration) return;
      app.dataset.ssTextAligned = "true";
    }).catch(() => {});
    return;
  }
  const shell = element("div", "editor-shell");
  shell.append(workspace.render(state.sidebar ? renderSidebar(state, actions) : null));
  app.append(shell);
  navigation.restoreViewport(workspace.viewport);
  workspace.updateScale();
  void alignTextBaselines(app).then(() => {
    if (generation !== renderGeneration) return;
    app.dataset.ssTextAligned = "true";
  }).catch((error) => {
    if (generation !== renderGeneration || textAlignmentFailed) return;
    textAlignmentFailed = true;
    showError(error instanceof Error ? error.message : String(error));
  });
  navigation.restoreViewport(workspace.viewport);
  restoreSidebarScroll();
  if (workspace.viewport) resizeObserver.observe(workspace.viewport);
  requestAnimationFrame(() => {
    workspace.updateScale();
    navigation.restoreViewport(workspace.viewport);
    restoreSidebarScroll();
  });
}

function rememberSidebarScroll() {
  const sidebar = app.querySelector(".sidebar[data-sidebar-view]");
  const view = sidebar?.dataset.sidebarView;
  if (!view) return;
  sidebarScrollPositions.set(view, sidebar.scrollTop);
}

function restoreSidebarScroll() {
  const sidebar = app.querySelector(".sidebar[data-sidebar-view]");
  const view = sidebar?.dataset.sidebarView;
  const scrollTop = view ? sidebarScrollPositions.get(view) : null;
  if (scrollTop != null) sidebar.scrollTop = scrollTop;
}

function toggleSidebar(view) {
  state.sidebar = state.sidebar === view ? null : view;
  render();
}

function toggleTheme() {
  state.theme = state.theme === "dark" ? "light" : "dark";
  document.documentElement.dataset.theme = state.theme;
  persistWebviewState({ theme: state.theme });
  render();
}

function persistWebviewState(update) {
  persistedState = { ...persistedState, ...update };
  vscode.setState(persistedState);
}

function selectPage(pageId) {
  if (!navigation.selectPage(pageId)) return;
  render();
  requestAnimationFrame(() => {
    app.querySelector(`.page-shell[data-page-id="${pageId}"]`)
      ?.scrollIntoView({ block: "center", inline: "nearest" });
  });
}

function navigatePage(pageId) {
  if (!navigation.selectPage(pageId)) return;
  state.selectedObjectId = null;
  render();
  requestAnimationFrame(() => {
    app.querySelector(`.page-shell[data-page-id="${pageId}"]`)
      ?.scrollIntoView({ block: "center", inline: "nearest" });
  });
}

function revealRequestedPage() {
  const pageId = navigation.takePageReveal();
  if (pageId == null) return;
  if (state.presentation.active) {
    presentation.goToIndex(state.snapshot.layout.pages.findIndex((page) => page.id === pageId));
  } else {
    navigatePage(pageId);
  }
}

function clearSelection() {
  if (state.selectedObjectId == null) return;
  state.selectedObjectId = null;
  if (!reconcileSidebarSnapshot(app, state, state.snapshot) ||
      !workspace.syncSelection(state.currentPageId)) {
    render();
  }
}

function selectObject(objectId, pageId, rerender = true) {
  if (objectLocks.isLocked(objectId)) return;
  const selectionChanged =
    state.selectedObjectId !== objectId || state.currentPageId !== pageId;
  const result = navigation.selectObject(objectId, pageId);
  if (!result.selected) return;
  if (
    rerender &&
    (!reconcileSidebarSnapshot(app, state, state.snapshot) ||
      !workspace.syncSelection(pageId))
  ) {
    render();
  }
  if (
    rerender &&
    selectionChanged &&
    result.pageChanged
  ) {
    requestAnimationFrame(() => {
      app.querySelector(`.page-shell[data-page-id="${pageId}"]`)
        ?.scrollIntoView({ behavior: "smooth", block: "center" });
    });
  }
}

function revealSource(object) {
  if (!object.location?.path) return;
  vscode.postMessage({
    type: "revealSource",
    path: object.location.path,
    start: object.location.start,
    end: object.location.end,
  });
}

function initialTheme() {
  return document.body.classList.contains("vscode-light") ||
      document.body.classList.contains("vscode-high-contrast-light")
    ? "light"
    : "dark";
}

const buildStatuses = new Set([
  "restarting",
  "starting",
  "building",
  "complete",
  "manual",
  "failed",
  "unavailable",
]);
const terminalBuildStatuses = new Set([
  "complete",
  "manual",
  "failed",
  "unavailable",
]);

render();
vscode.postMessage({ type: "ready" });
window.addEventListener("beforeunload", () => {
  if (state.snapshot) disposePages(state.snapshot);
  disposePdfItems(app);
  void disposePdfRuntime();
});
