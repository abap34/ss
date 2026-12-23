import { ShapeEditOperation, SourceEditMessage, SourceEditReply } from "./protocol";

/** What a canvas edit asks of the language server, and how the webview hears back. */
export interface SourceEdit {
  method: string;
  /** The parameters besides the document, the snapshot and the page. */
  params: object;
  reply:
    | { type: Exclude<SourceEditReply["type"], "shapeEditResult"> }
    | { type: "shapeEditResult"; operation: ShapeEditOperation };
  /** Names the edit in the log. */
  label: string;
  /** What the webview says when the server gives no reason. */
  failed: string;
  /** Edits in a row that share a key are undone together. */
  historyKey?: string;
  /**
   * Whether the preview is rebuilt even without automatic refresh: direct
   * manipulation needs the new editing model before its next edit.
   */
  reconciles: boolean;
}

export function sourceEdit(message: SourceEditMessage): SourceEdit {
  switch (message.type) {
    case "translate":
      return {
        method: "ss/layoutEdit",
        params: layoutEditParams(message, message.mode),
        reply: { type: "editResult" },
        label: "layout edit",
        failed: "The edit could not be applied.",
        historyKey: `move:${message.nodeId}`,
        reconciles: true,
      };
    case "resizeComponentWidth":
      return {
        method: "ss/layoutEdit",
        params: layoutEditParams(message, "width"),
        reply: { type: "componentWidthEditResult" },
        label: "component width edit",
        failed: "The component width could not be applied.",
        historyKey: `width:${message.nodeId}`,
        reconciles: true,
      };
    case "deleteComponent":
      return {
        method: "ss/deleteComponent",
        params: { node_id: message.nodeId },
        reply: { type: "componentDeleteResult" },
        label: "component deletion",
        failed: "The component could not be deleted.",
        reconciles: true,
      };
    case "editPage":
      return {
        method: "ss/pageEdit",
        params: {
          operation: message.operation,
          ...(message.beforePageId != null ? { before_page_id: message.beforePageId } : {}),
        },
        reply: { type: "pageEditResult" },
        label: "page edit",
        failed: "The page could not be changed in the source.",
        reconciles: true,
      };
    case "insertIcon":
      return {
        method: "ss/insertIcon",
        params: { source: message.source, bounds: message.bounds, color: message.color },
        reply: { type: "iconEditResult" },
        label: "icon insertion",
        failed: "The icon could not be inserted.",
        reconciles: false,
      };
    case "insertImage":
      return {
        method: "ss/insertImage",
        params: { source: message.source, bounds: message.bounds },
        reply: { type: "imageEditResult" },
        label: "image insertion",
        failed: "The image could not be inserted.",
        reconciles: false,
      };
    case "insertShape":
      return shapeEdit("insert", "ss/insertShape", {
        kind: message.kind,
        stroke: message.stroke,
        ...("start" in message
          ? { start: message.start, end: message.end, arrow_start: message.arrowStart, arrow_end: message.arrowEnd }
          : { bounds: message.bounds, fill: message.fill }),
      });
    case "editShapeStyle":
      return shapeEdit("style", "ss/shapeStyleEdit", {
        node_id: message.nodeId,
        stroke: message.stroke,
        ...(message.kind === "line"
          ? { arrow_start: message.arrowStart, arrow_end: message.arrowEnd }
          : { fill: message.fill }),
      });
    case "editLineGeometry":
      return shapeEdit("geometry", "ss/editLineGeometry", {
        node_id: message.nodeId,
        start: message.start,
        end: message.end,
      });
    case "editShapeBounds":
      return shapeEdit("resize", "ss/editShapeBounds", {
        node_id: message.nodeId,
        bounds: message.bounds,
      });
  }
}

function layoutEditParams(
  message: Extract<SourceEditMessage, { type: "translate" | "resizeComponentWidth" }>,
  mode: "absolute" | "relative" | "width",
): object {
  return {
    node_id: message.nodeId,
    mode,
    from_bounds: message.fromBounds,
    to_bounds: message.toBounds,
  };
}

function shapeEdit(
  operation: ShapeEditOperation,
  method: string,
  params: object,
): SourceEdit {
  return {
    method,
    params,
    reply: { type: "shapeEditResult", operation },
    label: "shape edit",
    failed: "The shape edit could not be applied.",
    reconciles: false,
  };
}
