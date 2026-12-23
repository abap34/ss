import { EditQueue } from "./edit-queue.js";
import { editingTargetByBinding, pageById } from "./snapshot.js";

/**
 * Edits that put a new placement on a page: they show a preview until the
 * placement is in a snapshot, and then select it.
 * @template {import("./edit-types.js").EditIntent} Intent
 * @template {import("./edit-types.js").Applied} Outcome
 */
export class InsertionController {
  /** @param {import("./edit-types.js").EditState} state
   * @param {import("./edit-types.js").EditActions} actions
   * @param {import("./edit-types.js").InsertedKind} inserted
   * @param {import("./edit-types.js").InsertionPolicy<Intent, Outcome>} policy */
  constructor(state, actions, inserted, policy) {
    this.actions = actions;
    this.inserted = inserted;
    this.snapshot = () => state.snapshot;
    this.nextRequestId = 1;
    /** @type {EditQueue<Intent, Outcome>} */
    this.edits = new EditQueue({
      snapshot: this.snapshot,
      post: actions.post,
      render: actions.render,
      nextRequestId: () => this.nextRequestId++,
      rebase: (snapshot, intent) =>
        this.rebaseInsertion(snapshot, intent.message.pageId),
      discard: () => {},
      ...policy,
    });
  }

  isBusy() {
    return this.edits.isBusy();
  }

  /** @param {number | null} pageId */
  canInsert(pageId) {
    return insertsOn(this.snapshot(), pageId, this.inserted);
  }

  /** @param {import("./edit-types.js").Snapshot} snapshot
   * @param {number} pageId
   * @returns {import("./edit-types.js").Failure | null} */
  rebaseInsertion(snapshot, pageId) {
    return insertsOn(snapshot, pageId, this.inserted) ? null : {
      status: "failed",
      message: `The target page no longer supports ${this.inserted.name} insertion.`,
    };
  }

  /** @param {import("./edit-types.js").EditResult} message */
  acceptResult(message) {
    return this.edits.acceptResult(message);
  }

  /** @param {import("./edit-types.js").Snapshot} snapshot
   * @param {number} [documentVersion] */
  reconcile(snapshot, documentVersion) {
    return this.edits.reconcile(snapshot, documentVersion);
  }

  /** The placement that an edit wrote, by its binding.
   * @param {import("./edit-types.js").Snapshot} snapshot
   * @param {import("./edit-types.js").Selection} selection
   * @returns {{node_id: number, page_id: number} | null | undefined} */
  targetOf(snapshot, selection) {
    return editingTargetByBinding(snapshot, selection.pageId, selection.binding);
  }

  /**
   * Selects the inserted placement when the snapshot has it and `select`
   * holds. Null while the snapshot may still be older than the insertion.
   * @param {import("./edit-types.js").Snapshot} snapshot
   * @param {Intent} intent
   * @param {number | undefined} documentVersion
   * @param {boolean} select
   * @returns {import("./edit-types.js").Applied | import("./edit-types.js").Failure | null}
   */
  finishInsertion(snapshot, intent, documentVersion, select) {
    const { selection } = intent;
    if (!selection) return { status: "applied" };
    const target = this.targetOf(snapshot, selection);
    if (target) {
      if (select) this.actions.selectObject(target.node_id, target.page_id, false);
      return { status: "applied" };
    }
    return documentVersion != null || !pageById(snapshot, selection.pageId)
      ? {
        status: "failed",
        message: `The inserted ${this.inserted.name} is no longer present in the rebuilt page.`,
      }
      : null;
  }

  reset() {
    this.edits.reset();
  }
}

/** The previews that insertions not yet in the snapshot show on a page.
 * @template {{pageId: number}} Preview
 * @param {{preview: Preview}[]} intents
 * @param {number} pageId */
export function previewsOn(intents, pageId) {
  return intents.map((intent) => intent.preview)
    .filter((preview) => preview.pageId === pageId);
}

/** @param {import("./edit-types.js").Snapshot | null} snapshot
 * @param {number | null} pageId
 * @param {import("./edit-types.js").InsertedKind} inserted */
function insertsOn(snapshot, pageId, inserted) {
  return Boolean(snapshot?.page_editing?.some((target) =>
    target.page_id === pageId && target[inserted.capability]
  ));
}
