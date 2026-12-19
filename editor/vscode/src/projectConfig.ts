import * as vscode from "vscode";
import { LoadedProject, ProjectSettingsCache } from "./projectConfig/cache";

/** The editor settings of `ss.toml`, as `ss/projectSettings` reports them. */
export interface ProjectSettings {
  readonly lsp: Readonly<LspSettings>;
  readonly wysiwyg: Readonly<WysiwygSettings>;
  readonly page_guide: Readonly<PageGuideSettings>;
  /** Absent when the language server predates `[editor.paste_image]`. */
  readonly paste_image?: Readonly<PasteImageSettings>;
}

export interface LspSettings {
  enabled: boolean;
}

export interface WysiwygSettings {
  enabled: boolean;
  refresh_automatically: boolean;
  /** Mark layout problems in the WYSIWYG editor; off unless `[editor.wysiwyg.problems]` enables it. */
  show_problems: boolean;
}

export interface PageGuideSettings {
  enabled: boolean;
}

export interface PasteImageSettings {
  /** Default save path template, e.g. `images/{stem}-{datetime}.{ext}`. */
  path: string;
}

export interface ProjectSettingsResponse {
  readonly schema: 2;
  readonly kind: "ss-project-settings";
  readonly entry_path: string | null;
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
    if (response.schema !== 2) throw new Error("Unsupported project settings response");
    if (response.error) log(`${projectFile ?? "ss.toml"}: ${response.error.code}: ${response.error.message}`);
    return {
      settings: freezeSettings(response.settings),
      entry: response.entry_path ? vscode.Uri.file(response.entry_path) : undefined,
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
  Object.freeze(settings.page_guide);
  if (settings.paste_image) Object.freeze(settings.paste_image);
  return Object.freeze(settings);
}
