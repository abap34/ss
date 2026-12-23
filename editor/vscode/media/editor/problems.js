import { formatNumber } from "./geometry.js";
import { subtreeNodeIds } from "./snapshot.js";

// Layout problems of placements: the snapshot's layout diagnostics (overflow,
// a frame too small for its content) and the constraints the solver could
// not satisfy, keyed by the placement they concern.

const overflowTolerance = 0.01;

/**
 * @typedef {{ code: string, severity: "warning" | "error", message: string }} Problem
 */

/** The problems of each placement, by node id. */
export function problemsByNode(snapshot) {
  const problems = new Map();
  const add = (nodeId, problem) => {
    if (!Number.isSafeInteger(nodeId)) return;
    const list = problems.get(nodeId);
    if (list) list.push(problem);
    else problems.set(nodeId, [problem]);
  };
  for (const problem of snapshot?.layout.problems || []) {
    add(problem.node_id, {
      code: problem.code,
      severity: problem.severity === "error" ? "error" : "warning",
      message: problemMessage(problem),
    });
  }
  for (const failure of snapshot?.layout.failures || []) {
    add(failure?.constraint?.target?.node_id, {
      code: failure.code,
      severity: "error",
      message: failure.message || failure.code,
    });
  }
  return problems;
}

/** The problems of a placement and of everything it contains. */
export function problemsWithin(snapshot, problems, nodeId) {
  return subtreeNodeIds(snapshot, nodeId).flatMap((id) => problems.get(id) || []);
}

/** The problems of each page's placements, by page id. */
export function problemsByPage(snapshot, problems) {
  const pages = new Map();
  for (const object of snapshot?.layout.objects || []) {
    const list = problems.get(object.id);
    if (!list?.length) continue;
    pages.set(object.page_id, [...(pages.get(object.page_id) || []), ...list]);
  }
  return pages;
}

/** The worse severity among problems. */
export function worstSeverity(problems) {
  return problems.some((problem) => problem.severity === "error") ? "error" : "warning";
}

function problemMessage(problem) {
  if (problem.code === "PageOverflow") {
    const sides = [
      ["left", problem.overflow_left],
      ["right", problem.overflow_right],
      ["above", problem.overflow_top],
      ["below", problem.overflow_bottom],
    ].filter(([, amount]) => amount > overflowTolerance)
      .map(([side, amount]) => `${formatNumber(amount)}pt ${side}`);
    return sides.length ? `Extends past the page: ${sides.join(", ")}.` : "Extends past the page.";
  }
  if (problem.code === "FrameTooSmall") {
    return `The frame is ${size(problem.frame_width, problem.frame_height)}, ` +
      `but its content needs ${size(problem.required_width, problem.required_height)}.`;
  }
  return problem.message || problem.code;
}

function size(width, height) {
  return `${formatNumber(width)} × ${formatNumber(height)}pt`;
}
