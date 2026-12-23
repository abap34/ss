/**
 * Direct edits of placements and pages on their way into the source. They go
 * one at a time, and each stays pending, so that the canvas keeps showing it,
 * until a snapshot built from the edited source arrives.
 *
 * An edit is "queued" until it is sent and "requested" until the host answers.
 * It is then "applied", or "stale" when the source had changed; both wait for
 * a newer snapshot.
 */
export class PendingEdits {
  /** `failureMessage` stands in for a rejection that gives no reason. */
  constructor(state, actions, failureMessage) {
    this.state = state;
    this.actions = actions;
    this.failureMessage = failureMessage;
    this.pending = new Map();
    this.inFlight = null;
    this.nextRequestId = 1;
  }

  /** The message that asks for the edit, or null while it cannot be sent. */
  request(_pending, _snapshot) {
    throw new Error("request() is not implemented");
  }

  cancel() {
    this.pending.clear();
    this.inFlight = null;
  }

  /** Gives up an edit, even one the host is working on. */
  drop(pending) {
    this.pending.delete(pending.key);
    if (this.inFlight === pending) this.inFlight = null;
    this.dispatch();
  }

  acceptResult(message) {
    const pending = this.inFlight;
    if (!pending || message.requestId !== pending.sent.requestId) return null;
    if (message.status === "applied" || message.status === "stale") {
      this.inFlight = null;
      pending.phase = message.status;
      pending.appliedDocumentVersion = message.documentVersion;
      return null;
    }
    this.drop(pending);
    return { status: "failed", message: message.message || this.failureMessage };
  }

  /** Whether an answered edit still waits for a snapshot newer than this one. */
  awaitsSnapshot(pending, snapshot, documentVersion) {
    if (pending.phase !== "applied" && pending.phase !== "stale") return false;
    if (snapshot.snapshot_id === pending.sent.snapshotId) return true;
    return pending.phase === "applied" &&
      (!Number.isSafeInteger(documentVersion) || documentVersion < pending.appliedDocumentVersion);
  }

  requeue(pending) {
    pending.phase = "queued";
    pending.sent = null;
  }

  /** Sends the next queued edit once nothing earlier is unsettled. */
  dispatch() {
    const snapshot = this.state.snapshot;
    const edits = [...this.pending.values()];
    if (this.inFlight || !snapshot || snapshot.stale ||
        edits.some(({ phase }) => phase === "applied" || phase === "stale")) return;
    const pending = edits.find(({ phase }) => phase === "queued");
    const request = pending && this.request(pending, snapshot);
    if (!request) return;
    pending.sent = {
      ...request,
      requestId: this.nextRequestId++,
      snapshotId: snapshot.snapshot_id,
    };
    pending.phase = "requested";
    this.inFlight = pending;
    this.actions.post(pending.sent);
  }
}
