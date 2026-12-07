import { EditQueue } from "./edit-queue.js";
import { editingTargetByBinding } from "./editing-target.js";

export const imagePastePolicy = Object.freeze({
  /** Larger clipboard images are rejected before they are sent to the host. */
  maxBytes: 32 * 1024 * 1024,
  /** A pasted image initially covers at most this fraction of the page. */
  maxPageFraction: 0.6,
  /** Used when the image has no intrinsic size (for example some SVGs). */
  fallbackSize: { width: 320, height: 240 },
});

export const pastedImageMimeTypes = Object.freeze([
  "image/png",
  "image/jpeg",
  "image/gif",
  "image/webp",
  "image/bmp",
  "image/svg+xml",
]);

/**
 * Pasting an image into the preview: the host asks where to save it and writes
 * the file, then the image is placed on the current page like an icon.
 */
export class ImageController {
  /** @param {import("./edit-types.js").EditState} state
   * @param {import("./edit-types.js").EditActions} actions */
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.nextRequestId = 1;
    /** @type {Map<number, import("./edit-types.js").PendingImagePaste>} */
    this.pastes = new Map();
    /** @type {EditQueue<import("./edit-types.js").ImageIntent, import("./edit-types.js").Applied>} */
    this.edits = new EditQueue({
      snapshot: () => this.state.snapshot,
      post: actions.post,
      render: actions.render,
      nextRequestId: () => this.nextRequestId++,
      rebase: (snapshot, intent) => supportsImages(snapshot, intent.preview.pageId) ? null : {
        status: "failed",
        message: "The target page no longer supports image insertion.",
      },
      applied: (snapshot, intent, version) => this.selectApplied(snapshot, intent, version),
      discard: () => {},
      failureMessage: "The image could not be inserted.",
    });
  }

  isBusy() {
    return this.pastes.size > 0 || this.edits.isBusy();
  }

  /** The page a paste targets: the current page, else the first page. */
  targetPageId() {
    const pages = this.state.snapshot?.layout.pages || [];
    if (pages.some((page) => page.id === this.state.currentPageId)) {
      return this.state.currentPageId;
    }
    return pages[0]?.id ?? null;
  }

  /** @param {number | null} pageId */
  canInsert(pageId) {
    return pageId != null && supportsImages(this.state.snapshot, pageId);
  }

  /** @param {DataTransfer | null} clipboard */
  static imageFile(clipboard) {
    for (const item of Array.from(clipboard?.items || [])) {
      if (item.kind !== "file" || !pastedImageMimeTypes.includes(item.type)) continue;
      const file = item.getAsFile();
      if (file) return file;
    }
    return null;
  }

  /**
   * @param {Blob} file
   * @returns {Promise<{status: "pending"} | import("./edit-types.js").Failure>}
   */
  async paste(file) {
    const pageId = this.targetPageId();
    if (!this.state.snapshot || !this.canInsert(pageId) || pageId == null) {
      return { status: "failed", message: "This page does not support image insertion." };
    }
    if (file.size > imagePastePolicy.maxBytes) {
      return { status: "failed", message: "The pasted image is too large." };
    }
    const url = await readAsDataUrl(file);
    const size = await naturalSize(url);
    const requestId = this.nextRequestId++;
    this.pastes.set(requestId, { pageId, url, ...size });
    this.actions.post({
      type: "pasteImage",
      requestId,
      mimeType: file.type,
      data: url.slice(url.indexOf(",") + 1),
    });
    this.actions.render();
    return { status: "pending" };
  }

  /** @param {Extract<import("../../src/editor/protocol.js").HostMessage, {type: "imagePasteResult"}>} message
   * @returns {import("./edit-types.js").Failure | null} */
  acceptPasteResult(message) {
    const paste = this.pastes.get(message.requestId);
    if (!paste) return null;
    this.pastes.delete(message.requestId);
    if (message.status === "cancelled") {
      this.actions.render();
      return null;
    }
    if (message.status === "failed") {
      this.actions.render();
      return { status: "failed", message: message.message || "The image could not be saved." };
    }
    const page = this.state.snapshot?.layout.pages.find((candidate) => candidate.id === paste.pageId);
    if (!this.state.snapshot || !page || !this.canInsert(paste.pageId)) {
      this.actions.render();
      return {
        status: "failed",
        message: `Saved ${message.source}, but the page is no longer available for insertion.`,
      };
    }
    const bounds = initialBounds(page, paste);
    this.edits.enqueue({
      message: {
        type: "insertImage",
        requestId: 0,
        snapshotId: this.state.snapshot.snapshot_id,
        pageId: paste.pageId,
        source: message.source,
        bounds,
      },
      selection: null,
      preview: { pageId: paste.pageId, kind: "image", bounds: { ...bounds }, url: paste.url },
    });
    return null;
  }

  /** @param {Extract<import("../../src/editor/protocol.js").HostMessage, {type: "imageEditResult"}>} message */
  acceptResult(message) {
    return this.edits.acceptResult(message);
  }

  /** @param {import("./edit-types.js").Snapshot} snapshot
   * @param {number} [documentVersion] */
  reconcile(snapshot, documentVersion) {
    return this.edits.reconcile(snapshot, documentVersion);
  }

  /** @param {import("./edit-types.js").Snapshot} snapshot
   * @param {import("./edit-types.js").ImageIntent} pending
   * @param {number} [documentVersion]
   * @returns {import("./edit-types.js").Applied | import("./edit-types.js").Failure | null} */
  selectApplied(snapshot, pending, documentVersion) {
    const selection = pending.selection;
    const target = selection
      ? editingTargetByBinding(snapshot, selection.pageId, selection.binding)
      : null;
    if (selection && !target) {
      if (documentVersion != null ||
          !snapshot.layout.pages.some((page) => page.id === selection.pageId)) {
        return { status: "failed", message: "The inserted image is no longer present in the rebuilt page." };
      }
      return null;
    }
    if (target && this.edits.followups.length === 0) {
      this.actions.selectObject(target.node_id, target.page_id, false);
    }
    return { status: "applied" };
  }

  cancel() {
    return this.edits.cancelNewestQueued(() => true);
  }

  reset() {
    this.edits.reset();
    this.pastes.clear();
  }

  /** @param {number} pageId */
  pendingInsertions(pageId) {
    return this.edits.intents()
      .filter((intent) => intent?.preview.pageId === pageId)
      .map((intent) => intent.preview);
  }
}

/** @param {import("./edit-types.js").Snapshot | null} snapshot
 * @param {number} pageId */
function supportsImages(snapshot, pageId) {
  return Boolean(snapshot?.page_editing?.some((target) =>
    target.page_id === pageId && target.insert_images
  ));
}

/**
 * Centres the image on the page at its natural size (1 px = 1 pt, as ss lays
 * out raster images), shrunk to fit a fraction of the page and never enlarged.
 * @param {{width: number, height: number}} page
 * @param {{width: number, height: number}} image
 * @returns {import("../../src/editor/protocol.js").Rect}
 */
export function initialBounds(page, image) {
  const fraction = imagePastePolicy.maxPageFraction;
  const scale = Math.min(
    1,
    (page.width * fraction) / image.width,
    (page.height * fraction) / image.height,
  );
  const width = Math.max(1, Math.round(image.width * scale));
  const height = Math.max(1, Math.round(image.height * scale));
  return {
    x: Math.round((page.width - width) / 2),
    y: Math.round((page.height - height) / 2),
    width,
    height,
  };
}

/** @param {Blob} file
 * @returns {Promise<string>} */
function readAsDataUrl(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error || new Error("The pasted image could not be read."));
    reader.readAsDataURL(file);
  });
}

/** @param {string} url
 * @returns {Promise<{width: number, height: number}>} */
async function naturalSize(url) {
  const image = new Image();
  image.src = url;
  try {
    await image.decode();
  } catch {
    return { ...imagePastePolicy.fallbackSize };
  }
  if (!(image.naturalWidth > 0 && image.naturalHeight > 0)) {
    return { ...imagePastePolicy.fallbackSize };
  }
  return { width: image.naturalWidth, height: image.naturalHeight };
}
