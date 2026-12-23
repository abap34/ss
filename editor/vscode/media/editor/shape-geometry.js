// Shapes on the canvas: the bounds and ends a pointer gives them, and how they are drawn.

import { setRect } from "./dom.js";

const minimumPlacementLength = 4;
const minimumResizedShapeExtent = 4;
const defaultLineLength = 160;
const lineSnapAngle = Math.PI / 12;
const lineArrowMinimumSize = 8;
const lineArrowStrokeScale = 4;
const lineArrowInsetRatio = 0.72;
const lineArrowHalfHeightRatio = 0.45;
const defaultLineStrokeWidth = 1.6;

export function resizedBounds(original, direction, point, page) {
  let left = original.x;
  let right = original.x + original.width;
  let top = original.y;
  let bottom = original.y + original.height;
  if (direction.includes("left")) {
    left = Math.min(right - minimumResizedShapeExtent, point.x);
  }
  if (direction.includes("right")) {
    right = Math.max(left + minimumResizedShapeExtent, point.x);
  }
  if (direction.includes("top")) {
    top = Math.min(bottom - minimumResizedShapeExtent, point.y);
  }
  if (direction.includes("bottom")) {
    bottom = Math.max(top + minimumResizedShapeExtent, point.y);
  }
  left = Math.max(0, left);
  top = Math.max(0, top);
  right = Math.min(page.width, right);
  bottom = Math.min(page.height, bottom);
  return {
    x: left,
    y: top,
    width: right - left,
    height: bottom - top,
  };
}

export function snapLineEnd(start, current, page) {
  const dx = current.x - start.x;
  const dy = current.y - start.y;
  const length = Math.hypot(dx, dy);
  if (length === 0) return current;
  const angle = Math.round(Math.atan2(dy, dx) / lineSnapAngle) * lineSnapAngle;
  const vector = { x: Math.cos(angle) * length, y: Math.sin(angle) * length };
  const scale = Math.min(1, vectorBoundaryScale(start, vector, page));
  return {
    x: start.x + vector.x * scale,
    y: start.y + vector.y * scale,
  };
}

function vectorBoundaryScale(start, vector, page) {
  let scale = Infinity;
  if (vector.x > 0) scale = Math.min(scale, (page.width - start.x) / vector.x);
  else if (vector.x < 0) scale = Math.min(scale, -start.x / vector.x);
  if (vector.y > 0) scale = Math.min(scale, (page.height - start.y) / vector.y);
  else if (vector.y < 0) scale = Math.min(scale, -start.y / vector.y);
  return Number.isFinite(scale) ? Math.max(0, scale) : 1;
}

export function lineGeometry(start, end, page) {
  if (Math.hypot(end.x - start.x, end.y - start.y) >= minimumPlacementLength) {
    return { start: { ...start }, end: { ...end } };
  }
  const availableRight = page.width - start.x;
  const availableLeft = start.x;
  const direction = availableRight >= defaultLineLength ||
      availableRight >= availableLeft
    ? 1
    : -1;
  const available = direction > 0 ? availableRight : availableLeft;
  const offset = direction * Math.min(defaultLineLength, available);
  return {
    start: { ...start },
    end: { x: start.x + offset, y: start.y },
  };
}

export function shapeBounds(start, current, kind, page) {
  const bounds = placementBounds(start, current, kind);
  if (bounds.width >= minimumPlacementLength &&
      bounds.height >= minimumPlacementLength) return bounds;
  return defaultBounds(start, page, kind);
}

export function placementBounds(start, current, kind) {
  const dx = current.x - start.x;
  const dy = current.y - start.y;
  if (kind === "circle") {
    const size = Math.min(Math.abs(dx), Math.abs(dy));
    return {
      x: dx < 0 ? start.x - size : start.x,
      y: dy < 0 ? start.y - size : start.y,
      width: size,
      height: size,
    };
  }
  return {
    x: Math.min(start.x, current.x),
    y: Math.min(start.y, current.y),
    width: Math.abs(dx),
    height: Math.abs(dy),
  };
}

function defaultBounds(point, page, kind) {
  const size = kind === "icon"
    ? { width: 72, height: 72 }
    : kind === "circle"
    ? { width: 120, height: 120 }
    : kind === "arrow"
    ? { width: 170, height: 90 }
    : kind === "speech_bubble"
    ? { width: 180, height: 120 }
    : { width: 160, height: 100 };
  return {
    x: Math.min(page.width - size.width, Math.max(0, point.x - size.width / 2)),
    y: Math.min(page.height - size.height, Math.max(0, point.y - size.height / 2)),
    ...size,
  };
}

function arrowPoints(bounds) {
  const x = bounds.x;
  const y = bounds.y;
  const width = bounds.width;
  const height = bounds.height;
  return [
    [x, y + height * 0.25],
    [x + width * 0.66, y + height * 0.25],
    [x + width * 0.66, y],
    [x + width, y + height * 0.5],
    [x + width * 0.66, y + height],
    [x + width * 0.66, y + height * 0.75],
    [x, y + height * 0.75],
  ].map((point) => point.join(",")).join(" ");
}

function speechBubblePath(bounds) {
  const x = bounds.x;
  const y = bounds.y;
  const width = bounds.width;
  const height = bounds.height;
  return [
    `M ${x + width * 0.12} ${y + height * 0.05}`,
    `L ${x + width * 0.88} ${y + height * 0.05}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.98} ${y + height * 0.15}`,
    `L ${x + width * 0.98} ${y + height * 0.68}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.88} ${y + height * 0.78}`,
    `L ${x + width * 0.48} ${y + height * 0.78}`,
    `L ${x + width * 0.28} ${y + height * 0.98}`,
    `L ${x + width * 0.31} ${y + height * 0.78}`,
    `L ${x + width * 0.12} ${y + height * 0.78}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.02} ${y + height * 0.68}`,
    `L ${x + width * 0.02} ${y + height * 0.15}`,
    `A ${width * 0.1} ${height * 0.1} 0 0 1 ${x + width * 0.12} ${y + height * 0.05}`,
    "Z",
  ].join(" ");
}

export function setShapeGeometry(shape, kind, geometry) {
  if (isLineKind(kind)) {
    setLineShape(shape, geometry.start, geometry.end, {
      route: kind === "elbow_line" ? "elbow" : geometry.route,
      arrow_start: geometry.arrow_start ?? geometry.arrowStart,
      arrow_end: geometry.arrow_end ?? geometry.arrowEnd,
      stroke: geometry.stroke,
    });
    return;
  }
  const bounds = geometry.bounds;
  if (kind === "icon" || kind === "image") {
    setRect(shape, bounds);
  } else if (kind === "circle") {
    shape.setAttribute("cx", String(bounds.x + bounds.width / 2));
    shape.setAttribute("cy", String(bounds.y + bounds.height / 2));
    shape.setAttribute("rx", String(bounds.width / 2));
    shape.setAttribute("ry", String(bounds.height / 2));
  } else if (kind === "arrow") {
    shape.setAttribute("points", arrowPoints(bounds));
  } else if (kind === "speech_bubble") {
    shape.setAttribute("d", speechBubblePath(bounds));
  } else {
    setRect(shape, bounds);
  }
}

export function setLineShape(path, start, end, style = {}) {
  path.setAttribute("d", linePathData(start, end, style));
  path.setAttribute("fill", "none");
}

export function setCirclePoint(circle, point) {
  circle.setAttribute("cx", String(point.x));
  circle.setAttribute("cy", String(point.y));
}

export function applyShapeStyle(shape, kind, style) {
  if (isLineKind(kind)) {
    shape.style.fill = "none";
  } else {
    shape.style.fill = style.fill.enabled ? style.fill.color : "none";
    shape.style.fillOpacity = String(style.fill.opacity);
  }
  shape.style.stroke = isLineKind(kind) || style.stroke.enabled
    ? style.stroke.color
    : "none";
  shape.style.strokeWidth = String(style.stroke.width);
  applyStrokeStyle(shape, style.stroke);
}

export function applyIconPreview(image, svg, color) {
  if (!svg) return;
  const source = svg.split("currentColor").join(color);
  image.setAttribute("href", `data:image/svg+xml,${encodeURIComponent(source)}`);
}

export function lineTargetSegment(frame, target) {
  return {
    start: {
      x: frame.x + target.start.x * frame.width,
      y: frame.y + target.start.y * frame.height,
    },
    end: {
      x: frame.x + target.end.x * frame.width,
      y: frame.y + target.end.y * frame.height,
    },
  };
}

function linePathData(start, end, style) {
  const elbow = style.route === "elbow";
  const bend = elbow ? { x: end.x, y: start.y } : null;
  const points = bend && pointsDiffer(start, bend) && pointsDiffer(bend, end)
    ? [start, bend, end]
    : [start, end];
  const commands = [`M ${start.x} ${start.y}`];
  for (const point of points.slice(1)) commands.push(`L ${point.x} ${point.y}`);
  const arrowSize = Math.max(
    lineArrowMinimumSize,
    Number(style.stroke?.width || defaultLineStrokeWidth) * lineArrowStrokeScale,
  );
  if (style.arrow_start && points.length > 1) {
    commands.push(arrowHeadPath(points[0], points[1], arrowSize));
  }
  if (style.arrow_end && points.length > 1) {
    commands.push(arrowHeadPath(points.at(-1), points.at(-2), arrowSize));
  }
  return commands.join(" ");
}

function arrowHeadPath(tip, tangent, size) {
  const dx = tip.x - tangent.x;
  const dy = tip.y - tangent.y;
  const length = Math.hypot(dx, dy) || 1;
  const ux = dx / length;
  const uy = dy / length;
  const px = -uy;
  const py = ux;
  const inset = size * lineArrowInsetRatio;
  const halfHeight = size * lineArrowHalfHeightRatio;
  const baseX = tip.x - ux * inset;
  const baseY = tip.y - uy * inset;
  return `M ${baseX + px * halfHeight} ${baseY + py * halfHeight} ` +
    `L ${tip.x} ${tip.y} ` +
    `L ${baseX - px * halfHeight} ${baseY - py * halfHeight}`;
}

function pointsDiffer(left, right) {
  return left.x !== right.x || left.y !== right.y;
}

export function isLineKind(kind) {
  return kind === "line" || kind === "elbow_line";
}

function applyStrokeStyle(shape, stroke) {
  shape.style.strokeLinecap = stroke.style === "dotted" ||
      stroke.style === "dash_dot"
    ? "round"
    : "butt";
  if (stroke.style === "dashed") {
    shape.style.strokeDasharray = "8 5";
  } else if (stroke.style === "dotted") {
    shape.style.strokeDasharray = `${stroke.width} 4`;
  } else if (stroke.style === "dash_dot") {
    shape.style.strokeDasharray = `8 4 ${stroke.width} 4`;
  } else {
    shape.style.strokeDasharray = "none";
  }
}
