import assert from "node:assert/strict";

// Arrow keys move the selection and keep its relations; undo and redo go to
// the host, which owns the source edits.
export async function exerciseKeyboardEditing(browser, baseUrl, snapshot) {
  const page = await browser.newPage({ viewport: { width: 1024, height: 760 } });
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  try {
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => globalThis.__messages?.some((message) => message.type === "ready"));
    await page.evaluate((value) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 100, snapshot: value, documentVersion: 1 },
    })), snapshot);
    await page.locator(".page-entry").nth(1).click();
    await page.locator('.object-hit[data-object-id="202"]').click();
    const activePage = () => page.locator(".page-entry.is-active small").textContent();
    assert.equal(await activePage(), "Details");

    await page.keyboard.press("ArrowRight");
    const [nudge] = await messages(page, "translate");
    assert(nudge, "an arrow key did not move the selection");
    assert.equal(nudge.nodeId, 202);
    assert.equal(nudge.mode, "relative", "an arrow key did not keep the placement's relations");
    assert.equal(nudge.toBounds.x - nudge.fromBounds.x, 1);
    assert.equal(nudge.toBounds.y, nudge.fromBounds.y);

    // Further presses while the first is in flight join it.
    await page.keyboard.press("Shift+ArrowDown");
    await page.keyboard.press("ArrowUp");
    assert.equal(await activePage(), "Details", "an arrow key switched pages under a selection");
    assert.equal((await messages(page, "translate")).length, 1,
      "a nudge was sent while another was in flight");
    await page.evaluate((requestId) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "editResult", requestId, status: "applied", documentVersion: 2 },
    })), nudge.requestId);
    const moved = { ...snapshot, snapshot_id: "nudged" };
    moved.layout = structuredClone(snapshot.layout);
    const object = moved.layout.objects.find((candidate) => candidate.id === 202);
    object.x = nudge.toBounds.x;
    await page.evaluate((value) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 101, snapshot: value, documentVersion: 2 },
    })), moved);
    await page.waitForFunction(() =>
      globalThis.__messages.filter((message) => message.type === "translate").length === 2
    );
    const joined = (await messages(page, "translate")).at(-1);
    assert.equal(joined.toBounds.y - joined.fromBounds.y, 9,
      "the queued nudges did not add up to Shift+Down then Up");

    // Without a selection, Up and Down switch pages again.
    await page.keyboard.press("Escape");
    await page.keyboard.press("ArrowUp");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Overview"
    );
    await page.keyboard.press("PageDown");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Details"
    );

    // Undo and redo are the host's; a text field keeps its own.
    await page.keyboard.press("ControlOrMeta+z");
    await page.keyboard.press("ControlOrMeta+Shift+z");
    assert.deepEqual(
      (await page.evaluate(() => globalThis.__messages.map((message) => message.type)))
        .filter((type) => type === "undo" || type === "redo"),
      ["undo", "redo"],
    );
    const zoom = page.getByRole("combobox", { name: "Zoom" });
    await zoom.focus();
    await page.keyboard.press("ControlOrMeta+z");
    assert.equal((await messages(page, "undo")).length, 1, "undo in a form control reached the host");
    await page.evaluate(() => document.activeElement?.blur());
    await page.evaluate(() => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "historyResult", direction: "undo", status: "empty" },
    })));
    assert.equal(await page.locator(".toast").textContent(), "Nothing to undo from the canvas.");
    await page.evaluate(() => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "historyResult", direction: "undo", status: "diverged" },
    })));
    assert.match(await page.locator(".toast").textContent(), /Undo in the source editor\.$/);
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
}

function messages(page, type) {
  return page.evaluate((kind) =>
    globalThis.__messages.filter((message) => message.type === kind), type);
}
