import { PendingEdits } from "./pending-edits.js";
import {
  editingTargetByBinding,
  editingTargetByNode,
  editingTargetKey,
  subtreeNodeIds,
} from "./snapshot.js";

export class ComponentDeletionController extends PendingEdits {
  constructor(state, actions) {
    super(state, actions, "The placement could not be deleted.");
  }

  deleteSelected() {
    if (!this.state.snapshot || this.state.selectedObjectId == null) return false;
    const target = editingTargetByNode(
      this.state.snapshot,
      this.state.selectedObjectId,
    );
    if (!target) return false;
    const key = editingTargetKey(target);
    if (this.pending.has(key)) return false;

    this.actions.cancelEdits(target);
    this.pending.set(key, {
      key,
      phase: "queued",
      sent: null,
      pageId: target.page_id,
      binding: target.binding,
      nodeId: target.node_id,
      nodeIds: new Set(subtreeNodeIds(this.state.snapshot, target.node_id)),
    });
    this.state.selectedObjectId = null;
    this.dispatch();
    this.actions.render();
    return true;
  }

  reconcile(snapshot, documentVersion) {
    if (this.pending.size === 0 || snapshot.stale) return null;
    let applied = false;
    let failure = null;
    for (const pending of [...this.pending.values()]) {
      if (this.awaitsSnapshot(pending, snapshot, documentVersion)) continue;
      const target = this.updateTarget(pending, snapshot);
      if (pending.phase === "requested") continue;
      if (target && pending.phase !== "applied") {
        this.requeue(pending);
        continue;
      }
      this.pending.delete(pending.key);
      if (target) {
        failure ??= {
          status: "failed",
          message: "The rebuilt source still contains the deleted placement.",
        };
      } else applied = true;
    }
    this.dispatch();
    return failure || (applied ? { status: "applied" } : null);
  }

  isDeleting(nodeId) {
    for (const pending of this.pending.values()) {
      if (pending.nodeIds.has(nodeId)) return true;
    }
    return false;
  }

  applyPreview(root, pageId) {
    for (const item of root.querySelectorAll(".ss-pending-component-deletion")) {
      item.classList.remove("ss-pending-component-deletion");
    }
    for (const pending of this.pending.values()) {
      if (pending.pageId !== pageId) continue;
      for (const nodeId of pending.nodeIds) {
        for (
          const item of root.querySelectorAll(`[data-ss-node-id="${nodeId}"]`)
        ) {
          item.classList.add("ss-pending-component-deletion");
        }
      }
    }
  }

  request(pending, snapshot) {
    if (!this.updateTarget(pending, snapshot)) return null;
    return { type: "deleteComponent", nodeId: pending.nodeId, pageId: pending.pageId };
  }

  /** Finds the placement again in a snapshot that may number it differently. */
  updateTarget(pending, snapshot) {
    const target = editingTargetByBinding(snapshot, pending.pageId, pending.binding);
    if (!target) return null;
    pending.nodeId = target.node_id;
    pending.nodeIds = new Set(subtreeNodeIds(snapshot, target.node_id));
    return target;
  }
}
