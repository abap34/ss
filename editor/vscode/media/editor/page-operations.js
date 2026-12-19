/**
 * Adds, duplicates, deletes and moves page declarations of the document the
 * editor shows. One page edit goes to the source at a time; once the rebuilt
 * snapshot arrives, the editor shows the page that the edit produced.
 */
export class PageOperationsController {
  constructor(state, actions) {
    this.state = state;
    this.actions = actions;
    this.pending = new Map();
    this.inFlight = null;
    this.nextRequestId = 1;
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
    return this.request("add", pageId);
  }

  duplicate(pageId) {
    return this.request("duplicate", pageId);
  }

  delete(pageId) {
    return this.request("delete", pageId);
  }

  /** Moves the page's declaration before another page's, or to the end. */
  move(pageId, beforePageId) {
    return this.request("move", pageId, beforePageId);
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

  request(operation, pageId, beforePageId = null) {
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
    const pending = {
      key: "page",
      phase: "requested",
      requestId: this.nextRequestId++,
      snapshotId: this.state.snapshot.snapshot_id,
      operation,
      revealIndex,
    };
    this.pending.set(pending.key, pending);
    this.inFlight = pending;
    this.actions.post({
      type: "editPage",
      requestId: pending.requestId,
      snapshotId: pending.snapshotId,
      pageId,
      operation,
      ...(operation === "move" && beforePageId != null ? { beforePageId } : {}),
    });
    this.actions.render();
    return true;
  }

  cancel() {
    this.pending.clear();
    this.inFlight = null;
  }

  acceptResult(message) {
    const pending = this.inFlight;
    if (!pending || message.requestId !== pending.requestId) return null;
    this.inFlight = null;
    if (message.status === "applied") {
      pending.phase = "applied";
      pending.appliedDocumentVersion = message.documentVersion;
      return null;
    }
    this.pending.delete(pending.key);
    this.actions.render();
    return {
      status: "failed",
      message: message.message || "The page could not be changed in the source.",
    };
  }

  reconcile(snapshot, documentVersion) {
    const pending = this.pending.get("page");
    if (!pending || pending.phase !== "applied" || snapshot.stale ||
        snapshot.snapshot_id === pending.snapshotId ||
        !Number.isSafeInteger(documentVersion) ||
        documentVersion < pending.appliedDocumentVersion) return null;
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
