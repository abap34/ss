/**
 * Undo and redo for the source edits the WYSIWYG editor applies.
 *
 * Each entry remembers the text of every document an edit changed, before
 * and after it. An entry can be undone only while each of those documents
 * still reads as the edit left it: a change made elsewhere, such as typing
 * in the source editor, ends the history instead of being overwritten.
 */

/** One replacement in a text, in UTF-16 offsets of the text it applies to. */
export interface TextChange {
  start: number;
  end: number;
  text: string;
}

export interface FileRevision {
  uri: string;
  before: string;
  after: string;
}

export interface HistoryEntry {
  files: FileRevision[];
  /** Edits with the same key in quick succession form one entry. */
  key: string;
  /** When the entry last changed, in milliseconds. */
  time: number;
}

export interface FileChange {
  uri: string;
  change: TextChange;
}

export type HistoryStep =
  | { status: "ready"; changes: FileChange[] }
  | { status: "empty" }
  | { status: "diverged" };

/** Reads the current text of a document, or undefined when it is unavailable. */
export type ReadText = (uri: string) => string | undefined;

/** The edits that a burst of the same edit merges into one entry within. */
export const historyMergeWindowMs = 800;
export const historyLimit = 100;

/** The smallest single replacement that turns `from` into `to`. */
export function textChange(from: string, to: string): TextChange | null {
  if (from === to) return null;
  const limit = Math.min(from.length, to.length);
  let start = 0;
  while (start < limit && from.charCodeAt(start) === to.charCodeAt(start)) start += 1;
  let fromEnd = from.length;
  let toEnd = to.length;
  while (fromEnd > start && toEnd > start &&
      from.charCodeAt(fromEnd - 1) === to.charCodeAt(toEnd - 1)) {
    fromEnd -= 1;
    toEnd -= 1;
  }
  // Never split a surrogate pair.
  if (start > 0 && isHighSurrogate(from.charCodeAt(start - 1))) start -= 1;
  if (fromEnd < from.length && isLowSurrogate(from.charCodeAt(fromEnd))) {
    fromEnd += 1;
    toEnd += 1;
  }
  return { start, end: fromEnd, text: to.slice(start, toEnd) };
}

export class EditHistory {
  private readonly undoStack: HistoryEntry[] = [];
  private readonly redoStack: HistoryEntry[] = [];

  constructor(
    private readonly limit = historyLimit,
    private readonly mergeWindowMs = historyMergeWindowMs,
  ) {}

  get canUndo(): boolean {
    return this.undoStack.length > 0;
  }

  get canRedo(): boolean {
    return this.redoStack.length > 0;
  }

  /** The documents the next undo or redo would change. */
  nextUris(direction: "undo" | "redo"): string[] {
    const entry = (direction === "undo" ? this.undoStack : this.redoStack).at(-1);
    return entry ? entry.files.map((file) => file.uri) : [];
  }

  /** Records an applied edit. Files whose text did not change are left out. */
  record(files: FileRevision[], key: string, time: number): void {
    const changed = files.filter((file) => file.before !== file.after);
    if (changed.length === 0) return;
    this.redoStack.length = 0;
    const top = this.undoStack.at(-1);
    if (top && top.key === key && time - top.time <= this.mergeWindowMs &&
        continues(top, changed)) {
      for (const file of changed) {
        const existing = top.files.find((candidate) => candidate.uri === file.uri);
        if (existing) existing.after = file.after;
      }
      top.time = time;
      return;
    }
    this.undoStack.push({ files: changed.map((file) => ({ ...file })), key, time });
    if (this.undoStack.length > this.limit) this.undoStack.shift();
  }

  /** Takes the latest entry and returns the changes that undo it. */
  undo(read: ReadText): HistoryStep {
    return this.step(this.undoStack, this.redoStack, read, "after", "before");
  }

  /** Takes the latest undone entry and returns the changes that redo it. */
  redo(read: ReadText): HistoryStep {
    return this.step(this.redoStack, this.undoStack, read, "before", "after");
  }

  clear(): void {
    this.undoStack.length = 0;
    this.redoStack.length = 0;
  }

  private step(
    from: HistoryEntry[],
    to: HistoryEntry[],
    read: ReadText,
    current: "before" | "after",
    target: "before" | "after",
  ): HistoryStep {
    const entry = from.at(-1);
    if (!entry) return { status: "empty" };
    if (entry.files.some((file) => read(file.uri) !== file[current])) {
      this.clear();
      return { status: "diverged" };
    }
    from.pop();
    to.push(entry);
    const changes: FileChange[] = [];
    for (const file of entry.files) {
      const change = textChange(file[current], file[target]);
      if (change) changes.push({ uri: file.uri, change });
    }
    return { status: "ready", changes };
  }
}

/** Whether `files` were edited from the state the entry left them in. */
function continues(entry: HistoryEntry, files: FileRevision[]): boolean {
  return files.length === entry.files.length && files.every((file) =>
    entry.files.some((candidate) =>
      candidate.uri === file.uri && candidate.after === file.before
    )
  );
}

function isHighSurrogate(code: number): boolean {
  return code >= 0xd800 && code <= 0xdbff;
}

function isLowSurrogate(code: number): boolean {
  return code >= 0xdc00 && code <= 0xdfff;
}
