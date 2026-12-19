#!/usr/bin/env node
// The editor adds, duplicates, deletes and moves page declarations. Each case
// edits the same deck and checks the rebuilt page order.
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { assert, withLspClient } from "../../harness.mjs";
import { applyProtocolEdits } from "../support.mjs";

const deck = `;; The opening page
page intro
let title = text!("Intro")
end

page body
let words = text!("Body")
end

page outro
let words = text!("Outro")
end
`;

const cases = [
  { name: "add", page: "intro", operation: "add",
    order: ["intro", "new_page", "body", "outro"],
    contains: "end\n\npage new_page\nend\n\npage body" },
  { name: "duplicate", page: "body", operation: "duplicate",
    order: ["intro", "body", "body_copy", "outro"],
    contains: 'page body_copy\nlet words = text!("Body")\nend\n\npage outro' },
  { name: "delete", page: "body", operation: "delete",
    order: ["intro", "outro"],
    contains: 'text!("Intro")\nend\n\npage outro' },
  { name: "move-before", page: "outro", operation: "move", before: "intro",
    order: ["outro", "intro", "body"],
    contains: 'text!("Outro")\nend\n\n;; The opening page\npage intro' },
  { name: "move-to-end", page: "intro", operation: "move",
    order: ["body", "outro", "intro"],
    contains: 'text!("Outro")\nend\n\n;; The opening page\npage intro\nlet title = text!("Intro")\nend\n' },
  { name: "move-in-place", page: "body", operation: "move", before: "outro", rejected: /already there/ },
  { name: "last-page", source: 'page only\nlet title = text!("Only")\nend\n', page: "only", operation: "delete",
    rejected: /at least one page/ },
];

const project = await mkdtemp(path.join(os.tmpdir(), "ss-editor-pages-"));
try {
  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    for (const [index, scenario] of cases.entries()) {
      const source = scenario.source ?? deck;
      const slide = path.join(project, `pages-${index}.ss`);
      const uri = pathToFileURL(slide).toString();
      await writeFile(slide, source, "utf8");
      let diagnostics = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const initialProblems = (await diagnostics).params.diagnostics;
      assert(initialProblems.length === 0, `${scenario.name}: ${JSON.stringify(initialProblems)}`);
      let snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri } });
      const pageId = (name) => {
        const page = snapshot.layout.pages.find((candidate) => candidate.name === name);
        assert(page, `${scenario.name}: no page ${name}: ${JSON.stringify(snapshot.layout.pages)}`);
        assert(snapshot.page_editing.some((target) => target.page_id === page.id && target.path === slide),
          `${scenario.name}: page ${name} offers no page editing`);
        return page.id;
      };
      const edit = await client.request("ss/pageEdit", {
        textDocument: { uri },
        snapshot_id: snapshot.snapshot_id,
        page_id: pageId(scenario.page),
        operation: scenario.operation,
        ...(scenario.before ? { before_page_id: pageId(scenario.before) } : {}),
      });
      if (scenario.rejected) {
        assert(edit.status === "rejected" && scenario.rejected.test(edit.message), `${scenario.name}: ${JSON.stringify(edit)}`);
        continue;
      }
      assert(edit.status === "ok", `${scenario.name}: ${JSON.stringify(edit)}`);
      const updated = applyProtocolEdits(source, edit.workspace_edit?.changes?.[uri] ?? []);
      assert(updated.includes(scenario.contains), `${scenario.name}: ${JSON.stringify(updated)}`);
      diagnostics = client.waitForDiagnostics(uri);
      client.changeDocument({ uri, version: 2, text: updated });
      const problems = (await diagnostics).params.diagnostics;
      assert(problems.length === 0, `${scenario.name}: ${JSON.stringify(problems)}\n${updated}`);
      snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri } });
      const order = snapshot.layout.pages.map((page) => page.name);
      assert(JSON.stringify(order) === JSON.stringify(scenario.order),
        `${scenario.name}: page order ${JSON.stringify(order)}\n${updated}`);
    }
  });
} finally {
  await rm(project, { recursive: true, force: true });
}
console.log("editor page operation checks passed");
