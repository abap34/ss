// Lookups in a snapshot. The tables behind them are built on first use and
// kept with the snapshot, which does not change once it has arrived.

/** @typedef {import("../../src/editor/protocol.js").EditorSnapshot} Snapshot */
/** @typedef {Snapshot["editing"][number]} EditingTarget */

/** @type {WeakMap<object, Map<Function, any>>} */
const tables = new WeakMap();

/**
 * @template Table
 * @param {any} snapshot
 * @param {(snapshot: any) => Table} build
 * @returns {Table}
 */
function table(snapshot, build) {
  let known = tables.get(snapshot);
  if (!known) tables.set(snapshot, known = new Map());
  if (!known.has(build)) known.set(build, build(snapshot));
  return known.get(build);
}

/**
 * The first entry of each key.
 * @template Entry, Key
 * @param {Entry[] | undefined} entries
 * @param {(entry: Entry) => Key} key
 * @returns {Map<Key, Entry>}
 */
function firstBy(entries, key) {
  const result = new Map();
  for (const entry of entries || []) {
    const id = key(entry);
    if (!result.has(id)) result.set(id, entry);
  }
  return result;
}

/** @param {Snapshot} snapshot */
const pages = (snapshot) => firstBy(snapshot.layout.pages, (page) => page.id);
/** @param {Snapshot} snapshot */
const objects = (snapshot) => firstBy(snapshot.layout.objects, (object) => object.id);
/** @param {Snapshot} snapshot */
const targetsByNode = (snapshot) => firstBy(snapshot.editing, (target) => target.node_id);
/** @param {Snapshot} snapshot */
const targetsByKey = (snapshot) => firstBy(snapshot.editing, editingTargetKey);

/** @param {Snapshot} snapshot
 * @returns {Map<number, number>} */
function parents(snapshot) {
  const result = new Map();
  for (const item of snapshot.outline || []) {
    if (item.parent_id != null) result.set(item.id, item.parent_id);
  }
  return result;
}

/** @param {Snapshot} snapshot
 * @returns {Map<number, number[]>} */
function children(snapshot) {
  const result = new Map();
  for (const item of snapshot.outline || []) {
    if (item.parent_id == null) continue;
    if (!result.has(item.parent_id)) result.set(item.parent_id, []);
    result.get(item.parent_id).push(item.id);
  }
  return result;
}

/** @param {Snapshot | null} snapshot
 * @param {number | null} pageId */
export function pageById(snapshot, pageId) {
  return snapshot && pageId != null ? table(snapshot, pages).get(pageId) ?? null : null;
}

/** @param {Snapshot | null} snapshot
 * @param {number | null} objectId */
export function objectById(snapshot, objectId) {
  return snapshot && objectId != null ? table(snapshot, objects).get(objectId) ?? null : null;
}

/** @param {Pick<Snapshot, "editing"> | null} snapshot
 * @param {number} nodeId
 * @returns {EditingTarget | null} */
export function editingTargetByNode(snapshot, nodeId) {
  return snapshot ? table(snapshot, targetsByNode).get(nodeId) ?? null : null;
}

/** @param {Pick<Snapshot, "editing"> | null} snapshot
 * @param {number} pageId
 * @param {string} binding
 * @returns {EditingTarget | null} */
export function editingTargetByBinding(snapshot, pageId, binding) {
  return snapshot
    ? table(snapshot, targetsByKey).get(editingTargetKey({ page_id: pageId, binding })) ?? null
    : null;
}

/** @param {{page_id: number, binding: string}} target */
export function editingTargetKey(target) {
  return JSON.stringify([target.page_id, target.binding]);
}

/** A placement and everything it contains.
 * @param {Snapshot | null} snapshot
 * @param {number} rootId */
export function subtreeNodeIds(snapshot, rootId) {
  const contained = snapshot ? table(snapshot, children) : new Map();
  /** @type {Set<number>} */
  const result = new Set();
  const pending = [rootId];
  while (pending.length > 0) {
    const nodeId = pending.pop();
    if (nodeId == null || result.has(nodeId)) continue;
    result.add(nodeId);
    pending.push(...contained.get(nodeId) || []);
  }
  return [...result];
}

/** The placement itself or the nearest one around it that the source can edit.
 * @param {Snapshot | null} snapshot
 * @param {number} nodeId */
export function editableAncestorNodeId(snapshot, nodeId) {
  if (!snapshot) return null;
  const editable = table(snapshot, targetsByNode);
  const parent = table(snapshot, parents);
  const seen = new Set();
  /** @type {number | undefined} */
  let current = nodeId;
  while (current != null && !seen.has(current)) {
    if (editable.has(current)) return current;
    seen.add(current);
    current = parent.get(current);
  }
  return null;
}
