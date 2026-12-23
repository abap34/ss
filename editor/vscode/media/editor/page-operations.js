import { PendingEdits } from "./pending-edits.js";

/**
 * Adds, duplicates, deletes and moves page declarations of the document the
 * editor shows. One page edit goes to the source at a time; once the rebuilt
 * snapshot arrives, the editor shows the page that the edit produced.
 */
export class PageOperationsController extends PendingEdits {
  constructor(state, actions) {
    super(state, actions, "The page could not be changed in the source.");
  }

  /** Whether the page comes from a declaration in the document shown. */
  isEditable(pageId) {
    const snapshot = this.state.snapshot;
    return Boolean(snapshot && !snapshot.stale && capability(snapshot, pageId));
  }

  /** Whether a page edit can start now: one goes to the source at a time. */
  canEdit(pageId) {
    return this.pending.size === 0 && this.isEditable(pageId);
  }

  add(pageId) {
    return this.start("add", pageId);
  }

  duplicate(pageId) {
    return this.start("duplicate", pageId);
  }

  delete(pageId) {
    return this.start("delete", pageId);
  }

  /** Moves the page's declaration before another page's, or to the end. */
  move(pageId, beforePageId) {
    return this.start("move", pageId, beforePageId);
  }

  /** Moves the page's declaration one declaration up or down. */
  step(pageId, direction) {
    const groups = declarationGroups(this.state.snapshot);
    const index = groups.findIndex((group) => group.includes(pageId));
    if (index < 0) return false;
    if (direction < 0) {
      return index > 0 && this.move(pageId, groups[index - 1][0]);
    }
    if (index >= groups.length - 1) return false;
    return this.move(pageId, groups[index + 2]?.[0] ?? null);
  }

  start(operation, pageId, beforePageId = null) {
    if (!this.canEdit(pageId)) return false;
    if (beforePageId != null && !capability(this.state.snapshot, beforePageId)) return false;
    const pages = this.state.snapshot.layout.pages;
    const group = declarationGroups(this.state.snapshot).find((candidate) => candidate.includes(pageId));
    const first = pages.findIndex((page) => page.id === group[0]);
    const last = pages.findIndex((page) => page.id === group[group.length - 1]);
    let revealIndex = first;
    if (operation === "add" || operation === "duplicate") revealIndex = last + 1;
    if (operation === "move") {
      const before = beforePageId == null
        ? pages.length
        : pages.findIndex((page) => page.id === beforePageId);
      revealIndex = before > first ? before - group.length : before;
    }
    this.pending.set("page", {
      key: "page",
      phase: "queued",
      sent: null,
      pageId,
      operation,
      beforePageId,
      revealIndex,
    });
    this.dispatch();
    this.actions.render();
    return true;
  }

  request({ pageId, operation, beforePageId }) {
    return {
      type: "editPage",
      pageId,
      operation,
      ...(beforePageId != null ? { beforePageId } : {}),
    };
  }

  acceptResult(message) {
    // Page ids do not carry over to a changed source, so a stale edit is not
    // sent again.
    return super.acceptResult(message.status === "stale"
      ? { ...message, status: "rejected" }
      : message);
  }

  reconcile(snapshot, documentVersion) {
    const pending = this.pending.get("page");
    if (pending?.phase !== "applied" || snapshot.stale ||
        this.awaitsSnapshot(pending, snapshot, documentVersion)) return null;
    this.pending.delete(pending.key);
    const pages = snapshot.layout.pages;
    const page = pages[Math.min(Math.max(pending.revealIndex, 0), pages.length - 1)];
    return { status: "applied", operation: pending.operation, revealPageId: page?.id ?? null };
  }
}

function capability(snapshot, pageId) {
  return snapshot.page_editing?.find((candidate) =>
    candidate.page_id === pageId && candidate.path === snapshot.entry_path
  ) || null;
}

/** The pages in order, grouped by the declaration they come from. */
function declarationGroups(snapshot) {
  const groups = [];
  let previous = null;
  for (const page of snapshot.layout.pages) {
    const target = capability(snapshot, page.id);
    const key = target ? target.declaration_start : `page:${page.id}`;
    if (groups.length && key === previous) groups[groups.length - 1].push(page.id);
    else groups.push([page.id]);
    previous = key;
  }
  return groups;
}
