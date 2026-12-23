import { previewFrame } from "./geometry.js";
import { PendingEdits } from "./pending-edits.js";
import {
  editingTargetByBinding,
  editingTargetByNode,
  editingTargetKey,
  objectById,
  pageById,
} from "./snapshot.js";

export const componentWidthPolicy = Object.freeze({
  changeTolerance: 0.25,
});

export class ComponentWidthController extends PendingEdits {
  constructor(state, actions) {
    super(state, actions, "The placement width could not be applied.");
  }

  canEdit(nodeId) {
    return this.minimum(nodeId) != null;
  }

  minimum(nodeId) {
    const value = this.target(nodeId)?.minimum_width;
    return Number.isFinite(value) && value > 0 ? value : null;
  }

  target(nodeId) {
    return editingTargetByNode(this.state.snapshot, nodeId);
  }

  frame(page, object, base = previewFrame(page, object)) {
    const pending = this.pendingForNode(object.id);
    return pending ? { ...base, width: pending.desired.width } : base;
  }

  submit(edit) {
    const target = this.target(edit.nodeId);
    if (!target || target.page_id !== edit.pageId) return false;
    const key = editingTargetKey(target);
    const existing = this.pending.get(key);
    if (existing) {
      existing.desired = { ...edit.toBounds };
      this.actions.render();
      return true;
    }
    this.pending.set(key, {
      key,
      nodeId: target.node_id,
      pageId: target.page_id,
      binding: target.binding,
      base: { ...edit.fromBounds },
      desired: { ...edit.toBounds },
      phase: "queued",
      sent: null,
    });
    this.dispatch();
    this.actions.render();
    return true;
  }

  reconcile(snapshot, documentVersion) {
    if (this.pending.size === 0 || snapshot.stale) return null;
    let failure = null;
    let applied = false;
    for (const pending of [...this.pending.values()]) {
      if (this.awaitsSnapshot(pending, snapshot, documentVersion)) continue;
      const page = pageById(snapshot, pending.pageId);
      const target = editingTargetByBinding(snapshot, pending.pageId, pending.binding);
      const object = target && objectById(snapshot, target.node_id);
      if (!page || object?.page_id !== pending.pageId) {
        if (pending.phase === "requested") continue;
        this.pending.delete(pending.key);
        failure ??= {
          status: "failed",
          message: "The resized placement is no longer in the preview.",
        };
        continue;
      }

      pending.nodeId = target.node_id;
      if (pending.phase === "requested") continue;
      const authoritative = previewFrame(page, object);
      if (sameWidth(authoritative, pending.desired)) {
        if (pending.phase === "applied") applied = true;
        this.pending.delete(pending.key);
        continue;
      }
      if (pending.phase === "applied" && !sameWidth(authoritative, pending.sent.toBounds)) {
        this.pending.delete(pending.key);
        failure ??= {
          status: "failed",
          message: "The updated source did not reproduce the requested placement width.",
        };
        continue;
      }
      pending.base = authoritative;
      this.requeue(pending);
    }
    this.dispatch();
    return failure || (applied ? { status: "applied" } : null);
  }

  isPending(nodeId) {
    return this.pendingForNode(nodeId) != null;
  }

  cancelTarget(target) {
    const pending = this.pending.get(editingTargetKey(target));
    if (!pending) return false;
    this.drop(pending);
    return true;
  }

  applyPreview(root, pageId) {
    for (const item of root.querySelectorAll("[data-ss-pending-width]")) {
      item.style.width = item.dataset.ssBaseWidth;
      delete item.dataset.ssBaseWidth;
      delete item.dataset.ssPendingWidth;
    }
    for (const pending of this.pending.values()) {
      if (pending.pageId !== pageId) continue;
      this.applyNodeWidth(root, pending.nodeId, pending.desired.width);
    }
  }

  applyNodeWidth(root, nodeId, width) {
    for (const item of root.querySelectorAll(`[data-ss-node-id="${nodeId}"]`)) {
      if (!item.dataset.ssPendingWidth) {
        item.dataset.ssBaseWidth = item.style.width;
      }
      item.style.width = `${width}pt`;
      item.dataset.ssPendingWidth = "true";
    }
  }

  pendingForNode(nodeId) {
    for (const pending of this.pending.values()) {
      if (pending.nodeId === nodeId) return pending;
    }
    return null;
  }

  request(pending, snapshot) {
    const target = editingTargetByBinding(snapshot, pending.pageId, pending.binding);
    if (!target) return null;
    pending.nodeId = target.node_id;
    return {
      type: "resizeComponentWidth",
      nodeId: pending.nodeId,
      pageId: pending.pageId,
      fromBounds: { ...pending.base },
      toBounds: { ...pending.desired },
    };
  }
}

function sameWidth(left, right) {
  return Math.abs(left.width - right.width) <
    componentWidthPolicy.changeTolerance;
}
