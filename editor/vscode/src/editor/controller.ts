import * as path from "path";
import * as vscode from "vscode";
import { LanguageClient } from "vscode-languageclient/node";
import { onDidChangeProjectSettings, projectEntryUri, projectSettings, WysiwygSettings } from "../projectConfig";
import {
  ComponentDeleteResult,
  PageEditResult,
  EditSelection,
  EditorSnapshot,
  HostMessage,
  IconCatalogResult,
  LayoutEditResult,
  PageSourceTarget,
  Rect,
  ShapeEditResult,
  WebviewMessage,
  WebviewSelection,
} from "./protocol";
import { EditHistory, FileRevision } from "./history";
import { isRetryableSnapshotError, withRequestDeadline } from "./request";
import {
  documentVersions,
  revealSource,
  toWorkspaceEdit,
  workspaceEditTargetsAreCurrent,
} from "./source";
import {
  ShapeEditMessage,
  shapeEditOperation,
  shapeEditRequest,
} from "./shape-edit-request";
import {
  refreshTiming,
  shouldScheduleRefresh,
  shouldStartPendingRefresh,
} from "./timing";
import { ViewResources } from "./view";
import {
  AssetBaseDirProvider,
  isPastedImageMimeType,
  promptImageDestination,
  writeImage,
} from "../imagePaste";

type ClientProvider = () => LanguageClient | undefined;
type SourceEditMessage = Exclude<
  WebviewMessage,
  { type: "ready" | "restart" | "refreshFull" | "snapshotResources" | "revealSource" | "queryIcons" | "pdfPreviewError" | "pasteImage" | "undo" | "redo" }
>;

const immediateRefreshDelayMs = 0;
const previewRefreshDelayMs = 140;
const previewMaximumWaitMs = 700;
const languageServerUnavailableMessage = "Language server is not running.";
const sourceDocumentChangedMessage =
  "The document changed before the edit was applied.";
const pageSourceChangedMessage = "The source changed. Use the updated Jump to slide action.";
const commonSourceEditMessages = Object.freeze({
  unavailable: languageServerUnavailableMessage,
  stale: sourceDocumentChangedMessage,
});

interface LayoutSourceEditMessage {
  requestId: number;
  snapshotId: string;
  nodeId: number;
  pageId: number;
  fromBounds: Rect;
  toBounds: Rect;
}

type SourceEditOutcome<Result extends LayoutEditResult = LayoutEditResult> =
  | {
    status: "applied";
    documentVersion: number;
    result: Result;
    refresh: true;
  }
  | {
    status: Exclude<LayoutEditResult["status"], "ok">;
    message?: string;
    refresh?: true;
  };

interface SourceEditMessages {
  unavailable: string;
  stale: string;
  failed: string;
  missingEdit: string;
  logLabel: string;
}

interface Session {
  settings?: WysiwygSettings;
  document: vscode.TextDocument;
  panel: vscode.WebviewPanel;
  ready: boolean;
  pendingPresentationStart: boolean;
  pendingPageReveal?: { target: PageSourceTarget; document: vscode.TextDocument };
  sourceEditQueue: Promise<void>;
  sourceEditCancellation?: vscode.CancellationTokenSource;
  timer?: NodeJS.Timeout;
  serial: number;
  epoch: number;
  requestRunning: boolean;
  requestCancellation?: vscode.CancellationTokenSource;
  refreshPending: boolean;
  editorReconciliationPending: boolean;
  pendingRefreshSinceMs?: number;
  disposed: boolean;
  dependencyPaths: Set<string>;
  snapshotId?: string;
  /** The source edits this editor applied, for undo and redo. */
  history: EditHistory;
}

export class EditorController implements vscode.Disposable {
  private readonly sessions = new Map<string, Session>();
  private readonly disposables: vscode.Disposable[] = [];
  private readonly view: ViewResources;
  private disposed = false;
  private restarting = false;
  private nextHistoryKey = 1;

  constructor(
    context: vscode.ExtensionContext,
    private readonly output: vscode.OutputChannel,
    private readonly clientProvider: ClientProvider,
    private readonly restartServer: () => Promise<void>,
    private readonly assetBaseDir: AssetBaseDirProvider = async () => undefined,
  ) {
    this.view = new ViewResources(context.extensionUri);
    this.disposables.push(vscode.workspace.onDidChangeTextDocument((event) => {
      if (event.contentChanges.length === 0) return;
      this.refreshAffected(event.document.uri);
    }));
    const sourceWatcher = vscode.workspace.createFileSystemWatcher("**/*.ss");
    this.disposables.push(
      sourceWatcher,
      sourceWatcher.onDidChange((uri) => this.refreshAffected(uri, 0)),
      sourceWatcher.onDidCreate(() => this.refreshAll(immediateRefreshDelayMs)),
      sourceWatcher.onDidDelete((uri) => this.refreshAffected(uri, 0)),
      onDidChangeProjectSettings(() => this.refreshAll(immediateRefreshDelayMs)),
    );
  }

  dispose(): void {
    this.disposed = true;
    for (const session of [...this.sessions.values()]) {
      session.disposed = true;
      if (session.timer) clearTimeout(session.timer);
      session.requestCancellation?.cancel();
      session.sourceEditCancellation?.cancel();
      session.sourceEditCancellation = undefined;
      session.panel.dispose();
    }
    this.sessions.clear();
    for (const disposable of this.disposables) disposable.dispose();
  }

  async open(document: vscode.TextDocument | undefined): Promise<void> {
    if (!document || !isSsDocument(document)) {
      await this.openProjectEntry(document?.uri, (resolved) => this.openDocument(resolved));
      return;
    }
    await this.openDocument(document);
  }

  async revealPage(target: PageSourceTarget): Promise<void> {
    if (!target || typeof target.uri !== "string" ||
        !Number.isSafeInteger(target.start) || target.start < 0) return;
    const uri = vscode.Uri.parse(target.uri);
    if (uri.scheme !== "file") return;
    const source = await vscode.workspace.openTextDocument(uri);
    if (!isSsDocument(source) || this.disposed) return;
    if (target.version != null && source.version !== target.version) {
      await vscode.window.showWarningMessage(pageSourceChangedMessage);
      return;
    }
    const sourceVersion = source.version;
    const sourcePath = normalizePath(uri.fsPath);
    const candidates = [...this.sessions.values()].filter((session) =>
      session.dependencyPaths.has(sourcePath)
    );
    let session: Session | undefined = candidates.find((candidate) => candidate.panel.active) ?? candidates[0];
    if (!session) {
      const entry = await projectEntryUri(uri);
      const document = entry ? await vscode.workspace.openTextDocument(entry) : source;
      session = await this.openDocument(document, true);
    }
    if (!session || session.disposed || this.disposed) return;
    if (source.isClosed || source.version !== sourceVersion) {
      await vscode.window.showWarningMessage(pageSourceChangedMessage);
      return;
    }
    session.panel.reveal(session.panel.viewColumn, true);
    session.pendingPageReveal = { target: { ...target, version: sourceVersion }, document: source };
    if (session.ready) this.requestBuild(session);
  }

  private async revealPendingPage(
    session: Session,
    snapshot: EditorSnapshot,
    versions: ReadonlyMap<string, number>,
    revision: number,
  ): Promise<void> {
    const pending = session.pendingPageReveal;
    if (!pending) return;
    if (pending.document.isClosed || pending.document.version !== pending.target.version) {
      session.pendingPageReveal = undefined;
      await vscode.window.showWarningMessage(pageSourceChangedMessage);
      return;
    }
    if (versions.get(pending.document.uri.toString()) !== pending.target.version) {
      session.refreshPending = true;
      return;
    }
    session.pendingPageReveal = undefined;
    const sourcePath = normalizePath(pending.document.uri.fsPath);
    const page = !snapshot.stale && snapshot.layout.pages.find((candidate) =>
      candidate.location?.path &&
      normalizePath(candidate.location.path) === sourcePath &&
      candidate.location.start === pending.target.start
    );
    if (!page) {
      await vscode.window.showWarningMessage("This page is not available in the current preview.");
      return;
    }
    await this.post(session, {
      type: "revealPage", snapshotId: snapshot.snapshot_id, revision, pageId: page.id,
    });
  }

  async presentation(document: vscode.TextDocument | undefined): Promise<void> {
    if (!document || !isSsDocument(document)) {
      await this.openProjectEntry(
        document?.uri,
        (resolved) => this.startPresentationFor(resolved),
      );
      return;
    }
    await this.startPresentationFor(document);
  }

  private async startPresentationFor(document: vscode.TextDocument): Promise<void> {
    const session = await this.openDocument(document);
    if (!session) return;
    // Only safe to send once the webview has actually received a snapshot:
    // "ready" alone fires well before the first build finishes, and posting
    // this immediately would race an empty state.snapshot in the webview.
    if (session.snapshotId != null) {
      void this.post(session, { type: "startPresentation" });
    } else {
      session.pendingPresentationStart = true;
    }
  }

  private async openProjectEntry(
    contextUri: vscode.Uri | undefined,
    onResolved: (document: vscode.TextDocument) => void | Promise<unknown>,
  ): Promise<void> {
    const entryUri = await projectEntryUri(contextUri);
    if (this.disposed) return;
    if (!entryUri) {
      await vscode.window.showWarningMessage(
        "No ss.toml [project].entry was found for the current workspace.",
      );
      return;
    }
    let document: vscode.TextDocument;
    try {
      document = await vscode.workspace.openTextDocument(entryUri);
    } catch (error) {
      this.output.appendLine(`WYSIWYG project entry open failed: ${String(error)}`);
      await vscode.window.showWarningMessage(
        `Could not open the ss.toml project entry: ${entryUri.fsPath}`,
      );
      return;
    }
    if (!isSsDocument(document)) {
      await vscode.window.showWarningMessage(
        `The ss.toml project entry is not an .ss file: ${entryUri.fsPath}`,
      );
      return;
    }
    await onResolved(document);
  }

  private async openDocument(document: vscode.TextDocument, preserveFocus = false): Promise<Session | undefined> {
    const settings = (await projectSettings(document.uri))?.wysiwyg;
    if (!settings || this.disposed) return undefined;
    if (!settings.enabled) {
      void vscode.window.showWarningMessage(
        "The WYSIWYG editor is disabled by ss.toml [editor.wysiwyg].enabled.",
      );
      return undefined;
    }
    const key = document.uri.toString();
    const existing = this.sessions.get(key);
    if (existing) {
      existing.panel.reveal(vscode.ViewColumn.Beside, true);
      return existing;
    }

    const panel = vscode.window.createWebviewPanel(
      "ss.wysiwyg",
      `ss · ${path.basename(document.uri.fsPath)}`,
      { viewColumn: vscode.ViewColumn.Beside, preserveFocus },
      {
        enableScripts: true,
        retainContextWhenHidden: true,
        localResourceRoots: this.view.roots(document),
      },
    );
    const session: Session = {
      document,
      settings,
      panel,
      ready: false,
      pendingPresentationStart: false,
      sourceEditQueue: Promise.resolve(),
      serial: 0,
      epoch: 0,
      requestRunning: false,
      refreshPending: false,
      editorReconciliationPending: false,
      disposed: false,
      dependencyPaths: new Set([normalizePath(document.uri.fsPath)]),
      history: new EditHistory(),
    };
    this.sessions.set(key, session);
    panel.webview.html = this.view.html(panel.webview);
    panel.onDidDispose(() => {
      session.disposed = true;
      if (session.timer) clearTimeout(session.timer);
      session.requestCancellation?.cancel();
      session.sourceEditCancellation?.cancel();
      this.sessions.delete(key);
      this.clientProvider()?.sendNotification("ss/editorClose", {
        textDocument: { uri: document.uri.toString() },
      });
    });
    panel.webview.onDidReceiveMessage((message: WebviewMessage) =>
      void this.handleMessage(session, message)
    );
    return session;
  }

  async build(document: vscode.TextDocument | undefined): Promise<boolean> {
    let session = [...this.sessions.values()].find((candidate) =>
      candidate.panel.active
    );
    if (!session && document) {
      session = this.sessions.get(document.uri.toString());
    }
    if (!session && !document) {
      session ??= this.sessions.size === 1
        ? this.sessions.values().next().value
        : undefined;
    }
    if (session) {
      if (!session.ready) return true;
      this.requestBuild(session);
      return true;
    }
    await this.open(document);
    if (!document) return false;
    session = this.sessions.get(document.uri.toString());
    if (!session) return false;
    return true;
  }

  serverRestarting(): void {
    this.restarting = true;
    for (const session of this.sessions.values()) {
      if (session.timer) clearTimeout(session.timer);
      session.timer = undefined;
      this.invalidateRefresh(session);
      session.epoch += 1;
      session.sourceEditCancellation?.cancel();
      session.sourceEditCancellation = undefined;
      session.sourceEditQueue = Promise.resolve();
      session.requestCancellation = undefined;
      session.requestRunning = false;
      session.refreshPending = false;
      session.pendingRefreshSinceMs = undefined;
      session.snapshotId = undefined;
      session.pendingPageReveal = undefined;
      session.editorReconciliationPending = false;
      void this.post(session, { type: "serverRestarting", revision: session.serial });
    }
  }

  serverRestarted(): void {
    this.restarting = false;
    for (const session of this.sessions.values()) {
      if (session.ready) this.schedule(session, immediateRefreshDelayMs);
    }
  }

  serverRestartFailed(error: unknown): void {
    this.restarting = false;
    for (const session of this.sessions.values()) {
      void this.post(session, {
        type: "error", revision: ++session.serial, buildDurationMs: 0,
        message: `Could not restart the language server: ${String(error)}`,
      });
    }
  }

  private async handleMessage(
    session: Session,
    message: WebviewMessage,
  ): Promise<void> {
    if (message.type === "pdfPreviewError") {
      if (!session.disposed) this.output.appendLine(`[editor] PDF preview failed: ${JSON.stringify(message)}`);
      return;
    }
    if (message.type === "restart") {
      await this.restartServer();
      return;
    }
    if (message.type === "ready") {
      session.ready = true;
      this.postSettings(session);
      this.schedule(session, immediateRefreshDelayMs);
      return;
    }
    if (message.type === "refreshFull") {
      session.snapshotId = undefined;
      this.schedule(session, immediateRefreshDelayMs);
      return;
    }
    if (message.type === "snapshotResources") {
      if (!session.disposed) {
        await this.clientProvider()?.sendNotification("ss/editorResources", {
          textDocument: { uri: session.document.uri.toString() },
          observed_snapshot_id: message.observedSnapshotId,
          retained_snapshot_ids: message.retainedSnapshotIds,
        });
      }
      return;
    }
    if (message.type === "revealSource") {
      await revealSource(message.path, message.start, message.end, session.document.uri, session.panel.viewColumn);
      return;
    }
    if (message.type === "queryIcons") {
      await this.queryIcons(session, message);
      return;
    }
    if (message.type === "undo" || message.type === "redo") {
      const direction = message.type;
      await this.enqueueSourceEdit(session, () => this.applyHistory(session, direction));
      return;
    }
    if (message.type === "pasteImage") {
      // Not a source edit: it only asks where to save the image and writes it.
      // The webview then requests the insertion as an ordinary source edit.
      await this.savePastedImage(session, message);
      return;
    }
    await this.enqueueSourceEdit(session, () =>
      this.handleSourceEditMessage(session, message)
    );
  }

  private async handleSourceEditMessage(
    session: Session,
    message: SourceEditMessage,
  ): Promise<void> {
    if (message.type === "translate") {
      await this.applyTranslation(session, message);
      return;
    }
    if (message.type === "resizeComponentWidth") {
      await this.applyComponentWidth(session, message);
      return;
    }
    if (message.type === "deleteComponent") {
      await this.applyComponentDelete(session, message);
      return;
    }
    if (message.type === "editPage") {
      await this.applyPageEdit(session, message);
      return;
    }
    if (message.type === "insertIcon") {
      await this.applyIconInsert(session, message);
      return;
    }
    if (message.type === "insertImage") {
      await this.applyImageInsert(session, message);
      return;
    }
    if (message.type === "insertShape" || message.type === "editShapeStyle" ||
        message.type === "editLineGeometry" || message.type === "editShapeBounds") {
      await this.applyShapeEdit(session, message);
    }
  }

  private enqueueSourceEdit(
    session: Session,
    operation: () => Promise<void>,
  ): Promise<void> {
    const epoch = session.epoch;
    const run = session.sourceEditQueue.then(async () => {
      if (session.disposed || this.restarting || epoch !== session.epoch) return;
      const cancellation = new vscode.CancellationTokenSource();
      session.sourceEditCancellation = cancellation;
      try {
        await operation();
      } finally {
        if (session.sourceEditCancellation === cancellation) {
          session.sourceEditCancellation = undefined;
        }
        cancellation.dispose();
      }
    });
    session.sourceEditQueue = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  private async queryIcons(
    session: Session,
    message: Extract<WebviewMessage, { type: "queryIcons" }>,
  ): Promise<void> {
    const client = this.clientProvider();
    if (!client) {
      await this.post(session, {
        type: "iconCatalogError",
        requestId: message.requestId,
        message: languageServerUnavailableMessage,
      });
      return;
    }
    const epoch = session.epoch;
    const cancellation = new vscode.CancellationTokenSource();
    try {
      const result = await withRequestDeadline(() => client.sendRequest<IconCatalogResult>(
        "ss/iconCatalog",
        {
          query: message.query,
          style: message.style,
          category: message.category,
          offset: message.offset,
        },
        cancellation.token,
      ), cancellation);
      if (session.disposed || epoch !== session.epoch) return;
      if (!Array.isArray(result.icons) || !Array.isArray(result.categories)) {
        throw new Error("The language server returned an invalid icon catalog.");
      }
      await this.post(session, {
        type: "iconCatalog",
        requestId: message.requestId,
        result,
      });
    } catch (error) {
      if (session.disposed || epoch !== session.epoch) return;
      this.output.appendLine(`[editor] icon catalog failed: ${String(error)}`);
      await this.post(session, {
        type: "iconCatalogError",
        requestId: message.requestId,
        message: String(error),
      });
    } finally {
      cancellation.dispose();
    }
  }

  private async applyComponentDelete(
    session: Session,
    message: Extract<WebviewMessage, { type: "deleteComponent" }>,
  ): Promise<void> {
    const outcome = await this.applySourceEdit<ComponentDeleteResult>(
      session,
      (client, token) => client.sendRequest<ComponentDeleteResult>(
        "ss/deleteComponent",
        {
          textDocument: { uri: session.document.uri.toString() },
          snapshot_id: message.snapshotId,
          node_id: message.nodeId,
          page_id: message.pageId,
        },
        token,
      ),
      {
        ...commonSourceEditMessages,
        failed: "The component could not be deleted.",
        missingEdit: "The language server returned no component deletion edit.",
        logLabel: "component deletion",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "componentDeleteResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
      }
      : {
        type: "componentDeleteResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) this.scheduleEditorReconciliation(session);
  }

  private async applyPageEdit(
    session: Session,
    message: Extract<WebviewMessage, { type: "editPage" }>,
  ): Promise<void> {
    const outcome = await this.applySourceEdit<PageEditResult>(
      session,
      (client, token) => client.sendRequest<PageEditResult>(
        "ss/pageEdit",
        {
          textDocument: { uri: session.document.uri.toString() },
          snapshot_id: message.snapshotId,
          page_id: message.pageId,
          operation: message.operation,
          ...(message.beforePageId != null ? { before_page_id: message.beforePageId } : {}),
        },
        token,
      ),
      {
        ...commonSourceEditMessages,
        failed: "The page could not be changed in the source.",
        missingEdit: "The language server returned no page edit.",
        logLabel: "page edit",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "pageEditResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
      }
      : {
        type: "pageEditResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) this.scheduleEditorReconciliation(session);
  }

  private async applyIconInsert(
    session: Session,
    message: Extract<WebviewMessage, { type: "insertIcon" }>,
  ): Promise<void> {
    const outcome = await this.applySourceEdit<ShapeEditResult>(
      session,
      (client, token) => client.sendRequest<ShapeEditResult>(
        "ss/insertIcon",
        {
          textDocument: { uri: session.document.uri.toString() },
          snapshot_id: message.snapshotId,
          page_id: message.pageId,
          source: message.source,
          bounds: message.bounds,
          color: message.color,
        },
        token,
      ),
      {
        ...commonSourceEditMessages,
        failed: "The icon could not be inserted.",
        missingEdit: "The language server returned no icon insertion edit.",
        logLabel: "icon insertion",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "iconEditResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
        selection: webviewSelection(outcome.result.selection),
      }
      : {
        type: "iconEditResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) {
      this.scheduleAutomatic(session, immediateRefreshDelayMs);
    }
  }

  private async savePastedImage(
    session: Session,
    message: Extract<WebviewMessage, { type: "pasteImage" }>,
  ): Promise<void> {
    const reply = (result: { status: "saved"; source: string } | { status: "cancelled" | "failed"; message?: string }) =>
      this.post(session, { type: "imagePasteResult", requestId: message.requestId, ...result });
    if (!isPastedImageMimeType(message.mimeType)) {
      await reply({ status: "failed", message: `Unsupported image type: ${message.mimeType}` });
      return;
    }
    try {
      const destination = await promptImageDestination(session.document, message.mimeType, this.assetBaseDir);
      if (!destination) {
        await reply({ status: "cancelled" });
        return;
      }
      await writeImage(destination, new Uint8Array(Buffer.from(message.data, "base64")));
      await reply({ status: "saved", source: destination.source });
    } catch (error) {
      this.output.appendLine(`[editor] image paste failed: ${String(error)}`);
      await reply({ status: "failed", message: `The image could not be saved: ${String(error)}` });
    }
  }

  private async applyImageInsert(
    session: Session,
    message: Extract<WebviewMessage, { type: "insertImage" }>,
  ): Promise<void> {
    const outcome = await this.applySourceEdit<ShapeEditResult>(
      session,
      (client, token) => client.sendRequest<ShapeEditResult>(
        "ss/insertImage",
        {
          textDocument: { uri: session.document.uri.toString() },
          snapshot_id: message.snapshotId,
          page_id: message.pageId,
          source: message.source,
          bounds: message.bounds,
        },
        token,
      ),
      {
        ...commonSourceEditMessages,
        failed: "The image could not be inserted.",
        missingEdit: "The language server returned no image insertion edit.",
        logLabel: "image insertion",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "imageEditResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
        selection: webviewSelection(outcome.result.selection),
      }
      : {
        type: "imageEditResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) {
      this.scheduleAutomatic(session, immediateRefreshDelayMs);
    }
  }

  private async applyShapeEdit(
    session: Session,
    message: ShapeEditMessage,
  ): Promise<void> {
    const operation = shapeEditOperation(message);
    const request = shapeEditRequest(
      session.document.uri.toString(),
      message,
    );
    const outcome = await this.applySourceEdit<ShapeEditResult>(
      session,
      (client, token) => client.sendRequest<ShapeEditResult>(
        request.method,
        request.params,
        token,
      ),
      {
        ...commonSourceEditMessages,
        failed: "The shape edit could not be applied.",
        missingEdit: "The language server returned no shape source edit.",
        logLabel: "shape edit",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "shapeEditResult",
        requestId: message.requestId,
        operation,
        status: "applied",
        documentVersion: outcome.documentVersion,
        selection: webviewSelection(outcome.result.selection),
      }
      : {
        type: "shapeEditResult",
        requestId: message.requestId,
        operation,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) {
      this.scheduleAutomatic(session, immediateRefreshDelayMs);
    }
  }

  private async applyTranslation(
    session: Session,
    message: Extract<WebviewMessage, { type: "translate" }>,
  ): Promise<void> {
    const outcome = await this.applyLayoutSourceEdit(
      session,
      message,
      message.mode,
      {
        ...commonSourceEditMessages,
        failed: "The edit could not be applied.",
        missingEdit: "The language server returned no source edit.",
        logLabel: "layout edit",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "editResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
      }
      : {
        type: "editResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) this.scheduleEditorReconciliation(session);
  }

  private async applyComponentWidth(
    session: Session,
    message: Extract<WebviewMessage, { type: "resizeComponentWidth" }>,
  ): Promise<void> {
    const outcome = await this.applyLayoutSourceEdit(
      session,
      message,
      "width",
      {
        ...commonSourceEditMessages,
        stale: "The document changed before the width edit was applied.",
        failed: "The component width could not be applied.",
        missingEdit: "The language server returned no component width edit.",
        logLabel: "component width edit",
      },
    );
    if (!outcome) return;
    await this.post(session, outcome.status === "applied"
      ? {
        type: "componentWidthEditResult",
        requestId: message.requestId,
        status: "applied",
        documentVersion: outcome.documentVersion,
      }
      : {
        type: "componentWidthEditResult",
        requestId: message.requestId,
        status: outcome.status,
        message: outcome.message,
      });
    if (outcome.refresh) this.scheduleEditorReconciliation(session);
  }

  private applyLayoutSourceEdit(
    session: Session,
    message: LayoutSourceEditMessage,
    mode: "absolute" | "relative" | "width",
    messages: SourceEditMessages,
  ): Promise<SourceEditOutcome | undefined> {
    return this.applySourceEdit(
      session,
      (client, token) => client.sendRequest<LayoutEditResult>(
        "ss/layoutEdit",
        {
          textDocument: { uri: session.document.uri.toString() },
          snapshot_id: message.snapshotId,
          node_id: message.nodeId,
          page_id: message.pageId,
          mode,
          from_bounds: message.fromBounds,
          to_bounds: message.toBounds,
        },
        token,
      ),
      messages,
      `${mode === "width" ? "width" : "move"}:${message.nodeId}`,
    );
  }

  private async applySourceEdit<Result extends LayoutEditResult>(
    session: Session,
    request: (
      client: LanguageClient,
      token?: vscode.CancellationToken,
    ) => Promise<Result>,
    messages: SourceEditMessages,
    historyKey?: string,
  ): Promise<SourceEditOutcome<Result> | undefined> {
    const client = this.clientProvider();
    if (!client) {
      return {
        status: "unsupported",
        message: messages.unavailable,
      };
    }
    const versions = documentVersions();
    const cancellation = session.sourceEditCancellation ?? new vscode.CancellationTokenSource();
    const ownsCancellation = session.sourceEditCancellation !== cancellation;
    const token = cancellation.token;
    const epoch = session.epoch;
    try {
      const result = await withRequestDeadline(() => request(client, token), cancellation);
      if (session.disposed || epoch !== session.epoch || token.isCancellationRequested) return undefined;
      if (!workspaceEditTargetsAreCurrent(result.workspace_edit, versions)) {
        return {
          status: "stale",
          message: messages.stale,
          refresh: true,
        };
      }
      if (result.status !== "ok") {
        if (result.status === "stale") {
          return {
            status: "stale",
            message: result.message ?? messages.failed,
            refresh: true,
          };
        }
        return {
          status: result.status,
          message: result.message ?? messages.failed,
        };
      }
      if (!result.workspace_edit) {
        return {
          status: "rejected",
          message: result.message ?? messages.missingEdit,
        };
      }
      const editedUris = Object.keys(result.workspace_edit.changes ?? {});
      const before = await documentTexts(editedUris, session.document);
      const applied = await vscode.workspace.applyEdit(
        toWorkspaceEdit(result.workspace_edit),
      );
      if (applied) {
        const after = await documentTexts(editedUris, session.document);
        session.history.record(
          revisions(before, after),
          historyKey ?? `${messages.logLabel}:${this.nextHistoryKey++}`,
          Date.now(),
        );
      }
      if (session.disposed || epoch !== session.epoch || token.isCancellationRequested) return undefined;
      if (!applied) {
        return {
          status: "rejected",
          message: "VS Code rejected the source edit.",
        };
      }
      return {
        status: "applied",
        documentVersion: session.document.version,
        result,
        refresh: true,
      };
    } catch (error) {
      if (session.disposed || epoch !== session.epoch ||
          (token.isCancellationRequested && isRetryableSnapshotError(error))) return undefined;
      if (isRetryableSnapshotError(error)) {
        // The document changed while the server worked on the edit.
        return { status: "stale", message: messages.stale, refresh: true };
      }
      this.output.appendLine(`[editor] ${messages.logLabel} failed: ${String(error)}`);
      return {
        status: "rejected",
        message: String(error),
      };
    } finally {
      if (ownsCancellation) cancellation.dispose();
    }
  }

  /** Undoes or redoes the latest source edit this editor applied. */
  private async applyHistory(session: Session, direction: "undo" | "redo"): Promise<void> {
    const texts = await documentTexts(session.history.nextUris(direction), session.document);
    if (session.disposed) return;
    const step = direction === "undo"
      ? session.history.undo((uri) => texts.get(uri))
      : session.history.redo((uri) => texts.get(uri));
    if (step.status !== "ready") {
      await this.post(session, { type: "historyResult", direction, status: step.status });
      return;
    }
    const edit = new vscode.WorkspaceEdit();
    for (const { uri, change } of step.changes) {
      const document = await textDocument(uri, session.document);
      edit.set(document.uri, [vscode.TextEdit.replace(
        new vscode.Range(document.positionAt(change.start), document.positionAt(change.end)),
        change.text,
      )]);
    }
    const applied = await vscode.workspace.applyEdit(edit);
    if (!applied) session.history.clear();
    if (session.disposed) return;
    await this.post(session, {
      type: "historyResult",
      direction,
      status: applied ? "applied" : "failed",
    });
    if (applied) this.scheduleEditorReconciliation(session);
  }

  private refreshAffected(uri: vscode.Uri, delayMs?: number): void {
    if (uri.scheme !== "file" || path.extname(uri.fsPath) !== ".ss") return;
    const changedPath = normalizePath(uri.fsPath);
    for (const session of this.sessions.values()) {
      const settings = session.settings;
      if (!settings || session.disposed) continue;
      const direct = session.document.uri.toString() === uri.toString();
      const dependency = session.dependencyPaths.has(changedPath);
      if (direct || dependency) {
        this.scheduleAutomatic(
          session,
          delayMs ?? previewRefreshDelayMs,
          delayMs ?? previewMaximumWaitMs,
        );
      }
    }
  }

  private async refreshAll(delayMs: number): Promise<void> {
    const sessions = [...this.sessions.values()];
    for (const session of sessions) {
      session.settings = undefined;
      this.invalidateRefresh(session);
    }
    await Promise.all(sessions.map(async (session) => {
      const settings = (await projectSettings(session.document.uri))?.wysiwyg;
      if (!settings || session.disposed) return;
      session.settings = settings;
      if (session.ready) this.postSettings(session);
      this.scheduleAutomatic(session, delayMs);
    }));
  }

  private scheduleAutomatic(session: Session, delayMs: number, maxWaitMs = delayMs): void {
    const settings = session.settings;
    if (!settings) return;
    if (shouldScheduleRefresh(
      settings.refresh_automatically,
      session.editorReconciliationPending,
    )) {
      this.schedule(session, delayMs, maxWaitMs);
      return;
    }
    this.markBuildRequired(session);
  }

  private scheduleEditorReconciliation(session: Session): void {
    // Direct manipulation must receive an authoritative editing model before
    // another source edit can be generated. The server reuses the current
    // display and returns a translation patch for position-only changes.
    session.editorReconciliationPending = true;
    this.schedule(session, immediateRefreshDelayMs);
  }

  private markBuildRequired(session: Session): void {
    if (session.disposed || this.restarting) return;
    if (session.timer) clearTimeout(session.timer);
    session.timer = undefined;
    session.pendingRefreshSinceMs = undefined;
    session.refreshPending = false;
    this.invalidateRefresh(session);
    void this.post(session, {
      type: "buildStatus",
      revision: session.serial,
      status: "manual",
    });
  }

  private invalidateRefresh(session: Session): void {
    session.serial += 1;
    session.requestCancellation?.cancel();
  }

  private requestBuild(session: Session): void {
    if (session.requestRunning) {
      if (session.requestCancellation?.token.isCancellationRequested) {
        if (session.timer) clearTimeout(session.timer);
        session.timer = undefined;
        session.pendingRefreshSinceMs = undefined;
        session.refreshPending = true;
      }
      return;
    }
    this.schedule(session, immediateRefreshDelayMs);
  }

  private schedule(
    session: Session,
    delayMs: number,
    maxWaitMs = delayMs,
  ): void {
    if (session.disposed || this.restarting) return;
    if (session.requestRunning) {
      session.refreshPending = true;
    }
    this.invalidateRefresh(session);
    void this.post(session, {
      type: "buildStatus",
      revision: session.serial,
      status: "building",
    });
    if (session.timer) clearTimeout(session.timer);
    const timing = refreshTiming(
      Date.now(),
      session.pendingRefreshSinceMs,
      delayMs,
      maxWaitMs,
    );
    session.pendingRefreshSinceMs = timing.pendingSinceMs;
    const serial = session.serial;
    session.timer = setTimeout(() => {
      session.timer = undefined;
      session.pendingRefreshSinceMs = undefined;
      void this.refresh(session, serial);
    }, timing.delayMs);
  }

  private async refresh(session: Session, serial: number): Promise<void> {
    if (session.disposed || serial !== session.serial) return;
    const client = this.clientProvider();
    if (!client) {
      await this.post(session, {
        type: "buildStatus",
        revision: serial,
        status: "unavailable",
      });
      return;
    }
    if (session.requestRunning) {
      // The server handles requests serially. Coalescing here prevents obsolete
      // snapshot work from forming a queue during rapid edits.
      session.refreshPending = true;
      return;
    }
    session.requestRunning = true;
    const requestCancellation = new vscode.CancellationTokenSource();
    session.requestCancellation = requestCancellation;
    const documentVersion = session.document.version;
    const versions = documentVersions();
    const buildStartedAt = performance.now();
    try {
      const snapshot = await withRequestDeadline(() => client.sendRequest<EditorSnapshot>(
        "ss/editorSnapshot",
        {
          textDocument: { uri: session.document.uri.toString() },
          base_snapshot_id: session.snapshotId ?? "",
        },
        requestCancellation.token,
      ), requestCancellation);
      if (
        session.disposed || serial !== session.serial ||
        documentVersion !== session.document.version
      ) return;
      session.dependencyPaths = new Set(
        snapshot.source_paths.map(normalizePath),
      );
      this.view.updateRoots(session.panel.webview, session.document, snapshot);
      const prepared = this.view.prepareSnapshot(
        session.panel.webview,
        snapshot,
      );
      await this.post(session, {
        type: "snapshot",
        revision: serial,
        documentVersion,
        buildDurationMs: performance.now() - buildStartedAt,
        snapshot: prepared,
      });
      if (
        session.disposed || serial !== session.serial ||
        documentVersion !== session.document.version
      ) return;
      session.editorReconciliationPending = false;
      session.snapshotId = snapshot.snapshot_id;
      await this.revealPendingPage(session, snapshot, versions, serial);
      if (session.pendingPresentationStart) {
        session.pendingPresentationStart = false;
        void this.post(session, { type: "startPresentation" });
      }
    } catch (error) {
      if (session.disposed || serial !== session.serial) return;
      if (isRetryableSnapshotError(error)) {
        session.refreshPending = true;
        return;
      }
      this.output.appendLine(`[editor] snapshot failed: ${String(error)}`);
      session.pendingPageReveal = undefined;
      await this.post(session, {
        type: "error",
        revision: serial,
        buildDurationMs: performance.now() - buildStartedAt,
        message: snapshotFailureMessage(error),
      });
      if (!session.disposed && serial === session.serial) {
        session.editorReconciliationPending = false;
      }
    } finally {
      requestCancellation.dispose();
      if (session.requestCancellation === requestCancellation) {
        session.requestCancellation = undefined;
        session.requestRunning = false;
        const refreshImmediately = shouldStartPendingRefresh(
          session.refreshPending,
          session.timer !== undefined,
        );
        session.refreshPending = false;
        if (refreshImmediately && !session.disposed) {
          this.schedule(session, immediateRefreshDelayMs);
        }
      }
    }
  }

  private postSettings(session: Session): void {
    if (!session.settings) return;
    void this.post(session, { type: "settings", showProblems: Boolean(session.settings.show_problems) });
  }

  private post(session: Session, message: HostMessage): Thenable<boolean> {
    if (session.disposed) return Promise.resolve(false);
    return session.panel.webview.postMessage(message);
  }
}

function normalizePath(filePath: string): string {
  return path.resolve(filePath);
}

function isSsDocument(document: vscode.TextDocument): boolean {
  return document.languageId === "ss-slide" && document.uri.scheme === "file";
}

function snapshotFailureMessage(error: unknown): string {
  const detail = error instanceof Error ? error.message : String(error);
  const normalized = detail.trim();
  return normalized.length > 0
    ? `WYSIWYG build failed: ${normalized}`
    : "WYSIWYG build failed.";
}

/** The language server's selection as the webview reads it. */
function webviewSelection(selection: EditSelection | undefined): WebviewSelection | undefined {
  return selection && { path: selection.path, pageId: selection.page_id, binding: selection.binding };
}

/** The current text of each document, by URI string. */
async function documentTexts(
  uris: readonly string[],
  known: vscode.TextDocument,
): Promise<Map<string, string>> {
  const texts = new Map<string, string>();
  await Promise.all(uris.map(async (uri) => {
    try {
      const document = await textDocument(uri, known);
      texts.set(uri, document.getText());
    } catch {
      // A document that cannot be opened has no text to compare.
    }
  }));
  return texts;
}

/** The open document of a URI string, opening it only when no editor has. */
async function textDocument(uri: string, known: vscode.TextDocument): Promise<vscode.TextDocument> {
  const parsed = vscode.Uri.parse(uri);
  const key = parsed.toString();
  if (known.uri.toString() === key) return known;
  return vscode.workspace.textDocuments.find((document) =>
    document.uri.toString() === key
  ) ?? await vscode.workspace.openTextDocument(parsed);
}

function revisions(
  before: ReadonlyMap<string, string>,
  after: ReadonlyMap<string, string>,
): FileRevision[] {
  const files: FileRevision[] = [];
  for (const [uri, text] of before) {
    const edited = after.get(uri);
    if (edited != null) files.push({ uri, before: text, after: edited });
  }
  return files;
}
