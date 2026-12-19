import { element } from "./dom.js";
import { renderPage } from "./document.js";
import { problemsByPage, worstSeverity } from "./problems.js";
import { toolIcon } from "./tool-icons.js";

export function renderSidebar(state, actions) {
  const aside = element("aside", "sidebar");
  aside.dataset.sidebarView = state.sidebar;
  const header = element("header", "sidebar-title");
  header.textContent = state.sidebar === "outline" ? "Outline" : "Pages";
  aside.append(header);
  if (!state.snapshot) {
    const loading = element("div", "sidebar-loading");
    loading.textContent = "Building document…";
    aside.append(loading);
    return aside;
  }
  aside.append(
    state.sidebar === "outline"
      ? outlinePanel(state, actions)
      : pagesPanel(state, actions),
  );
  return aside;
}

export function reconcileSidebarSnapshot(root, state, previousSnapshot) {
  const sidebar = root.querySelector(".sidebar[data-sidebar-view]");
  if (!state.sidebar) return sidebar == null;
  if (!sidebar || sidebar.dataset.sidebarView !== state.sidebar ||
      !sameSidebarModel(state.sidebar, previousSnapshot, state.snapshot)) {
    return false;
  }
  if (state.sidebar === "pages") {
    const entries = [...sidebar.querySelectorAll(".page-entry[data-page-id]")];
    if (entries.length !== state.snapshot.layout.pages.length) return false;
    for (let index = 0; index < entries.length; index += 1) {
      const page = state.snapshot.layout.pages[index];
      const entry = entries[index];
      if (Number(entry.dataset.pageId) !== page.id) return false;
      entry.classList.toggle("is-active", page.id === state.currentPageId);
    }
    return true;
  }
  for (const row of sidebar.querySelectorAll(".outline-row[data-outline-id]")) {
    const id = Number(row.dataset.outlineId);
    row.classList.toggle(
      "is-active",
      id === state.selectedObjectId || id === state.currentPageId,
    );
  }
  return true;
}

export function syncSidebarLocks(root, state, objectLocks) {
  const labels = new Map((state.snapshot?.outline || []).map((item) =>
    [item.id, item.label]
  ));
  for (const row of root.querySelectorAll(".outline-row[data-outline-id]")) {
    const button = row.querySelector(".outline-lock");
    if (!button) continue;
    const id = Number(row.dataset.outlineId);
    updateOutlineLockButton(button, labels.get(id), objectLocks.isLocked(id));
  }
}

function pagesPanel(state, actions) {
  const list = element("div", "page-list");
  const pageProblems = problemsByPage(state.snapshot, state.problems || new Map());
  for (const page of state.snapshot.layout.pages) {
    const row = element(
      "button",
      `page-entry${page.id === state.currentPageId ? " is-active" : ""}`,
    );
    row.type = "button";
    row.dataset.pageId = String(page.id);
    const thumb = element("span", "page-thumbnail");
    thumb.style.aspectRatio = `${page.width} / ${page.height}`;
    thumb.append(renderPage(state.snapshot, page.id, true));
    const label = element("span", "page-entry-label");
    const number = element("strong");
    number.textContent = String(page.index);
    const name = element("small");
    name.textContent = page.name || `Page ${page.index}`;
    label.append(thumb, name);
    row.append(number, label);
    // The list shows thumbnails only; the number and name stay as its
    // accessible name and tooltip.
    row.title = `${page.index}. ${name.textContent}`;
    const problems = pageProblems.get(page.id)?.length || 0;
    if (problems > 0) {
      const marker = element(
        "span",
        `page-problem-marker page-problem-marker--${worstSeverity(pageProblems.get(page.id))}`,
      );
      marker.textContent = "!";
      const description = `${problems} layout problem${problems === 1 ? "" : "s"}`;
      marker.title = description;
      thumb.append(marker);
      row.title += ` (${description})`;
      row.setAttribute("aria-label", row.title);
    }
    row.addEventListener("click", () => actions.selectPage(page.id));
    if (actions.pages?.isEditable(page.id)) {
      row.addEventListener("contextmenu", (event) => {
        event.preventDefault();
        openPageMenu(row, page, actions, event);
      });
      enablePageDrag(row, page, list, actions);
    }
    list.append(row);
  }
  const last = state.snapshot.layout.pages.at(-1);
  if (last && actions.pages?.isEditable(last.id)) {
    const add = element("button", "page-add");
    add.type = "button";
    add.title = "Add page";
    add.setAttribute("aria-label", "Add page");
    add.append(toolIcon("plus"));
    add.addEventListener("click", () => actions.pages.add(last.id));
    list.append(add);
  }
  return list;
}

/** The page's menu, by the pointer or under the row when opened from the keyboard. */
function openPageMenu(row, page, actions, event) {
  document.querySelector(".page-menu")?.remove();
  const menu = element("div", "page-menu");
  menu.setAttribute("role", "menu");
  menu.setAttribute("aria-label", `Page ${page.index}`);
  const items = [
    ["Add page after", () => actions.pages.add(page.id)],
    ["Duplicate page", () => actions.pages.duplicate(page.id)],
    ["Move up", () => actions.pages.step(page.id, -1)],
    ["Move down", () => actions.pages.step(page.id, 1)],
    ["Delete page", () => actions.pages.delete(page.id), "page-menu-item--danger"],
  ];
  const buttons = items.map(([label, run, extra]) => {
    const item = element("button", `page-menu-item${extra ? ` ${extra}` : ""}`);
    item.type = "button";
    item.setAttribute("role", "menuitem");
    item.textContent = label;
    item.addEventListener("click", () => {
      close();
      run();
    });
    return item;
  });
  menu.append(...buttons);
  const close = () => {
    menu.remove();
    document.removeEventListener("pointerdown", outside, true);
    if (row.isConnected) row.focus();
  };
  const outside = (pointer) => {
    if (!menu.contains(pointer.target)) close();
  };
  menu.addEventListener("keydown", (key) => {
    const index = buttons.indexOf(document.activeElement);
    if (key.key === "Escape") {
      key.preventDefault();
      key.stopPropagation();
      close();
    } else if (key.key === "ArrowDown" || key.key === "ArrowUp") {
      key.preventDefault();
      key.stopPropagation();
      const step = key.key === "ArrowDown" ? 1 : -1;
      buttons[(index + step + buttons.length) % buttons.length].focus();
    } else if (key.key === "Tab") {
      close();
    }
  });
  document.body.append(menu);
  const box = row.getBoundingClientRect();
  const fromPointer = event.clientX !== 0 || event.clientY !== 0;
  const x = fromPointer ? event.clientX : box.left + 8;
  const y = fromPointer ? event.clientY : box.bottom;
  menu.style.left = `${Math.min(x, window.innerWidth - menu.offsetWidth - 4)}px`;
  menu.style.top = `${Math.min(y, window.innerHeight - menu.offsetHeight - 4)}px`;
  document.addEventListener("pointerdown", outside, true);
  buttons[0].focus();
}

/** Dragging a page row moves its declaration before the row it is dropped on. */
function enablePageDrag(row, page, list, actions) {
  const type = "application/x-ss-page";
  row.draggable = true;
  const clear = () => {
    for (const entry of list.querySelectorAll(".is-drop-before, .is-drop-after")) {
      entry.classList.remove("is-drop-before", "is-drop-after");
    }
  };
  row.addEventListener("dragstart", (event) => {
    event.dataTransfer.setData(type, String(page.id));
    event.dataTransfer.effectAllowed = "move";
    row.classList.add("is-dragging");
  });
  row.addEventListener("dragend", () => {
    row.classList.remove("is-dragging");
    clear();
  });
  row.addEventListener("dragover", (event) => {
    if (!event.dataTransfer.types.includes(type)) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "move";
    const box = row.getBoundingClientRect();
    const after = event.clientY > box.top + box.height / 2;
    clear();
    row.classList.add(after ? "is-drop-after" : "is-drop-before");
  });
  row.addEventListener("dragleave", (event) => {
    if (!row.contains(event.relatedTarget)) row.classList.remove("is-drop-before", "is-drop-after");
  });
  row.addEventListener("drop", (event) => {
    const moved = Number(event.dataTransfer.getData(type));
    if (!Number.isSafeInteger(moved)) return;
    event.preventDefault();
    const after = row.classList.contains("is-drop-after");
    clear();
    let before = page.id;
    if (after) {
      const next = row.nextElementSibling?.closest(".page-entry[data-page-id]");
      before = next ? Number(next.dataset.pageId) : null;
    }
    if (before === moved) return;
    actions.pages.move(moved, before);
  });
}

function outlinePanel(state, actions) {
  const list = element("div", "outline-list");
  const unique = new Map();
  for (const item of state.snapshot.outline || []) {
    if (!unique.has(item.id)) unique.set(item.id, item);
  }
  const children = new Map();
  for (const item of unique.values()) {
    const key = item.parent_id ?? 0;
    if (!children.has(key)) children.set(key, []);
    children.get(key).push(item);
  }
  for (const page of state.snapshot.layout.pages) {
    const root = unique.get(page.id) || {
      id: page.id,
      parent_id: null,
      page_id: page.id,
      kind: "page",
      label: page.name,
    };
    list.append(outlineRow(state, actions, root, children, 0, new Set()));
  }
  return list;
}

function outlineRow(state, actions, item, children, depth, seen) {
  const fragment = document.createDocumentFragment();
  if (seen.has(item.id)) return fragment;
  seen.add(item.id);
  const active = item.id === state.selectedObjectId ||
    item.id === state.currentPageId;
  const row = element(
    "div",
    `outline-row outline-row--${item.kind}${active ? " is-active" : ""}`,
  );
  row.dataset.outlineId = String(item.id);
  row.style.setProperty("--depth", String(depth));
  const button = element("button", "outline-row-select");
  button.type = "button";
  button.append(element("span", `outline-glyph outline-glyph--${item.kind}`));
  const label = element("span", "outline-label");
  label.textContent = item.label || item.kind;
  button.append(label);
  button.addEventListener("click", () => {
    if (item.kind === "page") actions.selectPage(item.page_id);
    else actions.selectObject(item.id, item.page_id);
  });
  row.append(button);
  if (item.kind !== "page" && actions.objectLocks?.canLock(item.id)) {
    row.append(outlineLockButton(item, actions.objectLocks));
  }
  fragment.append(row);
  for (const child of children.get(item.id) || []) {
    fragment.append(
      outlineRow(state, actions, child, children, depth + 1, seen),
    );
  }
  return fragment;
}

function outlineLockButton(item, objectLocks) {
  const button = element("button", "outline-lock");
  button.type = "button";
  updateOutlineLockButton(button, item.label, objectLocks.isLocked(item.id));
  button.append(element("span", "object-lock-icon"));
  button.addEventListener("click", () => objectLocks.toggle(item.id));
  return button;
}

function updateOutlineLockButton(button, label, locked) {
  button.classList.toggle("is-locked", locked);
  button.title = `${locked ? "Unlock" : "Lock"} ${label}`;
  button.setAttribute("aria-label", button.title);
  button.setAttribute("aria-pressed", String(locked));
}

function sameSidebarModel(view, previous, current) {
  if (!previous || !current) return false;
  if (view === "pages") {
    return sameItems(
      previous.layout?.pages,
      current.layout?.pages,
      (page) => [page.id, page.index, page.name],
    );
  }
  return sameItems(
    previous.outline,
    current.outline,
    (item) => [
      item.id,
      item.parent_id,
      item.page_id,
      item.kind,
      item.label,
    ],
  ) && sameItems(
    previous.editing,
    current.editing,
    (target) => [
      target.node_id,
      target.page_id,
      target.page_index,
      target.page_name,
      target.binding,
      target.binding_required,
      target.path,
    ],
  );
}

function sameItems(before = [], after = [], project) {
  if (before.length !== after.length) return false;
  return before.every((item, index) => {
    const left = project(item);
    const right = project(after[index]);
    return left.length === right.length &&
      left.every((value, field) => value === right[field]);
  });
}
