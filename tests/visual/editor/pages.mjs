import assert from "node:assert/strict";
import path from "node:path";

// The page list adds, duplicates, deletes and moves page declarations: from
// the add button, from a page's menu, and by dragging a page.
export async function exercisePageOperations(browser, baseUrl, snapshot, output) {
  const page = await browser.newPage({ viewport: { width: 1024, height: 760 } });
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  try {
    const value = structuredClone(snapshot);
    value.page_editing = value.page_editing.map((target, index) => ({
      ...target, declaration_start: index * 100, path: value.entry_path,
    }));
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => globalThis.__messages?.some((message) => message.type === "ready"));
    await postSnapshot(page, value, 100, 1);
    const entries = page.locator(".page-entry");
    assert.equal(await entries.count(), 2);

    // The add button adds a page after the last one and shows it once built.
    await page.getByRole("button", { name: "Add page", exact: true }).click();
    const [added] = await pageEdits(page);
    assert.deepEqual(pick(added), { snapshotId: value.snapshot_id, pageId: 22, operation: "add" });
    await page.getByRole("button", { name: "Add page", exact: true }).click();
    assert.equal((await pageEdits(page)).length, 1, "a second page edit started before the first reached the source");
    await respond(page, added, { status: "applied", documentVersion: 2 });
    const grown = structuredClone(value);
    grown.snapshot_id = "pages-added";
    grown.layout.pages.push({ ...grown.layout.pages[1], id: 33, index: 3, name: "new_page" });
    grown.page_editing.push({ ...grown.page_editing[1], page_id: 33, declaration_start: 200 });
    grown.display.html += '<section class="ss-page" data-ss-page-id="33" style="width:1280pt;height:720pt"></section>';
    await postSnapshot(page, grown, 101, 2);
    await page.waitForFunction(() => document.querySelector(".toast")?.textContent === "Page added to source.");
    assert.equal(await entries.count(), 3);
    assert.equal(await page.locator(".page-entry.is-active").getAttribute("data-page-id"), "33",
      "the added page was not shown");

    // The menu opens by the page, reads from the keyboard and closes with Escape.
    await entries.nth(0).click({ button: "right" });
    const menu = page.getByRole("menu", { name: "Page 1" });
    assert.deepEqual(await menu.getByRole("menuitem").allTextContents(),
      ["Add page after", "Duplicate page", "Move up", "Move down", "Delete page"]);
    assert.equal(await menu.getByRole("menuitem", { name: "Add page after" })
      .evaluate((node) => node === document.activeElement), true);
    await page.screenshot({ path: path.join(output, "page-menu.png") });
    await page.keyboard.press("Escape");
    assert.equal(await menu.count(), 0);
    assert.equal(await entries.nth(0).evaluate((node) => node === document.activeElement), true,
      "Escape did not return focus to the page");

    await entries.nth(0).click({ button: "right" });
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("Enter");
    const duplicated = (await pageEdits(page)).at(-1);
    assert.deepEqual(pick(duplicated), { snapshotId: "pages-added", pageId: 11, operation: "duplicate" });
    await respond(page, duplicated, { status: "rejected", message: "The page could not be copied." });
    await page.waitForFunction(() => document.querySelector(".toast")?.textContent === "The page could not be copied.");

    // Moving the first page up does nothing; moving it down goes past the next page.
    await entries.nth(0).click({ button: "right" });
    await page.getByRole("menuitem", { name: "Move up" }).click();
    assert.equal(pick((await pageEdits(page)).at(-1)).operation, "duplicate", "moving the first page up sent an edit");
    await entries.nth(0).click({ button: "right" });
    await page.getByRole("menuitem", { name: "Move down" }).click();
    const down = (await pageEdits(page)).at(-1);
    assert.deepEqual(pick(down), { snapshotId: "pages-added", pageId: 11, operation: "move", beforePageId: 33 });
    await respond(page, down, { status: "rejected", message: "Reset" });

    // Dragging the last page onto the top half of the first moves it before it.
    await entries.nth(2).dragTo(entries.nth(0), { targetPosition: { x: 20, y: 4 } });
    const dragged = (await pageEdits(page)).at(-1);
    assert.deepEqual(pick(dragged), { snapshotId: "pages-added", pageId: 33, operation: "move", beforePageId: 11 });
    await respond(page, dragged, { status: "rejected", message: "Reset" });
    assert.equal(await page.locator(".is-drop-before, .is-drop-after, .is-dragging").count(), 0);

    // Deleting the page shows the page that takes its place.
    await entries.nth(2).click({ button: "right" });
    await page.getByRole("menuitem", { name: "Delete page" }).click();
    const deleted = (await pageEdits(page)).at(-1);
    assert.deepEqual(pick(deleted), { snapshotId: "pages-added", pageId: 33, operation: "delete" });
    await respond(page, deleted, { status: "applied", documentVersion: 3 });
    const shrunk = structuredClone(value);
    shrunk.snapshot_id = "pages-deleted";
    await postSnapshot(page, shrunk, 102, 3);
    await page.waitForFunction(() => document.querySelector(".toast")?.textContent === "Page deleted from source.");
    assert.equal(await page.locator(".page-entry.is-active").getAttribute("data-page-id"), "22");

    // Pages declared in another file offer no page edits.
    const imported = structuredClone(value);
    imported.snapshot_id = "pages-imported";
    imported.page_editing = imported.page_editing.map((target) => ({ ...target, path: "/workspace/other.ss" }));
    await postSnapshot(page, imported, 103, 3);
    assert.equal(await page.getByRole("button", { name: "Add page", exact: true }).count(), 0);
    await entries.nth(0).click({ button: "right" });
    assert.equal(await page.getByRole("menu").count(), 0);
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
}

function pick(message) {
  const { snapshotId, pageId, operation, beforePageId } = message;
  return { snapshotId, pageId, operation, ...(beforePageId === undefined ? {} : { beforePageId }) };
}

async function postSnapshot(page, snapshot, revision, documentVersion) {
  await page.evaluate((data) => window.dispatchEvent(new MessageEvent("message", { data })), {
    type: "snapshot", snapshot, revision, documentVersion,
  });
}

async function respond(page, message, result) {
  await page.evaluate((data) => window.dispatchEvent(new MessageEvent("message", { data })), {
    type: "pageEditResult", requestId: message.requestId, ...result,
  });
}

function pageEdits(page) {
  return page.evaluate(() => globalThis.__messages.filter((message) => message.type === "editPage"));
}
