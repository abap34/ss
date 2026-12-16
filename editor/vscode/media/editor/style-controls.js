import { element } from "./dom.js";
import { formatNumber } from "./geometry.js";
import { toolIcon } from "./tool-icons.js";

// Quick colors offered before the custom color field. They are slide
// colors, not editor chrome.
export const paletteColors = Object.freeze([
  "#1f2937", "#475569", "#94a3b8", "#e5e7eb", "#ffffff",
  "#1e3a8a", "#2563eb", "#0891b2", "#16a34a", "#ca8a04", "#dc2626",
]);

export const strokeStyles = Object.freeze([
  { value: "solid", label: "Solid" },
  { value: "dashed", label: "Dashed" },
  { value: "dotted", label: "Dotted" },
  { value: "dash_dot", label: "Dash-dot" },
]);

/**
 * Style controls of a shape or a line: compact buttons for a selection bar and
 * the panels some of them open.
 *
 * `style` is `{ line, fill, stroke, arrowStart, arrowEnd }`, where `fill` and
 * `stroke` follow the snapshot's shape style (`fill.paint` names a theme
 * paint the editor shows by its first color). Every edit calls
 * `options.change` with the whole next style.
 *
 * Returns `{ items, panels }`. Each panel entry is `{ key, button, panel }`;
 * the caller decides how panels open and close.
 */
export function styleControls(style, options) {
  const disabled = Boolean(options.disabled);
  const line = Boolean(style.line);
  const change = (update) => options.change({
    ...style,
    ...update,
    fill: { ...style.fill, ...(update.fill || {}) },
    stroke: { ...style.stroke, ...(update.stroke || {}) },
  });
  const items = [];
  const panels = [];

  if (!line) {
    const fill = pickButton("Fill", "fill-pick", fillTitle(style.fill));
    fill.append(swatch(style.fill, "fill"));
    panels.push({ key: "fill", button: fill, panel: paintPanel({
      label: "Fill",
      paint: style.fill,
      none: { label: "No fill", allowed: style.stroke.enabled },
      colorLabel: "Fill color",
      number: {
        label: "Opacity",
        value: Math.round(style.fill.opacity * 100),
        min: 0, max: 100, step: 5, suffix: "%",
        change: (value) => change({ fill: { opacity: value / 100 } }),
      },
      choose: (color) => change({ fill: { enabled: true, color } }),
      clear: () => change({ fill: { enabled: false } }),
    }) });
    items.push(fill);
  }

  const strokeLabel = line ? "Line color" : "Stroke";
  const stroke = pickButton(strokeLabel, "stroke-pick", strokeTitle(style.stroke, line));
  stroke.append(swatch(style.stroke, "stroke"));
  const width = element("span", "pick-value");
  width.textContent = style.stroke.enabled || line ? formatNumber(style.stroke.width) : "";
  stroke.append(width);
  panels.push({ key: "stroke", button: stroke, panel: paintPanel({
    label: strokeLabel,
    paint: { ...style.stroke, enabled: line || style.stroke.enabled, paint: "solid" },
    none: line ? null : { label: "No stroke", allowed: style.fill.enabled },
    colorLabel: line ? "Line color" : "Stroke color",
    number: {
      label: line ? "Line weight" : "Stroke width",
      value: style.stroke.width,
      min: 0.1, max: 24, step: 0.1, suffix: "pt",
      change: (value) => change({ stroke: { width: value } }),
    },
    choose: (color) => change({ stroke: { enabled: true, color } }),
    clear: () => change({ stroke: { enabled: false } }),
  }) });
  items.push(stroke);

  const styleLabel = line ? "Line style" : "Stroke style";
  const dash = pickButton(styleLabel, "dash-pick",
    `${styleLabel}: ${strokeStyleLabel(style.stroke.style)}`);
  dash.append(strokeLine(style.stroke.style), chevron());
  panels.push({ key: "line", button: dash, panel: dashPanel(styleLabel, style.stroke.style,
    (value) => change({ stroke: { style: value } })) });
  items.push(dash);

  if (line) {
    items.push(
      toggleButton("Start arrow", "arrow-start", style.arrowStart,
        () => change({ arrowStart: !style.arrowStart })),
      toggleButton("End arrow", "arrow-end", style.arrowEnd,
        () => change({ arrowEnd: !style.arrowEnd })),
    );
  }

  const controls = [
    ...items,
    ...panels.flatMap(({ panel }) => [...panel.querySelectorAll("button, input")]),
  ];
  for (const control of controls) {
    if (options.lockEditable != null) {
      control.dataset.lockEditable = String(options.lockEditable &&
        control.dataset.allowed !== "false");
    }
    control.disabled = disabled || control.dataset.allowed === "false";
  }
  return { items, panels };
}

/** A color-only control (the icon color while placing icons). */
export function colorControls(label, color, change) {
  const button = pickButton(label, "fill-pick", `${label}: ${color.toUpperCase()}`);
  button.append(swatch({ enabled: true, color, opacity: 1 }, "fill"));
  const panel = paintPanel({
    label,
    paint: { enabled: true, color, opacity: 1, paint: "solid" },
    none: null,
    colorLabel: label,
    number: null,
    choose: change,
    clear: null,
  });
  return { items: [button], panels: [{ key: "color", button, panel }] };
}

export function separator() {
  const node = element("span", "bar-separator");
  node.setAttribute("aria-hidden", "true");
  return node;
}

export function strokeLine(style) {
  const sample = element("span", `stroke-line stroke-line--${style}`);
  sample.setAttribute("aria-hidden", "true");
  return sample;
}

function pickButton(label, className, title) {
  const button = element("button", `sheet-action style-pick ${className}`);
  button.type = "button";
  button.title = title;
  button.setAttribute("aria-label", label);
  return button;
}

function toggleButton(label, icon, pressed, click) {
  const button = element("button", "sheet-action");
  button.type = "button";
  button.title = label;
  button.setAttribute("aria-label", label);
  button.setAttribute("aria-pressed", String(Boolean(pressed)));
  button.append(toolIcon(icon));
  button.addEventListener("click", click);
  return button;
}

function swatch(paint, kind) {
  const node = element("span", `paint-swatch paint-swatch--${kind}`);
  node.setAttribute("aria-hidden", "true");
  if (!paint.enabled) {
    node.classList.add("paint-swatch--none");
    return node;
  }
  node.style.setProperty("--swatch-color", paint.color);
  if (kind === "fill" && paint.opacity != null && paint.opacity < 1) {
    node.style.setProperty("--swatch-opacity", String(paint.opacity));
  }
  if (themePaintName(paint)) node.classList.add("paint-swatch--theme");
  return node;
}

function paintPanel(options) {
  const panel = element("div", "sheet-panel paint-panel");
  panel.setAttribute("role", "group");
  panel.setAttribute("aria-label", options.label);
  const theme = themePaintName(options.paint);
  if (theme) {
    const row = element("div", "paint-theme");
    row.append(swatch(options.paint, "fill"));
    const name = element("span");
    name.textContent = `Theme ${theme}`;
    row.append(name);
    panel.append(row);
  }
  const swatches = element("div", "paint-swatches");
  if (options.none) {
    const none = element("button", "paint-choice paint-choice--none");
    none.type = "button";
    none.title = options.none.label;
    none.setAttribute("aria-label", options.none.label);
    none.setAttribute("aria-pressed", String(!options.paint.enabled));
    none.dataset.allowed = String(options.none.allowed || !options.paint.enabled);
    none.addEventListener("click", () => {
      if (options.paint.enabled) options.clear();
    });
    swatches.append(none);
  }
  const current = options.paint.enabled && !theme
    ? options.paint.color.toLowerCase()
    : null;
  for (const color of paletteColors) {
    const choice = element("button", "paint-choice");
    choice.type = "button";
    choice.title = color.toUpperCase();
    choice.setAttribute("aria-label", color.toUpperCase());
    choice.setAttribute("aria-pressed", String(current === color));
    choice.style.setProperty("--swatch-color", color);
    choice.addEventListener("click", () => options.choose(color));
    swatches.append(choice);
  }
  panel.append(swatches);

  const fields = element("div", "paint-fields");
  const custom = element("label", "paint-custom");
  const input = element("input");
  input.type = "color";
  input.value = options.paint.color;
  input.setAttribute("aria-label", options.colorLabel);
  input.addEventListener("change", () => options.choose(input.value));
  const hex = element("span", "paint-hex");
  hex.textContent = options.paint.color.toUpperCase();
  custom.append(input, hex);
  fields.append(custom);
  if (options.number) fields.append(numberField(options.number));
  panel.append(fields);
  return panel;
}

function numberField(options) {
  const field = element("label", "paint-number");
  const input = element("input");
  input.type = "number";
  input.value = String(options.value);
  input.min = String(options.min);
  input.max = String(options.max);
  input.step = String(options.step);
  input.setAttribute("aria-label", options.label);
  input.addEventListener("change", () => {
    const next = Number(input.value);
    if (Number.isFinite(next)) {
      options.change(Math.min(options.max, Math.max(options.min, next)));
    }
  });
  const suffix = element("span");
  suffix.textContent = options.suffix;
  field.append(input, suffix);
  return field;
}

function dashPanel(label, value, change) {
  const panel = element("div", "sheet-panel dash-panel");
  panel.setAttribute("role", "group");
  panel.setAttribute("aria-label", label);
  for (const style of strokeStyles) {
    const option = element("button", "dash-choice");
    option.type = "button";
    option.title = style.label;
    option.setAttribute("aria-label", style.label);
    option.setAttribute("aria-pressed", String(style.value === value));
    option.append(strokeLine(style.value));
    option.addEventListener("click", () => {
      if (style.value !== value) change(style.value);
    });
    panel.append(option);
  }
  return panel;
}

function chevron() {
  const icon = toolIcon("chevron");
  icon.classList.add("pick-chevron");
  return icon;
}

function fillTitle(fill) {
  if (!fill.enabled) return "Fill: none";
  const theme = themePaintName(fill);
  return theme ? `Fill: theme ${theme}` : `Fill: ${fill.color.toUpperCase()}`;
}

function strokeTitle(stroke, line) {
  const label = line ? "Line" : "Stroke";
  if (!stroke.enabled && !line) return `${label}: none`;
  return `${label}: ${stroke.color.toUpperCase()}, ${formatNumber(stroke.width)} pt`;
}

function strokeStyleLabel(value) {
  return strokeStyles.find((style) => style.value === value)?.label || "Solid";
}

// A fill the page theme gives, which the editor shows by its first color.
function themePaintName(paint) {
  if (!paint?.enabled) return null;
  switch (paint.paint) {
    case "linear": return "gradient";
    case "radial": return "gradient";
    case "pattern": return "pattern";
    default: return null;
  }
}
