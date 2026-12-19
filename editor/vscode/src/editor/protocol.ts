export interface EditorSnapshot {
  schema: 1;
  kind: "ss-editor-snapshot";
  snapshot_id: string;
  generation: number;
  entry_path: string;
  source_paths: string[];
  coordinate_space: CoordinateSpace;
  layout: LayoutData;
  display: DisplaySnapshot;
  outline: OutlineItem[];
  editing: EditingTarget[];
  page_editing: PageEditingCapability[];
  shape_editing: ShapeEditingCapability[];
  stale?: boolean;
  build_diagnostics?: BuildDiagnostic[];
}

export interface BuildDiagnostic {
  uri: string;
  range: {
    start: { line: number; character: number };
    end: { line: number; character: number };
  };
  code: string;
  message: string;
}

export interface CoordinateSpace {
  unit: "pt";
  origin: "page-top-left";
  x_axis: "right";
  y_axis: "down";
}

export interface LayoutData {
  pages: LayoutPage[];
  objects: LayoutObject[];
  relations: LayoutRelation[];
  failures: unknown[];
  /** Layout diagnostics of placements other than constraint failures. */
  problems: LayoutProblem[];
}

export interface LayoutProblem {
  code: string;
  severity: "warning" | "error";
  page_id: number;
  node_id: number;
  /** PageOverflow: how far the placement extends past each side. */
  overflow_left?: number;
  overflow_right?: number;
  overflow_top?: number;
  overflow_bottom?: number;
  /** FrameTooSmall: the frame and the size its content needs. */
  frame_width?: number;
  frame_height?: number;
  required_width?: number;
  required_height?: number;
  message?: string;
}

export interface LayoutPage {
  id: number;
  index: number;
  name: string;
  width: number;
  height: number;
  location?: SourceLocation | null;
}

export interface LayoutObject {
  id: number;
  page_id: number;
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
  group: boolean;
  location?: SourceLocation | null;
}

export interface LayoutRelation {
  index: number;
  kind: "explicit" | "fallback";
  axis: "horizontal" | "vertical";
  offset: number;
  expression: string;
  location?: SourceLocation | null;
  target: RelationEndpoint;
  source: RelationEndpoint;
}

export interface RelationEndpoint {
  type: "page" | "node";
  node_id?: number;
  label: string;
  anchor: Anchor;
}

export type Anchor = "left" | "right" | "top" | "bottom" | "center_x" | "center_y";

export interface AxisAlignment {
  anchor: Anchor;
  source_anchor: Anchor;
  /** The placement aligned to; the page when absent. */
  source_node_id?: number;
}

export interface SnapAlignment {
  horizontal?: AxisAlignment;
  vertical?: AxisAlignment;
}

export interface SourceLocation {
  path: string;
  line: number;
  column: number;
  start: number;
  end: number;
}

export interface PageSourceTarget {
  uri: string;
  start: number;
  version: number | null;
}

export type DisplaySnapshot = FullDisplaySnapshot | TranslationDisplayPatch;

export interface FullDisplaySnapshot {
  schema: 2;
  kind: "display";
  html: string;
  css: string;
  has_pdf: boolean;
  assets: DisplayAsset[];
  translations?: DisplayTranslation[];
}

export interface TranslationDisplayPatch {
  schema: 3;
  kind: "translation_patch";
  base_snapshot_id: string;
  translations: DisplayTranslation[];
}

export interface DisplayTranslation {
  node_id: number;
  x: number;
  y: number;
}

export interface DisplayAsset {
  kind: "font" | "raster" | "svg" | "pdf" | "latex_pdf";
  resource_id: string;
  digest: string;
  media_type: string;
  relative_path: string;
  path: string;
}

export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface Point {
  x: number;
  y: number;
}

export interface OutlineItem {
  id: number;
  parent_id: number | null;
  page_id: number;
  kind: "page" | "group" | "object";
  label: string;
}

export interface EditingTarget {
  node_id: number;
  page_id: number;
  page_index: number;
  page_name: string;
  binding: string;
  binding_required: boolean;
  minimum_width: number;
  statement_start: number;
  statement_end: number;
  path: string;
  page_start: number;
  page_end: number;
}

export interface PageEditingCapability {
  page_id: number;
  /** Where the page's declaration starts; the stages of a page share it. */
  declaration_start: number;
  path: string;
  insert_shapes: boolean;
  insert_icons: boolean;
  insert_images?: boolean;
}

export type IconStyle = "all" | "solid" | "regular" | "brands";

export interface IconCatalogEntry {
  id: string;
  name: string;
  style: Exclude<IconStyle, "all">;
  svg: string;
}

export interface IconCategory {
  id: string;
  label: string;
}

export interface IconCatalogResult {
  schema: 1;
  kind: "ss-icon-catalog";
  collection: string;
  version: string;
  query: string;
  style: IconStyle;
  category: string;
  offset: number;
  total_available: number;
  total_matches: number;
  has_more: boolean;
  categories: IconCategory[];
  icons: IconCatalogEntry[];
}

export interface ShapeFill {
  enabled: boolean;
  color: string;
  opacity: number;
}

export interface ShapeStroke {
  enabled: boolean;
  color: string;
  width: number;
  style: "solid" | "dashed" | "dotted" | "dash_dot";
}

export interface ShapeStyle {
  fill: ShapeFill;
  stroke: ShapeStroke;
}

interface ShapeEditingBase {
  node_id: number;
  page_id: number;
  binding: string;
}

export type ShapeEditingCapability =
  | ShapeEditingBase & ShapeStyle & {
    kind: "rectangle" | "circle" | "arrow" | "speech_bubble";
    resize: boolean;
  }
  | ShapeEditingBase & {
    kind: "line";
    route: "straight" | "elbow";
    start: Point;
    end: Point;
    arrow_start: boolean;
    arrow_end: boolean;
    stroke: ShapeStroke;
  };

export interface WorkspaceEditValue {
  changes?: Record<string, Array<{
    range: {
      start: { line: number; character: number };
      end: { line: number; character: number };
    };
    newText: string;
  }>>;
}

export interface LayoutEditResult {
  schema: 2;
  kind: "ss-edit-result";
  status: "ok" | "stale" | "unsupported" | "rejected";
  message?: string;
  workspace_edit?: WorkspaceEditValue;
}

/** The object an insertion or a shape edit leaves to select. */
export interface EditSelection {
  path: string;
  page_id: number;
  binding: string;
}

export interface ShapeEditResult extends LayoutEditResult {
  selection?: EditSelection;
}

/** The selection as the webview names its fields. */
export interface WebviewSelection {
  path: string;
  pageId: number;
  binding: string;
}

export type ComponentDeleteResult = LayoutEditResult;
export type PageEditResult = LayoutEditResult;

export type BuildStatus =
  "starting" |
  "restarting" |
  "building" |
  "complete" |
  "manual" |
  "failed" |
  "unavailable";

export type HostMessage =
  | { type: "serverRestarting"; revision: number }
  /** The `[editor.wysiwyg]` settings the webview follows, sent on ready and when ss.toml changes. */
  | { type: "settings"; showProblems: boolean }
  | { type: "revealPage"; snapshotId: string; revision: number; pageId: number }
  | {
    type: "snapshot";
    revision: number;
    documentVersion: number;
    buildDurationMs: number;
    snapshot: EditorSnapshot;
  }
  | {
    type: "buildStatus";
    revision: number;
    status: BuildStatus;
  }
  | {
    type: "startPresentation";
  }
  | {
    type: "error";
    revision: number;
    buildDurationMs: number;
    message: string;
  }
  | {
    type: "historyResult";
    direction: "undo" | "redo";
    status: "applied" | "empty" | "diverged" | "failed";
  }
  | {
    type: "editResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
  }
  | {
    type: "editResult";
    requestId: number;
    status: Exclude<LayoutEditResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "shapeEditResult";
    requestId: number;
    operation: "insert" | "style" | "geometry" | "resize";
    status: "applied";
    documentVersion: number;
    selection?: WebviewSelection;
  }
  | {
    type: "shapeEditResult";
    requestId: number;
    operation: "insert" | "style" | "geometry" | "resize";
    status: Exclude<ShapeEditResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "iconCatalog";
    requestId: number;
    result: IconCatalogResult;
  }
  | {
    type: "iconCatalogError";
    requestId: number;
    message: string;
  }
  | {
    type: "iconEditResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
    selection?: WebviewSelection;
  }
  | {
    type: "iconEditResult";
    requestId: number;
    status: Exclude<ShapeEditResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "imagePasteResult";
    requestId: number;
    status: "saved";
    source: string;
  }
  | {
    type: "imagePasteResult";
    requestId: number;
    status: "cancelled" | "failed";
    message?: string;
  }
  | {
    type: "imageEditResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
    selection?: WebviewSelection;
  }
  | {
    type: "imageEditResult";
    requestId: number;
    status: Exclude<ShapeEditResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "componentDeleteResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
  }
  | {
    type: "pageEditResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
  }
  | {
    type: "pageEditResult";
    requestId: number;
    status: Exclude<PageEditResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "componentDeleteResult";
    requestId: number;
    status: Exclude<ComponentDeleteResult["status"], "ok">;
    message?: string;
  }
  | {
    type: "componentWidthEditResult";
    requestId: number;
    status: "applied";
    documentVersion: number;
  }
  | {
    type: "componentWidthEditResult";
    requestId: number;
    status: Exclude<LayoutEditResult["status"], "ok">;
    message?: string;
  };

type ShapeInsertionMessage = {
  type: "insertShape";
  requestId: number;
  snapshotId: string;
  pageId: number;
} & (
  | {
    kind: "rectangle" | "circle" | "arrow" | "speech_bubble";
    bounds: Rect;
    fill: ShapeFill;
    stroke: ShapeStroke;
  }
  | {
    kind: "line" | "elbow_line";
    start: Point;
    end: Point;
    arrowStart: boolean;
    arrowEnd: boolean;
    stroke: ShapeStroke;
  }
);

type ShapeStyleEditMessage = {
  type: "editShapeStyle";
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
  stroke: ShapeStroke;
} & (
  | { kind: "rectangle" | "circle" | "arrow" | "speech_bubble"; fill: ShapeFill }
  | { kind: "line"; arrowStart: boolean; arrowEnd: boolean }
);

type LineGeometryEditMessage = {
  type: "editLineGeometry";
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
  start: Point;
  end: Point;
};

type ShapeBoundsEditMessage = {
  type: "editShapeBounds";
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
  kind: "rectangle" | "circle" | "arrow" | "speech_bubble";
  bounds: Rect;
};

type IconCatalogMessage = {
  type: "queryIcons";
  requestId: number;
  query: string;
  style: IconStyle;
  category: string;
  offset: number;
};

/** Clipboard image bytes pasted into the preview; the host asks where to save them. */
type ImagePasteMessage = {
  type: "pasteImage";
  requestId: number;
  mimeType: string;
  /** Base64-encoded image bytes. */
  data: string;
};

type ImageInsertionMessage = {
  type: "insertImage";
  requestId: number;
  snapshotId: string;
  pageId: number;
  /** Path relative to the project's asset base directory. */
  source: string;
  bounds: Rect;
};

type IconInsertionMessage = {
  type: "insertIcon";
  requestId: number;
  snapshotId: string;
  pageId: number;
  source: string;
  bounds: Rect;
  color: string;
};

type PageEditMessage = {
  type: "editPage";
  requestId: number;
  snapshotId: string;
  pageId: number;
  operation: "add" | "duplicate" | "delete" | "move";
  /** For "move": the page to move before; the end when absent. */
  beforePageId?: number;
};

type ComponentDeleteMessage = {
  type: "deleteComponent";
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
};

type ComponentWidthEditMessage = {
  type: "resizeComponentWidth";
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
  fromBounds: Rect;
  toBounds: Rect;
};

export type WebviewMessage =
  | { type: "ready" }
  | { type: "refreshFull" }
  | { type: "restart" }
  | { type: "pdfPreviewError"; snapshotId?: string; message: string; diagnostics?: unknown }
  | {
    type: "snapshotResources";
    observedSnapshotId: string;
    retainedSnapshotIds: string[];
  }
  | { type: "revealSource"; path: string; start: number; end: number }
  | { type: "undo" }
  | { type: "redo" }
  | {
    type: "translate";
    requestId: number;
    snapshotId: string;
    nodeId: number;
    pageId: number;
    mode: "absolute" | "relative" | "align";
    fromBounds: Rect;
    toBounds: Rect;
    /** For "align": the anchors a snap holds, by axis. */
    alignment?: SnapAlignment;
  }
  | ShapeInsertionMessage
  | ShapeStyleEditMessage
  | LineGeometryEditMessage
  | ShapeBoundsEditMessage
  | ComponentDeleteMessage
  | PageEditMessage
  | ComponentWidthEditMessage
  | IconCatalogMessage
  | IconInsertionMessage
  | ImagePasteMessage
  | ImageInsertionMessage;
