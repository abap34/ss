import { element } from "./dom.js";
import { toolIcon } from "./tool-icons.js";
import { editingTargetByNode, editingTargetKey } from "./editing-target.js";
import { separator, styleControls } from "./style-controls.js";
import { problemsWithin, worstSeverity } from "./problems.js";

// The selection bar, in the order the actions are used: Open in Editor, the
// style controls of a shape or line, then the constraints, the lock, and the
// layout problems. Panels open from the bar one at a time. Geometry has no
// fields here; placements move and resize on the page.
export function renderObjectSheet(state, object, actions) {
  const target = editingTargetByNode(state.snapshot, object.id);
  const selectionKey = JSON.stringify([
    state.snapshot.entry_path,
    target ? editingTargetKey(target) : object.id,
  ]);
  if (state.objectSheetSelection !== selectionKey) {
    state.objectSheetSelection = selectionKey;
    state.objectSheetSections = {};
  }
  const shapeTarget = actions.shape?.styleTarget(object.id);
  const locked = actions.objectLocks?.isLocked(object.id) || false;
  const name = object.name || `Placement ${object.id}`;
  const sheet = element("section", "object-sheet");
  sheet.dataset.objectId = String(object.id);
  sheet.setAttribute("aria-label", `Actions for ${name}`);
  const bar = element("div", "sheet-heading");
  bar.setAttribute("role", "toolbar");
  bar.setAttribute("aria-label", `Actions for ${name}`);
  const sections = [];
  // Groups of actions, in bar order, with a separator between groups.
  const groups = [];

  if (object.location?.path) {
    const source = iconButton("Open in Editor", toolIcon("source"), "sheet-source-button");
    source.addEventListener("click", () => actions.revealSource(object));
    groups.push([source]);
  }

  if (shapeTarget && actions.shape.canEdit(shapeTarget)) {
    const { items, panels } = styleControls(targetStyle(shapeTarget), {
      disabled: locked,
      lockEditable: true,
      change: (next) => applyTargetStyle(actions.shape, shapeTarget, next),
    });
    for (const { key, button, panel } of panels) {
      sections.push(bindSection(state, object, key, button, panel, actions.detailsChanged));
    }
    if (locked) {
      for (const item of items) item.title = "Unlock the placement to edit its style.";
    }
    groups.push(items);
  }

  const layout = [];
  groups.push(layout);
  const values = state.snapshot.layout.relations.filter((relation) =>
    relation.target?.node_id === object.id
  );
  const constraints = element("button", "sheet-action constraint-count");
  constraints.type = "button";
  constraints.title = values.length === 0
    ? "Positioned by automatic layout"
    : `${values.length} constraint${values.length === 1 ? "" : "s"}`;
  constraints.setAttribute("aria-label", "Constraints");
  constraints.append(toolIcon("constraints"));
  if (values.length > 0) {
    const count = element("span", "pick-value");
    count.textContent = String(values.length);
    constraints.append(count);
  }
  const constraintPanel = element("div", "sheet-panel constraint-panel");
  constraintPanel.append(relations(state, object, values, () => {
    constraints.click();
    constraints.focus();
  }));
  sections.push(bindSection(
    state, object, "constraints", constraints, constraintPanel, actions.detailsChanged,
  ));
  layout.push(constraints);

  if (actions.objectLocks?.canLock(object.id)) {
    layout.push(objectLockButton(object, actions.objectLocks));
  }

  const problems = problemsWithin(state.snapshot, state.problems || new Map(), object.id);
  if (problems.length > 0) {
    const severity = worstSeverity(problems);
    const button = element("button", `sheet-action problem-count problem-count--${severity}`);
    button.type = "button";
    button.title = `${problems.length} layout problem${problems.length === 1 ? "" : "s"}`;
    button.setAttribute("aria-label", "Layout problems");
    const count = element("span", "pick-value");
    count.textContent = String(problems.length);
    button.append(toolIcon("alert"), count);
    const panel = element("div", "sheet-panel problem-panel");
    const title = element("h2");
    title.textContent = "Layout problems";
    const list = element("ul", "problem-list");
    for (const problem of problems) {
      const item = element("li", `problem problem--${problem.severity}`);
      const code = element("strong");
      code.textContent = problem.code;
      const message = element("span");
      message.textContent = problem.message;
      item.append(code, message);
      list.append(item);
    }
    panel.append(title, list);
    sections.push(bindSection(state, object, "problems", button, panel, actions.detailsChanged));
    layout.push(button);
  }

  for (const [index, group] of groups.filter((items) => items.length > 0).entries()) {
    if (index > 0) bar.append(separator());
    bar.append(...group);
  }

  sheet.addEventListener("keydown", (event) => {
    if (event.key !== "Escape") return;
    const open = sections.find(({ panel }) => !panel.hidden);
    if (!open) return;
    event.preventDefault();
    event.stopPropagation();
    open.button.click();
    open.button.focus();
  });
  sheet.append(bar, ...sections.map((section) => section.panel));
  return sheet;
}

export function syncObjectSheetLocks(sheet, objectLocks) {
  const locked = objectLocks.isLocked(Number(sheet.dataset.objectId));
  const button = sheet.querySelector(".object-lock-button");
  if (button) updateObjectLockButton(button, locked);
  for (const control of sheet.querySelectorAll("[data-lock-editable]")) {
    control.disabled = locked || control.dataset.lockEditable !== "true";
  }
}

function targetStyle(target) {
  return {
    line: target.kind === "line",
    fill: { ...target.fill },
    stroke: { ...target.stroke },
    arrowStart: Boolean(target.arrow_start),
    arrowEnd: Boolean(target.arrow_end),
  };
}

function applyTargetStyle(shape, target, next) {
  if (target.kind === "line") {
    shape.editStyle(target, {
      stroke: { ...next.stroke, enabled: true },
      arrowStart: next.arrowStart,
      arrowEnd: next.arrowEnd,
    });
    return;
  }
  if (!next.fill.enabled && !next.stroke.enabled) return;
  shape.editStyle(target, { fill: { ...next.fill }, stroke: { ...next.stroke } });
}

// One panel per bar button; opening one closes the others.
function bindSection(state, object, key, button, panel, changed) {
  const sections = state.objectSheetSections ??= {};
  panel.id = `object-${object.id}-${key}`;
  panel.dataset.section = key;
  panel.hidden = !sections[key];
  button.setAttribute("aria-controls", panel.id);
  button.setAttribute("aria-expanded", String(!panel.hidden));
  button.addEventListener("click", () => {
    const open = panel.hidden;
    const sheet = button.closest(".object-sheet");
    for (const other of sheet.querySelectorAll('.sheet-heading [aria-expanded="true"]')) {
      if (other !== button) other.click();
    }
    sections[key] = open;
    panel.hidden = !open;
    button.setAttribute("aria-expanded", String(open));
    changed?.();
  });
  return { button, panel };
}

function iconButton(label, icon, className) {
  const button = element("button", `sheet-action ${className}`);
  button.type = "button";
  button.title = label;
  button.setAttribute("aria-label", label);
  button.append(icon);
  return button;
}

function objectLockButton(object, objectLocks) {
  const button = element("button", "sheet-action object-lock-button");
  button.type = "button";
  updateObjectLockButton(button, objectLocks.isLocked(object.id));
  button.addEventListener("click", () => objectLocks.toggle(object.id));
  return button;
}

function updateObjectLockButton(button, locked) {
  if (button.getAttribute("aria-pressed") === String(locked)) return;
  button.title = locked ? "Unlock placement" : "Lock placement";
  button.setAttribute("aria-label", button.title);
  button.setAttribute("aria-pressed", String(locked));
  button.classList.toggle("is-locked", locked);
  button.replaceChildren(toolIcon(locked ? "lock" : "unlock"));
}

function relations(state, object, values, close) {
  const container = element("div", "relation-details");
  const heading = element("div", "relation-heading");
  const title = element("h2");
  title.textContent = "Constraints";
  const mode = element("span", "relative-adjustment-status");
  mode.setAttribute("role", "status");
  const key = element("kbd");
  key.textContent = "⇧";
  mode.append(key, document.createTextNode("Adjusting"));
  mode.title = "Shift: adjust constraint offsets";
  const closeButton = iconButton("Close details", toolIcon("close"), "close-button");
  closeButton.addEventListener("click", close);
  heading.append(title, mode, closeButton);
  container.append(heading);
  if (values.length === 0) {
    const automatic = element("p", "automatic-layout");
    automatic.textContent = "Positioned by automatic layout";
    container.append(automatic);
    return container;
  }
  const page = state.snapshot.layout.pages.find((candidate) =>
    candidate.id === object.page_id
  );
  for (const relation of values) {
    container.append(relationRow(relation, page, state.snapshot.entry_path));
  }
  return container;
}

function relationRow(relation, page, entryPath) {
  const fallback = relation.kind === "fallback";
  const row = element(
    "div",
    `relation-row${fallback ? " relation-row--fallback" : ""}`,
  );
  const constraintKind = relation.source.type === "page"
    ? "absolute"
    : "relative";
  const icon = element("i", `relation-icon relation-icon--${constraintKind}`);
  icon.title = constraintKind === "absolute"
    ? "Absolute constraint"
    : "Relative constraint";
  icon.setAttribute("aria-label", icon.title);
  if (constraintKind === "absolute") setPageIconRatio(icon, page);
  const copy = element("div", "relation-copy");
  const expression = element("code");
  expression.textContent = relation.expression;
  copy.append(expression);
  if (relation.location?.path) {
    const source = element("small", "relation-source");
    source.textContent = sourceLabel(relation.location, entryPath);
    source.title = `${relation.location.path}:${relation.location.line}:${relation.location.column}`;
    copy.append(source);
  }
  row.append(icon, copy);
  if (fallback) {
    const badge = element("small", "relation-kind");
    badge.textContent = "Fallback";
    row.append(badge);
  }
  return row;
}

function sourceLabel(location, entryPath) {
  const normalizedPath = location.path.replaceAll("\\", "/");
  const normalizedEntry = (entryPath || "").replaceAll("\\", "/");
  const directoryEnd = normalizedEntry.lastIndexOf("/");
  const directory = directoryEnd >= 0
    ? normalizedEntry.slice(0, directoryEnd + 1)
    : "";
  const displayPath = directory && normalizedPath.startsWith(directory)
    ? normalizedPath.slice(directory.length)
    : normalizedPath.split("/").pop() || normalizedPath;
  return `${displayPath}:${location.line}`;
}

function setPageIconRatio(icon, page) {
  const ratio = page?.width > 0 && page?.height > 0
    ? page.width / page.height
    : 16 / 9;
  const width = Math.min(20, 11 * ratio);
  const height = width / ratio;
  icon.style.setProperty("--page-width", `${width}px`);
  icon.style.setProperty("--page-height", `${height}px`);
  icon.style.setProperty("--page-left", `${(22 - width) / 2}px`);
  icon.style.setProperty(
    "--arrow-width",
    `${Math.min(width, Math.max(1.5, width * 0.74))}px`,
  );
}

export function sourceButton(object, revealSource) {
  const source = element("button", "source-button");
  source.type = "button";
  source.append(editorIcon(), document.createTextNode("Open in Editor"));
  source.addEventListener("click", () => revealSource(object));
  return source;
}

function editorIcon() {
  const icon = toolIcon("source");
  icon.classList.add("source-icon");
  return icon;
}
