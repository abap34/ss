import { setAttributes, setRect, svgElement } from "./dom.js";
import {
  anchorSegment,
  constraintGeometry,
  frameByNode,
  signed,
} from "./geometry.js";

/**
 * Draws the relations of a placement. With `editOffset`, each offset label is
 * a control that asks to edit its relation's offset.
 */
export function renderConstraints(snapshot, page, objectId, resolveFrame, editOffset = null) {
  const group = svgElement("g", "constraint-layer");
  const references = new Set();
  for (
    const relation of snapshot.layout.relations.filter((item) =>
      item.target?.node_id === objectId
    )
  ) {
    const sourceFrame = relation.source.type === "page"
      ? { x: 0, y: 0, width: page.width, height: page.height }
      : resolveFrame?.(relation.source.node_id) ??
        frameByNode(snapshot, page, relation.source.node_id);
    const targetFrame = resolveFrame?.(relation.target.node_id) ??
      frameByNode(snapshot, page, relation.target.node_id);
    if (!sourceFrame || !targetFrame) continue;
    if (relation.source.type !== "page" &&
        relation.source.node_id !== objectId &&
        !references.has(relation.source.node_id)) {
      references.add(relation.source.node_id);
      const reference = svgElement("rect", "constraint-reference");
      reference.dataset.objectId = String(relation.source.node_id);
      setRect(reference, sourceFrame);
      group.append(reference);
    }
    const sourceSegment = anchorSegment(sourceFrame, relation.source.anchor);
    const targetSegment = anchorSegment(targetFrame, relation.target.anchor);
    const geometry = constraintGeometry(
      sourceSegment,
      targetSegment,
      relation.axis,
    );
    const sourceKind = relation.source.type === "page" ? "page" : "object";
    const relationGroup = svgElement(
      "g",
      `constraint constraint--${sourceKind}${
        relation.kind === "fallback" ? " constraint--fallback" : ""
      }`,
    );
    relationGroup.append(
      segmentLine(
        geometry.source,
        "constraint-anchor constraint-anchor--source",
      ),
    );
    relationGroup.append(
      segmentLine(
        geometry.target,
        "constraint-anchor constraint-anchor--target",
      ),
    );
    const connector = svgElement("line", "constraint-connector");
    setAttributes(connector, {
      x1: geometry.connector.x1,
      y1: geometry.connector.y1,
      x2: geometry.connector.x2,
      y2: geometry.connector.y2,
    });
    relationGroup.append(connector);
    const label = svgElement("text", "constraint-offset");
    setAttributes(label, {
      x: geometry.label.x,
      y: geometry.label.y,
    });
    label.textContent = signed(relation.offset);
    if (editOffset) {
      label.classList.add("constraint-offset--editable");
      label.setAttribute("role", "button");
      label.setAttribute("tabindex", "0");
      label.setAttribute("aria-label", `Edit offset of ${relation.expression}`);
      label.addEventListener("pointerdown", (event) => event.stopPropagation());
      label.addEventListener("click", (event) => {
        event.stopPropagation();
        editOffset(relation, label);
      });
      label.addEventListener("keydown", (event) => {
        if (event.key !== "Enter" && event.key !== " ") return;
        event.preventDefault();
        editOffset(relation, label);
      });
    }
    relationGroup.append(label);
    group.append(relationGroup);
  }
  return group;
}

function segmentLine(value, className) {
  const line = svgElement("line", className);
  setAttributes(line, value);
  return line;
}
