import { previewFrame } from "./geometry.js";
import { PendingEdits } from "./pending-edits.js";
import {
  editingTargetByBinding,
  editingTargetByNode,
  editingTargetKey,
  objectById,
  pageById,
  subtreeNodeIds,
} from "./snapshot.js";

const positionTolerance = 0.25;

export class TranslationController extends PendingEdits {
  constructor(state, actions) {
    super(state, actions, "The edit could not be applied.");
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
    const accepted = this.inFlight;
    const failure = super.acceptResult(message);
    if (failure) return failure;
    return accepted?.phase === "applied" ? { status: "applied" } : null;
  }

  reconcile(snapshot, documentVersion) {
    if (this.pending.size === 0 || snapshot.stale) return null;
    let failure = null;
    for (const pending of [...this.pending.values()]) {
      if (this.awaitsSnapshot(pending, snapshot, documentVersion)) continue;
      const page = pageById(snapshot, pending.pageId);
      const object = objectById(snapshot, pending.binding == null
        ? pending.nodeId
        : editingTargetByBinding(snapshot, pending.pageId, pending.binding)?.node_id);
      if (!page || object?.page_id !== pending.pageId) {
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
      pending.nodeIds = new Set(subtreeNodeIds(snapshot, object.id));
      const authoritative = previewFrame(page, object);
      if (pending.phase === "requested") {
        if (snapshot.snapshot_id !== pending.sent.snapshotId) pending.base = authoritative;
        continue;
      }
      if (samePosition(authoritative, pending.desired)) {
        this.pending.delete(pending.key);
        continue;
      }
      if (pending.phase === "applied" && !samePosition(authoritative, pending.sent.toBounds)) {
        if (pending.sent.mode !== "relative") {
          this.pending.delete(pending.key);
          failure ??= {
            status: "failed",
            message: "The updated source did not reproduce the requested position.",
          };
          continue;
        }
        // The relations did not carry the placement there: place it from the
        // page, which leaves nothing else to decide its position.
        pending.mode = "absolute";
      }
      pending.base = authoritative;
      this.requeue(pending);
    }
    this.dispatch();
    return failure;
  }

  cancelNode(nodeId) {
    const pending = [...this.pending.values()].find((candidate) => candidate.nodeId === nodeId);
    if (!pending) return false;
    this.drop(pending);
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

  request(pending) {
    return {
      type: "translate",
      nodeId: pending.nodeId,
      pageId: pending.pageId,
      mode: pending.mode,
      fromBounds: { ...pending.base },
      toBounds: { ...pending.desired },
    };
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
