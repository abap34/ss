import { previewFrame } from "./geometry.js";
import {
  editingTargetByBinding,
  editingTargetByNode,
  editingTargetKey,
  subtreeNodeIds,
} from "./snapshot.js";

const positionTolerance = 0.25;

export class TranslationController {
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.pending = new Map();
    this.inFlight = null;
    this.nextRequestId = 1;
  }

  frame(page, object) {
    const frame = previewFrame(page, object);
    const offset = this.offsetFor(page.id, object.id);
    return { ...frame, x: frame.x + offset.x, y: frame.y + offset.y };
  }

  submit(edit) {
    const target = editingTargetByNode(this.state.snapshot, edit.nodeId);
    if (target && target.page_id !== edit.pageId) return false;
    const key = target ? editingTargetKey(target) : JSON.stringify([edit.pageId, edit.nodeId]);
    const existing = this.pending.get(key);
    if (existing) {
      if (existing.pageId !== edit.pageId) return false;
      existing.desired = { ...edit.toBounds };
      existing.mode = edit.mode;
      return true;
    }

    const pending = {
      key,
      binding: target?.binding ?? null,
      nodeId: edit.nodeId,
      pageId: edit.pageId,
      nodeIds: new Set(subtreeNodeIds(this.state.snapshot, edit.nodeId)),
      base: { ...edit.fromBounds },
      desired: { ...edit.toBounds },
      mode: edit.mode,
      phase: "queued",
      sent: null,
    };
    this.pending.set(key, pending);
    this.dispatch();
    return true;
  }

  acceptResult(message) {
    const pending = this.inFlight;
    if (!pending || pending.phase !== "requested" ||
        message.requestId !== pending.sent?.requestId) {
      return null;
    }
    if (message.status === "applied") {
      pending.phase = "applied";
      pending.appliedDocumentVersion = message.documentVersion;
      this.inFlight = null;
      return { status: "applied" };
    }
    if (message.status === "stale") {
      pending.phase = "stale";
      this.inFlight = null;
      return null;
    }

    const error = message.message || "The edit could not be applied.";
    this.pending.delete(pending.key);
    this.inFlight = null;
    this.dispatch();
    return { status: "failed", message: error };
  }

  reconcile(snapshot, documentVersion) {
    if (this.pending.size === 0) return null;
    if (snapshot.stale) return null;
    let failure = null;
    for (const pending of [...this.pending.values()]) {
      if ((pending.phase === "applied" || pending.phase === "stale") &&
          snapshot.snapshot_id === pending.sent?.snapshotId) continue;
      if (
        pending.phase === "applied" &&
        (!Number.isSafeInteger(documentVersion) ||
          documentVersion < pending.appliedDocumentVersion)
      ) continue;

      const page = snapshot.layout.pages.find((candidate) =>
        candidate.id === pending.pageId
      );
      const target = pending.binding == null ? null : editingTargetByBinding(
        snapshot, pending.pageId, pending.binding,
      );
      const nodeId = pending.binding == null ? pending.nodeId : target?.node_id;
      const object = snapshot.layout.objects.find((candidate) =>
        candidate.id === nodeId && candidate.page_id === pending.pageId
      );
      if (!page || !object) {
        // Keep the request owned until its response arrives, even if its
        // target disappears in a snapshot that overtakes the response.
        if (pending.phase === "requested") continue;
        this.pending.delete(pending.key);
        failure ??= {
          status: "failed",
          message: "The updated placement is no longer in the preview.",
        };
        continue;
      }

      pending.nodeId = object.id;
      pending.nodeIds = new Set(subtreeNodeIds(snapshot, pending.nodeId));
      const authoritative = previewFrame(page, object);
      if (pending.phase === "requested") {
        if (snapshot.snapshot_id !== pending.sent?.snapshotId) {
          pending.base = authoritative;
          pending.nodeIds = new Set(subtreeNodeIds(snapshot, pending.nodeId));
        }
        continue;
      }
      if (samePosition(authoritative, pending.desired)) {
        this.pending.delete(pending.key);
        continue;
      }
      if (pending.phase === "applied" && samePosition(
        authoritative,
        pending.sent.toBounds,
      )) {
        pending.base = authoritative;
        pending.nodeIds = new Set(subtreeNodeIds(snapshot, pending.nodeId));
        pending.phase = "queued";
        pending.sent = null;
        continue;
      }
      if (pending.phase === "stale" || pending.phase === "queued") {
        pending.base = authoritative;
        pending.nodeIds = new Set(subtreeNodeIds(snapshot, pending.nodeId));
        pending.phase = "queued";
        pending.sent = null;
        continue;
      }

      if (pending.sent.mode === "relative") {
        // The relations did not carry the placement there: place it from the
        // page, which leaves nothing else to decide its position.
        pending.base = authoritative;
        pending.mode = "absolute";
        pending.phase = "queued";
        pending.sent = null;
        continue;
      }

      this.pending.delete(pending.key);
      failure ??= {
        status: "failed",
        message: "The updated source did not reproduce the requested position.",
      };
    }
    this.dispatch();
    return failure;
  }

  cancel() {
    const changed = this.pending.size !== 0;
    this.pending.clear();
    this.inFlight = null;
    return changed;
  }

  cancelNode(nodeId) {
    const pending = [...this.pending.values()].find((candidate) => candidate.nodeId === nodeId);
    if (!pending) return false;
    this.pending.delete(pending.key);
    if (this.inFlight === pending) this.inFlight = null;
    this.dispatch();
    return true;
  }

  applyPreview(root, pageId) {
    for (const item of root.querySelectorAll("[data-ss-pending-translation]")) {
      const base = baseTranslation(item);
      if (base.x === 0 && base.y === 0) item.style.removeProperty("translate");
      else item.style.translate = `${base.x}pt ${base.y}pt`;
      delete item.dataset.ssPendingTranslation;
    }
    for (const pending of this.pending.values()) {
      if (pending.pageId !== pageId) continue;
      const offset = this.offset(pending);
      for (const nodeId of pending.nodeIds) {
        for (
          const item of root.querySelectorAll(`[data-ss-node-id="${nodeId}"]`)
        ) {
          const base = baseTranslation(item);
          item.style.translate = `${base.x + offset.x}pt ${base.y + offset.y}pt`;
          item.dataset.ssPendingTranslation = "true";
        }
      }
    }
  }

  offset(pending) {
    return {
      x: pending.desired.x - pending.base.x,
      y: pending.desired.y - pending.base.y,
    };
  }

  offsetFor(pageId, nodeId) {
    let x = 0;
    let y = 0;
    for (const pending of this.pending.values()) {
      if (pending.pageId !== pageId || !pending.nodeIds.has(nodeId)) continue;
      const offset = this.offset(pending);
      x += offset.x;
      y += offset.y;
    }
    return { x, y };
  }

  dispatch() {
    if (this.inFlight || !this.state.snapshot || this.state.snapshot.stale ||
        [...this.pending.values()].some((candidate) =>
          candidate.phase === "applied" || candidate.phase === "stale")) {
      return;
    }
    const pending = [...this.pending.values()].find((candidate) =>
      candidate.phase === "queued"
    );
    if (!pending) return;
    const requestId = this.nextRequestId++;
    const message = {
      type: "translate",
      requestId,
      snapshotId: this.state.snapshot.snapshot_id,
      nodeId: pending.nodeId,
      pageId: pending.pageId,
      mode: pending.mode,
      fromBounds: { ...pending.base },
      toBounds: { ...pending.desired },
    };
    pending.phase = "requested";
    pending.sent = message;
    this.inFlight = pending;
    this.actions.post(message);
  }
}

function baseTranslation(item) {
  return {
    x: Number(item.dataset.ssBaseTranslationX || 0),
    y: Number(item.dataset.ssBaseTranslationY || 0),
  };
}

function samePosition(left, right) {
  return Math.abs(left.x - right.x) < positionTolerance &&
    Math.abs(left.y - right.y) < positionTolerance;
}
