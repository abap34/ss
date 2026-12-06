import * as vscode from "vscode";
import { LoadedProject, ProjectSettingsCache } from "./projectConfig/cache";

export interface ProjectSettings {
  readonly lsp: Readonly<LspSettings>;
  readonly wysiwyg: Readonly<WysiwygSettings>;
  readonly pageGuide: Readonly<PageGuideSettings>;
  /** Absent when the language server predates `[editor.paste_image]`. */
  readonly pasteImage?: Readonly<PasteImageSettings>;
}

export interface LspSettings {
  enabled: boolean;
}

export interface WysiwygSettings {
  enabled: boolean;
  refreshAutomatically: boolean;
}

export interface PageGuideSettings {
  enabled: boolean;
}

export interface PasteImageSettings {
  /** Default save path template, e.g. `images/{stem}-{datetime}.{ext}`. */
  path: string;
}

export interface ProjectSettingsResponse {
  readonly schema: 1;
  readonly kind: "ss-project-settings";
  readonly entryPath: string | null;
  readonly settings: ProjectSettings;
  readonly error?: { readonly code: string; readonly message: string };
}

export type ProjectSettingsProvider = (projectFile: string | undefined) => Promise<ProjectSettingsResponse>;

let cache: ProjectSettingsCache | undefined;
let changeSubscription: vscode.Disposable | undefined;
let reportError: (message: string) => void = () => {};
const listeners = new Set<(files: readonly string[]) => void>();

export function initializeProjectSettings(): vscode.Disposable {
  return { dispose: () => {
    setProjectSettingsProvider(undefined);
    listeners.clear();
  } };
}

export function setProjectSettingsProvider(
  provider: ProjectSettingsProvider | undefined,
  log: (message: string) => void = () => {},
): void {
  changeSubscription?.dispose();
  cache?.dispose();
  reportError = log;
  cache = provider ? new ProjectSettingsCache(async (projectFile) => {
    const response = await provider(projectFile);
    if (response.schema !== 1) throw new Error("Unsupported project settings response");
    if (response.error) log(`${projectFile ?? "ss.toml"}: ${response.error.code}: ${response.error.message}`);
    return {
      settings: freezeSettings(response.settings),
      entry: response.entryPath ? vscode.Uri.file(response.entryPath) : undefined,
    };
  }).start() : undefined;
  changeSubscription = cache?.onDidChange(notify);
  notify();
}

export function onDidChangeProjectSettings(listener: (files: readonly string[]) => void): vscode.Disposable {
  listeners.add(listener);
  return { dispose: () => { listeners.delete(listener); } };
}

export async function projectSettings(uri: vscode.Uri | undefined): Promise<ProjectSettings | undefined> {
  return (await loadProject(uri))?.settings;
}

export async function projectEntryUri(uri: vscode.Uri | undefined): Promise<vscode.Uri | undefined> {
  return (await loadProject(uri))?.entry;
}

async function loadProject(uri: vscode.Uri | undefined): Promise<LoadedProject | undefined> {
  for (;;) {
    const active = cache;
    if (!active) return undefined;
    try {
      const result = await active.get(uri);
      if (active === cache) return result;
    } catch (error) {
      if (active === cache) {
        reportError(`Project settings could not be loaded: ${String(error)}`);
        return undefined;
      }
    }
  }
}

function notify(files: readonly string[] = []): void {
  for (const listener of [...listeners]) listener(files);
}

function freezeSettings(settings: ProjectSettings): ProjectSettings {
  Object.freeze(settings.lsp);
  Object.freeze(settings.wysiwyg);
  Object.freeze(settings.pageGuide);
  if (settings.pasteImage) Object.freeze(settings.pasteImage);
  return Object.freeze(settings);
}
