import * as path from "path";
import * as vscode from "vscode";

/** Clipboard image types that can be saved and placed with `image!`. */
export const pastedImageExtensions: Readonly<Record<string, string>> = Object.freeze({
  "image/png": ".png",
  "image/jpeg": ".jpg",
  "image/gif": ".gif",
  "image/webp": ".webp",
  "image/bmp": ".bmp",
  "image/svg+xml": ".svg",
});

export const pastedImageMimeTypes = Object.freeze(Object.keys(pastedImageExtensions));

export interface ImageDestination {
  /** Where the image bytes are written. */
  uri: vscode.Uri;
  /** The path to put in `image!("...")`, relative to the asset base directory. */
  source: string;
}

/** Resolves the project's asset base directory (absolute) for a document. */
export type AssetBaseDirProvider = (document: vscode.TextDocument) => Promise<string | undefined>;

export function isPastedImageMimeType(mimeType: string): boolean {
  return Object.prototype.hasOwnProperty.call(pastedImageExtensions, mimeType);
}

/**
 * Asks where to save a pasted image. The answer is a path relative to the
 * project's asset base directory, which is also what `image!` expects.
 * Returns undefined when the user cancels.
 */
export async function promptImageDestination(
  document: vscode.TextDocument,
  mimeType: string,
  assetBaseDir: AssetBaseDirProvider,
): Promise<ImageDestination | undefined> {
  const extension = pastedImageExtensions[mimeType] ?? ".png";
  const baseDir = (await assetBaseDir(document).catch(() => undefined)) ??
    path.dirname(document.uri.fsPath);
  const baseUri = document.uri.scheme === "file"
    ? vscode.Uri.file(baseDir)
    : document.uri.with({ path: toPosix(baseDir) });
  const value = defaultImagePath(document, extension);
  const answer = await vscode.window.showInputBox({
    title: "Save pasted image",
    prompt: `Path relative to the asset base directory (${baseDir})`,
    value,
    valueSelection: [value.lastIndexOf("/") + 1, value.length - extension.length],
    ignoreFocusOut: true,
    validateInput: async (input) => {
      const problem = imagePathProblem(input);
      if (problem) return problem;
      const source = normalizeImagePath(input, extension);
      if (await exists(vscode.Uri.joinPath(baseUri, source))) {
        return `${source} already exists.`;
      }
      return undefined;
    },
  });
  if (answer === undefined) return undefined;
  const source = normalizeImagePath(answer, extension);
  return { uri: vscode.Uri.joinPath(baseUri, source), source };
}

/** Writes the image, creating parent directories as needed. */
export async function writeImage(destination: ImageDestination, data: Uint8Array): Promise<void> {
  await vscode.workspace.fs.createDirectory(vscode.Uri.joinPath(destination.uri, ".."));
  await vscode.workspace.fs.writeFile(destination.uri, data);
}

/** Text that places the saved image, e.g. `image!("images/a.png")`. */
export function imageCall(source: string): string {
  return `image!("${source}")`;
}

/** Returns a human-readable reason when the path cannot be used, else undefined. */
export function imagePathProblem(input: string): string | undefined {
  const value = input.trim();
  if (value.length === 0) return "Enter a file path.";
  if (path.posix.isAbsolute(value) || path.win32.isAbsolute(value)) {
    return "Use a path relative to the asset base directory.";
  }
  // The path is written verbatim into an ss string literal.
  if (/["\\\u0000-\u001f\u007f]/.test(value)) {
    return "The path must not contain quotes, backslashes, or control characters.";
  }
  if (value.endsWith("/")) return "Enter a file name, not a directory.";
  return undefined;
}

/** Normalizes separators and appends the image extension when none is given. */
export function normalizeImagePath(input: string, extension: string): string {
  const normalized = path.posix.normalize(input.trim());
  return path.posix.extname(normalized) === "" ? normalized + extension : normalized;
}

export function defaultImagePath(document: vscode.TextDocument, extension: string, now = new Date()): string {
  const stem = path.basename(document.uri.fsPath, path.extname(document.uri.fsPath)) || "slide";
  const pad = (value: number) => String(value).padStart(2, "0");
  const stamp = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}` +
    `-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return `images/${stem}-${stamp}${extension}`;
}

function toPosix(value: string): string {
  return value.split(path.sep).join("/");
}

async function exists(uri: vscode.Uri): Promise<boolean> {
  try {
    await vscode.workspace.fs.stat(uri);
    return true;
  } catch {
    return false;
  }
}
