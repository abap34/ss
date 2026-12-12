import * as vscode from "vscode";
import {
  AssetBaseDirProvider,
  imageCall,
  pastedImageMimeTypes,
  promptImageDestination,
} from "./imagePaste";

// The document paste API was finalized in VS Code 1.97, while this extension
// still supports older hosts. These are the minimal shapes it relies on; on a
// host without the API, pasting images into the text editor is unavailable.
interface PasteEditKind {
  append(...parts: string[]): PasteEditKind;
}

interface PasteEdit {
  additionalEdit?: vscode.WorkspaceEdit;
}

interface PasteEditProvider {
  provideDocumentPasteEdits(
    document: vscode.TextDocument,
    ranges: readonly vscode.Range[],
    dataTransfer: vscode.DataTransfer,
    context: unknown,
    token: vscode.CancellationToken,
  ): Promise<PasteEdit[] | undefined>;
}

interface PasteApi {
  DocumentPasteEdit: new (insertText: string, title: string, kind: PasteEditKind) => PasteEdit;
  DocumentDropOrPasteEditKind: { readonly Empty: PasteEditKind };
  languages: {
    registerDocumentPasteEditProvider(
      selector: vscode.DocumentSelector,
      provider: PasteEditProvider,
      metadata: { providedPasteEditKinds: readonly PasteEditKind[]; pasteMimeTypes: readonly string[] },
    ): vscode.Disposable;
  };
}

function pasteApi(): PasteApi | undefined {
  const api = vscode as unknown as Partial<PasteApi>;
  if (typeof api.DocumentPasteEdit !== "function" ||
      api.DocumentDropOrPasteEditKind?.Empty === undefined ||
      typeof api.languages?.registerDocumentPasteEditProvider !== "function") {
    return undefined;
  }
  return api as PasteApi;
}

/**
 * Pasting a clipboard image into an ss document asks where to save it, saves
 * it there, and inserts `image!("<path>")` at the cursor.
 */
export function registerImagePasteProvider(
  selector: vscode.DocumentSelector,
  assetBaseDir: AssetBaseDirProvider,
  log: (message: string) => void,
): vscode.Disposable | undefined {
  const api = pasteApi();
  if (!api) {
    log("[paste] this VS Code does not provide the document paste API; image paste in the text editor is disabled.");
    return undefined;
  }
  const kind = api.DocumentDropOrPasteEditKind.Empty.append("ss", "image");
  return api.languages.registerDocumentPasteEditProvider(selector, {
    async provideDocumentPasteEdits(document, _ranges, dataTransfer, _context, token) {
      const found = pastedImage(dataTransfer);
      if (!found) return undefined;
      const file = found.item.asFile();
      if (!file) return undefined;
      const destination = await promptImageDestination(document, found.mimeType, assetBaseDir);
      if (!destination || token.isCancellationRequested) return undefined;
      const contents = await file.data();
      const edit = new api.DocumentPasteEdit(imageCall(destination.source), "Save image and insert image!", kind);
      edit.additionalEdit = new vscode.WorkspaceEdit();
      edit.additionalEdit.createFile(destination.uri, { contents, overwrite: false });
      return [edit];
    },
  }, {
    providedPasteEditKinds: [kind],
    pasteMimeTypes: pastedImageMimeTypes,
  });
}

function pastedImage(dataTransfer: vscode.DataTransfer): { mimeType: string; item: vscode.DataTransferItem } | undefined {
  for (const mimeType of pastedImageMimeTypes) {
    const item = dataTransfer.get(mimeType);
    if (item) return { mimeType, item };
  }
  return undefined;
}
