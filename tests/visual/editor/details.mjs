import assert from "node:assert/strict";
import path from "node:path";

// The selection bar: compact controls below the selection, clear of guide
// labels, hidden while the pointer moves the selection.
export async function exerciseObjectDetails(browser, baseUrl, snapshot, output) {
  const page = await browser.newPage({ viewport: { width: 1024, height: 760 } });
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  try {
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => globalThis.__messages?.some((message) => message.type === "ready"));
    await page.evaluate((value) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 100, snapshot: value, documentVersion: 1 },
    })), snapshot);
    await assertPageListLayout(page);
    await exercisePageCaptions(page, output);
    await page.locator(".page-entry").nth(1).click();
    await page.locator('.object-hit[data-object-id="202"]').click();
    const sheet = page.locator(".object-sheet");
    const constraints = sheet.getByRole("button", { name: "Constraints", exact: true });
    assert.equal(await constraints.getAttribute("aria-expanded"), "false");
    assert.equal(await sheet.locator(".relation-details").isVisible(), false);
    assert.equal(await page.locator(".constraint").count(), 0);
    assert.equal(await sheet.getByRole("spinbutton").count(), 0,
      "the selection bar must not offer geometry fields");
    assert.equal(await sheet.getByRole("button", { name: "Fill", exact: true }).count(), 0,
      "a placement that is not a shape must not offer style controls");
    const spacing = await sheet.locator(".sheet-heading").evaluate((bar) => ({
      height: bar.getBoundingClientRect().height,
      text: bar.innerText.replace(/\s/g, ""),
      buttons: [...bar.querySelectorAll("button")].map((button) => {
        const control = button.getBoundingClientRect();
        const icon = button.querySelector("svg").getBoundingClientRect();
        return { width: control.width, height: control.height,
          insetY: (control.height - icon.height) / 2 };
      }),
    }));
    assert(spacing.height <= 40 && spacing.buttons.every((button) =>
      button.width >= 28 && button.height >= 28 && button.insetY >= 6
    ), `selection buttons need room around their icons: ${JSON.stringify(spacing)}`);
    assert.equal(spacing.text, "3", "selection actions must be icons; only the constraint count is text");
    await assertSelectionPosition(page);
    await page.getByRole("combobox", { name: "Zoom" }).selectOption("actual");
    await assertSelectionPosition(page);
    await page.getByRole("combobox", { name: "Zoom" }).selectOption("fit");
    await assertSelectionPosition(page);
    await page.screenshot({ path: path.join(output, "selection-compact.png") });

    await exerciseLockPersistence(page);

    await constraints.click();
    assert.equal(await constraints.evaluate((node) => document.activeElement === node), true,
      "opening details lost keyboard focus");
    assert.equal(await sheet.locator(".relation-details").isVisible(), true);
    assert.equal(await page.locator(".constraint").count(), 3);
    await assertSelectionPosition(page);
    await page.screenshot({ path: path.join(output, "selection-constraints.png") });

    await page.evaluate((value) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 101, snapshot: value, documentVersion: 2 },
    })), { ...snapshot, snapshot_id: "details-refresh", generation: 11 });
    assert.equal(await constraints.getAttribute("aria-expanded"), "true");
    await constraints.focus();
    await page.keyboard.press("Escape");
    assert.equal(await constraints.getAttribute("aria-expanded"), "false",
      "Escape did not close the open panel");
    assert.equal(await page.locator(".constraint").count(), 0);
    await page.keyboard.down("Shift");
    assert.equal(await page.locator(".constraint").count(), 3,
      "relative adjustment must show its constraints temporarily");
    await page.keyboard.up("Shift");
    assert.equal(await page.locator(".constraint").count(), 0);

    await exerciseWidthReadout(page);

    await page.setViewportSize({ width: 560, height: 920 });
    await assertPageListLayout(page);
    await assertSelectionPosition(page);
    const frame = await sheet.boundingBox();
    assert(frame.x >= 0 && frame.x + frame.width <= 560,
      "compact selection bar does not fit a narrow window");
    await page.screenshot({ path: path.join(output, "selection-compact-narrow.png") });
    await constraints.click();
    const panel = await sheet.locator(".sheet-panel:not([hidden])").boundingBox();
    assert(panel.x >= 0 && panel.x + panel.width <= 560 && panel.y >= 0 && panel.y + panel.height <= 920);
    await page.screenshot({ path: path.join(output, "selection-constraints-narrow.png") });
    await sheet.getByRole("button", { name: "Close details", exact: true }).click();
    assert.equal(await sheet.count(), 1, "closing a detail panel must retain the selection");
    await sheet.getByRole("button", { name: "Lock placement", exact: true }).click();
    await sheet.getByRole("button", { name: "Unlock placement", exact: true }).click();
    assert.deepEqual(
      await sheet.locator(".sheet-heading > button, .sheet-heading > .bar-separator").evaluateAll((items) =>
        items.map((item) => item.getAttribute("aria-label") || "|")),
      ["Open in Editor", "|", "Constraints", "Lock placement"],
      "the selection bar did not lead with Open in Editor and keep the layout actions apart",
    );
    await sheet.getByRole("button", { name: "Open in Editor" }).click();
    assert(await page.evaluate(() => globalThis.__messages.some((message) => message.type === "revealSource")));
    await page.locator(".viewport").evaluate((viewport) => { viewport.scrollTop -= 25; });
    await assertSelectionPosition(page);
    const selected = page.locator('.object-hit[data-object-id="202"] > .object-hit-rect');
    const selectedBox = await selected.boundingBox();
    const start = { x: selectedBox.x + selectedBox.width / 2, y: selectedBox.y + selectedBox.height / 2 };
    await page.mouse.move(start.x, start.y);
    await page.mouse.down();
    await page.mouse.move(start.x + 25, start.y + 30, { steps: 3 });
    await nextFrames(page);
    assert.equal(await sheet.evaluate((node) => getComputedStyle(node).visibility), "hidden",
      "the selection bar must step aside while the selection moves");
    await page.mouse.up();
    await assertSelectionPosition(page);
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
}

// The page list shows thumbnails only; numbers and names stay available as
// accessible text and tooltips.
async function assertPageListLayout(page) {
  await page.waitForFunction(() => [...document.querySelectorAll(".page-thumbnail")].every((thumbnail) => {
    const preview = thumbnail.querySelector(".ss-page");
    return preview && Math.abs(preview.getBoundingClientRect().width - thumbnail.clientWidth) < 1;
  }));
  const entries = await page.locator(".page-entry").evaluateAll((rows) => rows.map((row) => {
    const preview = row.querySelector(".page-thumbnail").getBoundingClientRect();
    const box = row.getBoundingClientRect();
    return { previewWidth: preview.width, rowWidth: box.width, rowHeight: box.height,
      previewHeight: preview.height, title: row.title,
      name: row.querySelector("small").textContent,
      visibleText: row.innerText.trim() };
  }));
  assert(entries.every((item, index) => item.previewWidth >= 80 &&
    Math.abs(item.previewWidth - item.rowWidth) < 1 &&
    Math.abs(item.previewHeight - item.rowHeight) < 1 &&
    item.title.startsWith(`${index + 1}. `) && item.name.length > 0),
  `page rows must be thumbnails with their number and name as text alternatives: ${JSON.stringify(entries)}`);
}

async function exercisePageCaptions(page, output) {
  const zoom = page.getByRole("combobox", { name: "Zoom" });
  const caption = page.locator(".page-caption").first();
  await zoom.selectOption("actual");
  assert.equal(await caption.isVisible(), true);
  for (const scale of [0.51, 0.49]) {
    await zoom.selectOption("actual");
    await page.locator(".viewport").evaluate((viewport, scale) => viewport.dispatchEvent(
      new WheelEvent("wheel", { bubbles: true, cancelable: true, ctrlKey: true,
        deltaY: -Math.log(scale) / 0.004 }),
    ), scale);
    assert.equal(await caption.isVisible(), scale > 0.5,
      "canvas names must disappear when displayed pages shrink below 640 by 360 pixels");
  }
  const gap = await page.locator(".page-shell").evaluateAll((shells) =>
    shells[1].getBoundingClientRect().top - shells[0].getBoundingClientRect().bottom
  );
  assert.equal(gap, 20, "hidden page names still reserved a large gap");
  assert.equal(await page.locator(".page-entry-label small").first().textContent(), "Overview",
    "hiding canvas names removed sidebar navigation labels");
  await page.screenshot({ path: path.join(output, "small-pages.png") });
  await zoom.selectOption("actual");
  assert.equal(await caption.isVisible(), true, "enlarging pages did not restore their names");
  await zoom.selectOption("fit");
  await page.setViewportSize({ width: 500, height: 760 });
  await page.waitForFunction(() => document.querySelector(".page-caption")?.hidden === true);
  await page.setViewportSize({ width: 1024, height: 760 });
  await page.waitForFunction(() => document.querySelector(".page-caption")?.hidden === false);
}

async function exerciseLockPersistence(page) {
  const sheet = page.locator(".object-sheet");
  const constraints = sheet.getByRole("button", { name: "Constraints", exact: true });
  await constraints.click();
  const retained = await sheet.elementHandle();
  const lock = await sheet.locator(".object-lock-button").elementHandle();
  const panel = await sheet.locator(".relation-details").elementHandle();
  const viewport = await page.locator(".viewport").elementHandle();
  const canvas = await page.locator(".page-shell .ss-pdf > canvas").first().elementHandle();
  for (const locked of [true, false, true, false]) {
    await lock.click();
    assert.equal(await retained.evaluate((node) => node.isConnected &&
      getComputedStyle(node).visibility === "visible"), true,
    "toggling a lock removed or hid the selection toolbar");
    assert.equal(await lock.evaluate((node) => document.activeElement === node), true,
      "toggling a lock lost keyboard focus");
    assert.equal(await lock.evaluate((node) => node.getAttribute("aria-pressed")), String(locked));
    assert.equal(await panel.evaluate((node) => node.isConnected), true,
      "toggling a lock replaced the open detail controls");
    assert.equal(await constraints.getAttribute("aria-expanded"), "true");
    assert.equal(await page.locator('.object-hit[data-object-id="202"] .component-width-handle')
      .getAttribute("aria-disabled"), String(locked), "a lock did not reach the width handle");
    assert.equal(await viewport.evaluate((node) => node.isConnected), true,
      "toggling a lock replaced the viewport");
    assert.equal(await canvas.evaluate((node) => node.isConnected), true,
      "toggling a lock recreated an unrelated PDF canvas");
  }
  await page.getByRole("button", { name: "Outline", exact: true }).click();
  await page.waitForFunction(() =>
    getComputedStyle(document.querySelector(".object-sheet")).visibility === "visible"
  );
  const outlineSheet = await sheet.elementHandle();
  const outlineLock = page.getByRole("button", { name: "Lock Detail", exact: true });
  await outlineLock.click();
  assert.equal(await outlineSheet.evaluate((node) => node.isConnected), true,
    "locking from the outline replaced the selected object's controls");
  assert.equal(await sheet.getByRole("button", { name: "Unlock placement", exact: true })
    .getAttribute("aria-pressed"), "true");
  assert.equal(await page.getByRole("button", { name: "Unlock Detail", exact: true })
    .getAttribute("aria-pressed"), "true");
  await sheet.getByRole("button", { name: "Unlock placement", exact: true }).click();
  assert.equal(await outlineLock.getAttribute("aria-pressed"), "false",
    "unlocking from the toolbar did not refresh the outline");
  await constraints.click();
  await page.getByRole("button", { name: "Pages", exact: true }).click();
}

// Dragging the width handle hides the bar and shows the size it would apply.
async function exerciseWidthReadout(page) {
  const handle = await page.locator('.object-hit[data-object-id="202"] .component-width-handle').boundingBox();
  const start = { x: handle.x + handle.width / 2, y: handle.y + handle.height / 2 };
  await page.mouse.move(start.x, start.y);
  await page.mouse.down();
  await page.mouse.move(start.x + 40, start.y, { steps: 4 });
  await nextFrames(page);
  const readout = page.locator(".resize-readout");
  assert.match(await readout.textContent(), /^\d+(\.\d+)? × 120$/,
    "a width drag did not show the size it would apply");
  assert.equal(await page.locator(".object-sheet").evaluate((node) => getComputedStyle(node).visibility),
    "hidden", "the selection bar stayed over the canvas during a width drag");
  await page.keyboard.press("Escape");
  await page.mouse.up();
  await nextFrames(page);
  assert.equal(await readout.count(), 0, "the size readout outlived the width drag");
  await assertSelectionPosition(page);
}

async function nextFrames(page) {
  await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
}

// Below the selection with a fixed gap, above when there is no room below,
// always inside the canvas and clear of guide values.
async function assertSelectionPosition(page) {
  await nextFrames(page);
  const geometry = await page.locator(".object-sheet").evaluate((sheet) => {
    const bar = sheet.querySelector(".sheet-heading").getBoundingClientRect();
    const object = document.querySelector(`.object-hit[data-object-id="${sheet.dataset.objectId}"] > .object-hit-rect`).getBoundingClientRect();
    const view = document.querySelector(".viewport").getBoundingClientRect();
    const labels = [...document.querySelectorAll(".constraint-offset")]
      .map((label) => label.getBoundingClientRect().toJSON());
    return { bar: bar.toJSON(), object: object.toJSON(), view: view.toJSON(), labels,
      side: sheet.dataset.side, visibility: getComputedStyle(sheet).visibility };
  });
  const { bar, object, view, labels, side } = geometry;
  assert.equal(geometry.visibility, "visible", `selection toolbar is hidden: ${JSON.stringify(geometry)}`);
  assert(bar.left >= view.left && bar.right <= view.right && bar.top >= view.top && bar.bottom <= view.bottom,
    `selection toolbar escaped the viewport: ${JSON.stringify(geometry)}`);
  assert(labels.every((label) => bar.right <= label.left || bar.left >= label.right ||
    bar.bottom <= label.top || bar.top >= label.bottom),
  `selection toolbar covered a guide value: ${JSON.stringify(geometry)}`);
  const roomBelow = object.bottom + 12 + bar.height <= view.bottom - 8;
  if (roomBelow && labels.length === 0) {
    assert.equal(side, "below", `toolbar did not prefer the space below: ${JSON.stringify(geometry)}`);
    assert(Math.abs(bar.top - object.bottom - 12) < 2,
      `toolbar did not keep its gap below the selection: ${JSON.stringify(geometry)}`);
  } else if (side === "above") {
    assert(bar.bottom <= object.top - 11, `toolbar overlapped the selection: ${JSON.stringify(geometry)}`);
  }
}
