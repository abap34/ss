#!/usr/bin/env node
import assert from "node:assert/strict";
import {
  ImageController,
  imagePastePolicy,
  initialBounds,
} from "../../../editor/vscode/media/editor/image-insertion.js";

// Initial placement keeps the natural size when it fits and never enlarges.
assert.deepEqual(
  initialBounds({ width: 1280, height: 720 }, { width: 200, height: 100 }),
  { x: 540, y: 310, width: 200, height: 100 },
);
// Oversized images shrink to a fraction of the page, keeping their aspect ratio.
assert.deepEqual(
  initialBounds({ width: 1280, height: 720 }, { width: 1920, height: 1080 }),
  { x: 256, y: 144, width: 768, height: 432 },
);
assert.deepEqual(
  initialBounds({ width: 1280, height: 720 }, { width: 400, height: 2000 }),
  { x: 597, y: 144, width: 86, height: 432 },
);

// Only image files on the clipboard are pasted as images.
const png = { size: 10, type: "image/png" };
assert.equal(ImageController.imageFile(null), null);
assert.equal(ImageController.imageFile(clipboard([
  { kind: "string", type: "text/plain", getAsFile: () => null },
  { kind: "file", type: "application/pdf", getAsFile: () => ({ type: "application/pdf" }) },
])), null);
assert.equal(ImageController.imageFile(clipboard([
  { kind: "string", type: "text/html", getAsFile: () => null },
  { kind: "file", type: "image/png", getAsFile: () => png },
])), png);

const state = {
  snapshot: snapshot("initial", []),
  currentPageId: 11,
  selectedObjectId: null,
  pointerMode: "select",
  shapeTool: "select",
};
const messages = [];
const selections = [];
const images = new ImageController(state, {
  post: (message) => messages.push(structuredClone(message)),
  render: () => {},
  selectObject: (nodeId, pageId) => {
    state.selectedObjectId = nodeId;
    selections.push({ nodeId, pageId });
  },
});

// The current page is the target; without one, the first page is used.
assert.equal(images.targetPageId(), 11);
state.currentPageId = null;
assert.equal(images.targetPageId(), 11);
state.currentPageId = 11;

// Pasting is refused before any work when the page cannot take images or the
// image is too large.
state.snapshot = snapshot("initial", [], false);
assert.equal((await images.paste(png)).status, "failed");
state.snapshot = snapshot("initial", []);
const huge = await images.paste({ size: imagePastePolicy.maxBytes + 1, type: "image/png" });
assert.equal(huge.status, "failed");
assert.match(huge.message, /too large/);
assert.equal(messages.length, 0);
assert.equal(images.isBusy(), false);

// A cancelled save leaves nothing behind.
images.pastes.set(7, { pageId: 11, url: "data:image/png;base64,AA==", width: 200, height: 100 });
assert.equal(images.isBusy(), true);
assert.equal(images.acceptPasteResult({ type: "imagePasteResult", requestId: 7, status: "cancelled" }), null);
assert.equal(images.isBusy(), false);
assert.equal(messages.length, 0);

// A failed save is reported.
images.pastes.set(8, { pageId: 11, url: "data:image/png;base64,AA==", width: 200, height: 100 });
assert.deepEqual(
  images.acceptPasteResult({ type: "imagePasteResult", requestId: 8, status: "failed", message: "disk full" }),
  { status: "failed", message: "disk full" },
);
assert.equal(images.acceptPasteResult({ type: "imagePasteResult", requestId: 99, status: "saved", source: "x.png" }), null,
  "an unknown paste result was accepted");

// A saved image is inserted on the page it was pasted on, previewed until the
// rebuilt page contains it, and then selected.
images.pastes.set(9, { pageId: 11, url: "data:image/png;base64,AA==", width: 1920, height: 1080 });
assert.equal(images.acceptPasteResult({
  type: "imagePasteResult",
  requestId: 9,
  status: "saved",
  source: "images/slide-1.png",
}), null);
assert.equal(messages.length, 1);
const insertion = messages[0];
assert.equal(insertion.type, "insertImage");
assert.equal(insertion.snapshotId, "initial");
assert.equal(insertion.pageId, 11);
assert.equal(insertion.source, "images/slide-1.png");
assert.deepEqual(insertion.bounds, { x: 256, y: 144, width: 768, height: 432 });
assert.deepEqual(images.pendingInsertions(11), [{
  pageId: 11,
  kind: "image",
  bounds: { x: 256, y: 144, width: 768, height: 432 },
  url: "data:image/png;base64,AA==",
}]);
assert.equal(images.isBusy(), true);

assert.equal(images.acceptResult({
  type: "imageEditResult",
  requestId: insertion.requestId,
  status: "applied",
  documentVersion: 2,
  selection: { pageId: 11, binding: "image_item" },
}), null);
const rebuilt = snapshot("rebuilt", [{ node_id: 42, page_id: 11, binding: "image_item" }]);
state.snapshot = rebuilt;
assert.deepEqual(images.reconcile(rebuilt, 2), { status: "applied" });
assert.deepEqual(selections, [{ nodeId: 42, pageId: 11 }]);
assert.equal(images.isBusy(), false);
assert.deepEqual(images.pendingInsertions(11), []);

// A rejected insertion reports the language server's reason.
images.pastes.set(10, { pageId: 11, url: "data:image/png;base64,AA==", width: 10, height: 10 });
images.acceptPasteResult({ type: "imagePasteResult", requestId: 10, status: "saved", source: "a.png" });
const rejected = messages.at(-1);
assert.equal(rejected.snapshotId, "rebuilt");
assert.deepEqual(images.acceptResult({
  type: "imageEditResult",
  requestId: rejected.requestId,
  status: "rejected",
  message: "bad path",
}), { status: "failed", message: "bad path" });
assert.equal(images.isBusy(), false);

console.log("Image paste webview: placement, clipboard filtering, save outcomes and insertion passed");

function clipboard(items) {
  return { items };
}

function snapshot(id, editing, insertImages = true) {
  return {
    snapshot_id: id,
    layout: { pages: [{ id: 11, width: 1280, height: 720 }], objects: [] },
    editing,
    page_editing: [{ page_id: 11, insert_shapes: true, insert_icons: true, insert_images: insertImages }],
  };
}
