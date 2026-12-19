#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { root, ssBin, withLspClient } from "../../harness.mjs";

const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-project-settings-"));
try {
  const projectFile = path.join(fixture, "ss.toml");
  const slide = path.join(fixture, "main.ss");
  await writeFile(slide, "page example\nend\n");
  const schema = JSON.parse(await readFile(path.join(root, "src/project/ss-toml.schema.json"), "utf8"));
  await withLspClient({ cwd: fixture }, async (client) => {
    await client.initialize();
    const defaults = await client.request("ss/projectSettings", {});
    assert.equal(defaults.schema, 2);
    assert.equal(defaults.kind, "ss-project-settings");
    assert.equal(defaults.entry_path, null);
    for (const [section, property] of Object.entries(schema.properties.editor.properties)) {
      const target = defaults.settings[section];
      for (const [key, value] of Object.entries(property.properties)) {
        if (key === "refresh") {
          assert.equal(target.refresh_automatically, value.properties.automatic.default);
        } else if (key === "problems") {
          assert.equal(target.show_problems, value.properties.enabled.default);
        } else {
          assert.equal(target[key], value.default, `default differs from the schema: ${section}.${key}`);
        }
      }
    }

    const valid = `project.entry = "\\u006dain.ss"
editor.lsp.enabled = false
editor.wysiwyg = { enabled = false, refresh = { automatic = false }, problems = { enabled = true } }
editor.page_guide.enabled = false
cli.jobs = 0b10
`;
    await writeFile(projectFile, valid);
    const normalized = await client.request("ss/projectSettings", { project_file: projectFile });
    assert.equal(normalized.entry_path, slide);
    assert.equal(normalized.error, undefined);
    assert.deepEqual(normalized.settings, {
      lsp: { enabled: false },
      wysiwyg: { enabled: false, refresh_automatically: false, show_problems: true },
      page_guide: { ...defaults.settings.page_guide, enabled: false },
      paste_image: defaults.settings.paste_image,
    });
    checkCli(projectFile);

    for (const [configuration, code] of [
      ["project.entry = 'main.ss'\nproject.entry = 'other.ss'", "InvalidToml"],
      ["project.entry = 'main.ss'\neditor.lsp.enabled = 1.0", "InvalidEditorSetting"],
      ["project.entry = 'main.ss'\neditor.wysiwyg.refresh.automatic = 42", "InvalidEditorSetting"],
      ["project.entry = 'main.ss'\ncli.diagnostic_level = true", "InvalidDiagnosticLevel"],
      ["project.entry = 'main.ss'\neditor.page_guide = []", "InvalidConfigTable"],
      ["project.entry = 'main.ss'\neditor.wysiwyg.unknown = false", "UnknownConfigKey"],
      ["project.entry = 'main.ss'\neditor.paste_image.path = '/abs/{ext}'", "InvalidPasteImagePath"],
      ["project.entry = 'main.ss'\neditor.paste_image.path = 'images/{name}.{ext}'", "InvalidPasteImagePath"],
      ["project.asset_base_dir = '.'", "MissingProjectEntry"],
    ]) {
      await writeFile(projectFile, configuration);
      const rejected = await client.request("ss/projectSettings", { project_file: projectFile });
      assert.equal(rejected.error?.code, code);
      assert.equal(rejected.entry_path, null);
      assert.deepEqual(rejected.settings, defaults.settings, "invalid configuration exposed partial settings");
      checkCli(projectFile, code);
    }

    await writeFile(projectFile, "project.entry = 'not-present.ss'\neditor.wysiwyg.enabled = false\n");
    const withoutDocument = await client.request("ss/projectSettings", { project_file: projectFile });
    assert.equal(withoutDocument.entry_path, path.join(fixture, "not-present.ss"));
    assert.equal(withoutDocument.settings.wysiwyg.enabled, false);
    assert.equal(withoutDocument.error, undefined, "settings lookup attempted to load the slide entry");
    assert.deepEqual(await client.request("ss/projectInfo", {}), { schema: 1, kind: "ss-project-info" }, "settings lookup created an analysis snapshot");

    await assert.rejects(client.request("ss/projectSettings", { project_file: 12 }), (error) => error.message === "-32602: Invalid params");
    await assert.rejects(client.request("ss/projectSettings", { project_file: "relative/ss.toml" }), (error) => error.message === "-32602: Invalid params");
    const missing = await client.request("ss/projectSettings", { project_file: path.join(fixture, "absent.toml") });
    assert.equal(missing.error?.code, "ProjectConfigNotFound");
    assert.ok(!missing.error.message.includes("ProjectConfigNotFound"), "settings error repeated its code in the message");
    await writeFile(projectFile, valid);
    assert.deepEqual(await client.request("ss/projectSettings", { project_file: projectFile }), normalized);
  });
} finally {
  await rm(fixture, { recursive: true, force: true });
}
console.log("Project settings: native normalization, CLI parity, schema defaults, invalid input and recovery passed");

function checkCli(projectFile, code) {
  const result = spawnSync(ssBin, ["debug", "dump", "--project", projectFile], { encoding: "utf8", timeout: 10000 });
  assert.ifError(result.error);
  if (code) {
    assert.notEqual(result.status, 0);
    assert.ok(`${result.stdout}${result.stderr}`.includes(`${code}:`));
  } else {
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`);
  }
}
