import assert from "node:assert/strict";

// The offset labels of the constraint guides are fields: typing a value moves
// the placement so that the relation's offset becomes it.
export async function exerciseOffsetEditing(browser, baseUrl, snapshot) {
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
    await page.getByRole("button", { name: "Constraints", exact: true }).click();

    const horizontal = page.getByRole("button", { name: "Edit offset of ~ detail.left == page.left + 240" });
    assert.equal(await horizontal.textContent(), "+240");
    await horizontal.click();
    const field = page.getByRole("textbox", { name: "Offset of ~ detail.left == page.left + 240" });
    assert.equal(await field.inputValue(), "240");
    assert.equal(await field.evaluate((node) => node === document.activeElement), true);
    await field.fill("250");
    await field.press("Enter");
    assert.equal(await field.count(), 0, "Enter did not close the offset field");
    const [moved] = await translations(page);
    assert(moved, "a new offset did not move the placement");
    assert.equal(moved.mode, "relative", "an offset edit did not keep the placement's relations");
    assert.equal(moved.toBounds.x - moved.fromBounds.x, 10);
    assert.equal(moved.toBounds.y, moved.fromBounds.y);
    await page.evaluate((requestId) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "editResult", requestId, status: "rejected", message: "Reset the offset fixture" },
    })), moved.requestId);
    await page.waitForFunction(() => !document.querySelector("[data-ss-pending-translation]"));

    // Vertical offsets read upward, as the source writes them.
    const vertical = page.getByRole("button", { name: "Edit offset of ~!~ detail.top == page.top - 130" });
    await vertical.click();
    const verticalField = page.getByRole("textbox", { name: "Offset of ~!~ detail.top == page.top - 130" });
    await verticalField.fill("100");
    await verticalField.press("Enter");
    const lowered = (await translations(page)).at(-1);
    assert.equal(lowered.toBounds.y - lowered.fromBounds.y, 30);
    assert.equal(lowered.toBounds.x, lowered.fromBounds.x);
    await page.evaluate((requestId) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "editResult", requestId, status: "rejected", message: "Reset the offset fixture" },
    })), lowered.requestId);
    await page.waitForFunction(() => !document.querySelector("[data-ss-pending-translation]"));

    // Escape and an unchanged value send nothing; text that is not a number says so.
    const count = (await translations(page)).length;
    await horizontal.click();
    await field.fill("999");
    await field.press("Escape");
    assert.equal(await field.count(), 0);
    assert.equal(await page.locator(".object-sheet").count(), 1, "Escape in the field cleared the selection");
    await horizontal.click();
    await field.press("Enter");
    assert.equal((await translations(page)).length, count, "an unchanged offset sent an edit");
    await horizontal.click();
    await field.fill("wide");
    await field.press("Enter");
    assert.equal((await translations(page)).length, count);
    assert.equal(await page.locator(".toast").textContent(), "\"wide\" is not a number.");
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
}

function translations(page) {
  return page.evaluate(() =>
    globalThis.__messages.filter((message) => message.type === "translate"));
}
