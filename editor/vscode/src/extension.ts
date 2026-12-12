import * as path from "path";
import * as vscode from "vscode";
import { LanguageClient, LanguageClientOptions, Middleware, ServerOptions, Trace } from "vscode-languageclient/node";
import { PageGuideDecorations, PageRangesResponse } from "./pageGuide";
import { provideCurrentCodeLenses } from "./codeLens";
import { initializeProjectSettings, onDidChangeProjectSettings, projectSettings, ProjectSettingsResponse, setProjectSettingsProvider } from "./projectConfig";
import { EditorController } from "./editor/controller";
import { PageSourceTarget } from "./editor/protocol";
import { ServerProcess } from "./serverProcess";
import { withRequestDeadline } from "./editor/request";
import { AssetBaseDirProvider } from "./imagePaste";
import { registerImagePasteProvider } from "./imagePasteProvider";

let client: LanguageClient | undefined;
let pageGuide: PageGuideDecorations | undefined;
let editorController: EditorController | undefined;
let outputChannel: vscode.OutputChannel | undefined;
let restartTask: Promise<void> | undefined;
const serverProcesses = new WeakMap<LanguageClient, ServerProcess>();

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  context.subscriptions.push(initializeProjectSettings());
  const output = vscode.window.createOutputChannel("ss");
  outputChannel = output;
  context.subscriptions.push(onDidChangeProjectSettings((files) => {
    if (files.length === 0 || !client?.isRunning()) return;
    void client.sendNotification("workspace/didChangeWatchedFiles", {
      changes: files.map((file) => ({ uri: vscode.Uri.file(file).toString(), type: 2 })),
    }).catch((error) => output.appendLine(`Project settings notification failed: ${String(error)}`));
  }));
  pageGuide = new PageGuideDecorations(async (document, token) => {
    const active = client;
    if (!active?.isRunning()) return undefined;
    return active.sendRequest<PageRangesResponse | null>("ss/pageRanges", {
      textDocument: { uri: document.uri.toString(), version: document.version },
    }, token);
  }, (message) => output.appendLine(message));
  const restart = () => restartLanguageClient();
  editorController = new EditorController(context, output, () => client, restart, assetBaseDir);

  context.subscriptions.push(output, pageGuide, editorController);
  const imagePaste = registerImagePasteProvider(
    [{ scheme: "file", language: "ss-slide" }],
    assetBaseDir,
    (message) => output.appendLine(message),
  );
  if (imagePaste) context.subscriptions.push(imagePaste);
  context.subscriptions.push(vscode.commands.registerCommand("ss.restartLanguageServer", restart));
  context.subscriptions.push(vscode.commands.registerCommand("ss.editor.open", () =>
    editorController?.open(vscode.window.activeTextEditor?.document)
  ));
  context.subscriptions.push(vscode.commands.registerCommand("ss.editor.revealPage", (target: PageSourceTarget) =>
    editorController?.revealPage(target)
  ));
  context.subscriptions.push(vscode.commands.registerCommand("ss.editor.build", () =>
    editorController?.build(vscode.window.activeTextEditor?.document)
  ));
  context.subscriptions.push(vscode.commands.registerCommand("ss.editor.presentation", () =>
    editorController?.presentation(vscode.window.activeTextEditor?.document)
  ));
  context.subscriptions.push(vscode.workspace.onDidChangeConfiguration((event) => {
    if (event.affectsConfiguration("ss.lsp.trace.server") && client) {
      applyTraceSetting(client);
    }
    if (event.affectsConfiguration("ss.cli.path")) {
      void restartLanguageClient();
    }
  }));

  await restartLanguageClient();
}

export async function deactivate(): Promise<void> {
  pageGuide?.dispose();
  pageGuide = undefined;
  editorController?.dispose();
  editorController = undefined;
  await stopLanguageClient();
  outputChannel = undefined;
}

/** The project's asset base directory, as resolved by the language server. */
const assetBaseDir: AssetBaseDirProvider = async (document) => {
  const active = client;
  if (!active?.isRunning()) return undefined;
  const requestCancellation = new vscode.CancellationTokenSource();
  try {
    const info = await withRequestDeadline(() => active.sendRequest<{ assetBaseDir?: string } | null>(
      "ss/projectInfo", { textDocument: { uri: document.uri.toString() } }, requestCancellation.token,
    ), requestCancellation);
    const dir = info?.assetBaseDir;
    if (!dir) return undefined;
    return path.isAbsolute(dir) ? dir : path.resolve(path.dirname(document.uri.fsPath), dir);
  } finally {
    requestCancellation.dispose();
  }
};

function restartLanguageClient(): Promise<void> {
  // Coalesce repeated clicks and configuration changes into one restart.
  if (restartTask) return restartTask;
  restartTask = restartLanguageClientOnce().catch(async (error) => {
    outputChannel?.appendLine(`[editor] restart failed: ${String(error)}`);
    editorController?.serverRestartFailed(error);
    await vscode.window.showErrorMessage(`Could not restart ss: ${String(error)}`);
  }).finally(() => { restartTask = undefined; });
  return restartTask;
}

async function restartLanguageClientOnce(): Promise<void> {
  editorController?.serverRestarting();
  await stopLanguageClient();
  if (!outputChannel) {
    return;
  }
  const active = createLanguageClient(outputChannel);
  client = active;
  const cancellation = new vscode.CancellationTokenSource();
  const ready = withRequestDeadline(() => active.start(), cancellation);
  setProjectSettingsProvider(async (projectFile) => {
    await ready;
    const requestCancellation = new vscode.CancellationTokenSource();
    try {
      return await withRequestDeadline(() => active.sendRequest<ProjectSettingsResponse>(
        "ss/projectSettings", { projectFile }, requestCancellation.token,
      ), requestCancellation);
    } finally {
      requestCancellation.dispose();
    }
  }, (message) => outputChannel?.appendLine(message));
  try {
    await ready;
    editorController?.serverRestarted();
  } catch (error) {
    await stopLanguageClient();
    throw error;
  } finally {
    cancellation.dispose();
  }
}

async function stopLanguageClient(): Promise<void> {
  const active = client;
  client = undefined;
  setProjectSettingsProvider(undefined);
  if (active) {
    try {
      await active.stop(2_000);
    } catch (error) {
      outputChannel?.appendLine(`[editor] server shutdown failed: ${String(error)}`);
    } finally {
      await serverProcesses.get(active)?.stop();
      try {
        await active.dispose();
      } catch (error) {
        outputChannel?.appendLine(`[editor] client disposal failed: ${String(error)}`);
      }
    }
  }
}

function createLanguageClient(output: vscode.OutputChannel): LanguageClient {
  const command = vscode.workspace.getConfiguration("ss").get<string>("cli.path", "ss");
  const serverProcess = new ServerProcess((message) => output.appendLine(message));
  const serverOptions: ServerOptions = () => serverProcess.start(
    command,
    vscode.workspace.workspaceFolders?.[0]?.uri.fsPath,
  );
  const clientOptions: LanguageClientOptions = {
    documentSelector: [{ scheme: "file", language: "ss-slide" }],
    outputChannel: output,
    middleware: createMiddleware(),
    synchronize: {
      fileEvents: [
        vscode.workspace.createFileSystemWatcher("**/*.ss"),
        vscode.workspace.createFileSystemWatcher("**/ss.toml"),
        vscode.workspace.createFileSystemWatcher("**/ss.lock"),
      ],
    },
  };

  const active = new LanguageClient("ss", "ss Language Server", serverOptions, clientOptions);
  serverProcesses.set(active, serverProcess);
  applyTraceSetting(active);
  return active;
}

function applyTraceSetting(active: LanguageClient): void {
  const setting = vscode.workspace.getConfiguration("ss").get<string>("lsp.trace.server", "off");
  const trace = setting === "verbose" ? Trace.Verbose : setting === "messages" ? Trace.Messages : Trace.Off;
  active.setTrace(trace);
}

function createMiddleware(): Middleware {
  return {
    provideCodeLenses: provideCurrentCodeLenses,
    provideCompletionItem: async (document, position, context, token, next) =>
      (await featureEnabled(document, token)) ? next(document, position, context, token) : undefined,
    provideHover: async (document, position, token, next) =>
      (await featureEnabled(document, token)) ? next(document, position, token) : null,
    provideDefinition: async (document, position, token, next) =>
      (await featureEnabled(document, token)) ? next(document, position, token) : null,
    provideDocumentSymbols: async (document, token, next) =>
      (await featureEnabled(document, token)) ? next(document, token) : [],
    provideFoldingRanges: async (document, context, token, next) =>
      (await featureEnabled(document, token)) ? next(document, context, token) : [],
    provideDocumentSemanticTokens: async (document, token, next) =>
      (await featureEnabled(document, token)) ? next(document, token) : undefined,
    provideDocumentSemanticTokensEdits: async (document, previousResultId, token, next) =>
      (await featureEnabled(document, token)) ? next(document, previousResultId, token) : undefined,
    provideDocumentColors: async (document, token, next) =>
      (await featureEnabled(document, token)) ? next(document, token) : [],
    provideColorPresentations: async (color, context, token, next) =>
      (await featureEnabled(context.document, token)) ? next(color, context, token) : [],
  };
}

async function featureEnabled(document: vscode.TextDocument, token: vscode.CancellationToken): Promise<boolean> {
  const settings = (await projectSettings(document.uri))?.lsp;
  return !token.isCancellationRequested && Boolean(settings?.enabled);
}
