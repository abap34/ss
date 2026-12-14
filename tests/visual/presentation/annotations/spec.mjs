#!/usr/bin/env node
// Laser and pen input from the presenter view must appear live and in place on
// the projected slide, across page changes, resizes and zoom, and both views
// must share tool state and keyboard shortcuts.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdir, rm, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { withBrowser } from "../../render/capture.mjs";

const exec = promisify(execFile);
const repository = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../..");
const ss = path.resolve(process.argv[2] ?? "zig-out/bin/ss");
const output = path.join(repository, ".test-tmp/presentation-annotations-test");
// Fractions of the slide; tolerances allow for the rounded stroke caps.
const tolerance = 0.012;

await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });
await writeFile(path.join(output, "slide.ss"), `page first
current_page().speaker_notes = <<
Point at the first claim.
>>
text!("Annotations from the presenter view")
end
page second
text!("Second slide")
end
`);
const { stdout } = await exec(ss, ["present", "slide.ss", "present.html", "--no-open", "--quiet"], { cwd: output, timeout: 120_000 });
const url = stdout.trim();

await withBrowser(output, async (browser) => {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 } });
  const errors = [];
  const record = (name, target) => {
    target.on("pageerror", (error) => errors.push(`${name}: ${error.message}`));
    target.on("console", (message) => {
      if (message.type() === "error") errors.push(`${name}: ${message.text()}`);
    });
  };
  record("audience", page);
  try {
    await page.goto(url);
    await page.waitForFunction(() => document.documentElement.dataset.ssReady === "true");
    await page.waitForSelector(".presentation-overlay .presentation-content .ss-page");

    // The presenter view picks up a tool chosen before it was opened.
    await page.keyboard.press("p");
    await page.keyboard.press("s");
    const embedded = page.locator(".speaker-view");
    await embedded.waitFor();
    assert.equal(await embedded.locator('[data-speaker-action="pen"]').getAttribute("aria-pressed"), "true");
    await exerciseEmbeddedPen(page);

    const popupPromise = page.waitForEvent("popup");
    await page.keyboard.press("s");
    await embedded.locator('[data-speaker-action="window"]').click();
    const popup = await popupPromise;
    record("presenter", popup);
    await popup.locator(".speaker-current .speaker-preview > .ss-page").waitFor();
    await assertTool(page, popup, "pen");

    await exercisePenSync(page, popup);
    await exerciseLaserSync(page, popup);
    await exerciseShortcuts(page, popup);
    await exercisePageChanges(page, popup);
    await exerciseAudienceMirror(page, popup);
    await popup.close();
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
});
console.log("Presenter-view laser and pen input matched the projected slide");

async function exerciseEmbeddedPen(page) {
  const frame = page.locator(".speaker-view .speaker-current .speaker-preview");
  await drag(page, frame, [[0.2, 0.2], [0.4, 0.3]]);
  assert.equal(await frame.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 1);
  await page.keyboard.press("s");
  await page.locator(".speaker-view").waitFor({ state: "detached" });
  assert.equal(await audienceStrokes(page).count(), 1, "a stroke drawn in the inline presenter view was lost");
  await assertSamePlacement(
    await strokeFractions(page, ".presentation-ink-layer", ".presentation-ink-stroke"),
    [{ left: 0.2, top: 0.2, right: 0.4, bottom: 0.3 }], "inline presenter stroke");
  await page.keyboard.press("e");
  assert.equal(await audienceStrokes(page).count(), 0);
}

async function exercisePenSync(page, popup) {
  const frame = popup.locator(".speaker-current .speaker-preview");
  const box = await frame.boundingBox();
  await popup.mouse.move(box.x + box.width * 0.25, box.y + box.height * 0.3);
  await popup.mouse.down();
  await popup.mouse.move(box.x + box.width * 0.45, box.y + box.height * 0.4, { steps: 4 });
  // The stroke appears on the projection while the presenter is still drawing.
  const live = page.locator(".presentation-ink-layer .presentation-ink-stroke--live");
  const livePoints = () => live.evaluate((line) => line.points.numberOfItems);
  assert.equal(await live.count(), 1, "the stroke being drawn did not reach the projection");
  const drawn = await livePoints();
  assert(drawn >= 3);
  // Leaving the preview mid-stroke keeps drawing through pointer capture.
  await popup.mouse.move(box.x + box.width * 1.1, box.y + box.height * 0.5, { steps: 2 });
  assert(await livePoints() > drawn, "the stroke stopped outside the preview");
  await popup.mouse.move(box.x + box.width * 0.6, box.y + box.height * 0.55, { steps: 2 });
  await popup.mouse.up();
  assert.equal(await live.count(), 0);
  assert.equal(await audienceStrokes(page).count(), 1);
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 1);
  assert.equal(await page.locator('[data-control-kind="clear"]').isDisabled(), false);
  assert.equal(await popup.locator('[data-speaker-action="clear"]').isDisabled(), false);

  const expected = [{ left: 0.25, top: 0.3, right: 1.1, bottom: 0.55 }];
  await assertSamePlacement(await strokeFractions(page, ".presentation-ink-layer", ".presentation-ink-stroke"), expected, "projected stroke");
  await assertSamePlacement(await strokeFractions(popup, ".speaker-current .speaker-preview", ".presentation-ink-stroke"), expected, "presenter stroke");

  // Strokes are kept in page points, so they follow the projected page.
  await page.setViewportSize({ width: 900, height: 760 });
  await nextFrame(page);
  await assertSamePlacement(await strokeFractions(page, ".presentation-ink-layer", ".presentation-ink-stroke"), expected, "resized projected stroke");
  await page.setViewportSize({ width: 1200, height: 800 });
  await nextFrame(page);
  await popup.setViewportSize({ width: 900, height: 700 });
  await nextFrame(popup);
  await assertSamePlacement(await strokeFractions(popup, ".speaker-current .speaker-preview", ".presentation-ink-stroke"), expected, "resized presenter stroke");
}

async function exerciseLaserSync(page, popup) {
  await popup.locator('[data-speaker-action="laser"]').click();
  await assertTool(page, popup, "laser");
  const frame = popup.locator(".speaker-current .speaker-preview");
  const box = await frame.boundingBox();
  await popup.mouse.move(box.x + box.width * 0.7, box.y + box.height * 0.4);
  const projected = page.locator(".presentation-page > .presentation-laser-dot");
  const preview = popup.locator(".speaker-current .presentation-laser-dot");
  assert.equal(await projected.isVisible(), true, "the presenter's laser pointer did not reach the projection");
  assert.equal(await preview.isVisible(), true);
  const point = { x: 0.7, y: 0.4 };
  assertPoint(await dotFraction(page, projected, ".presentation-content .ss-page"), point, "projected laser");
  assertPoint(await dotFraction(popup, preview, ".speaker-current .speaker-preview"), point, "presenter laser");

  await popup.mouse.move(box.x + box.width * 0.3, box.y + box.height * 0.6, { steps: 3 });
  assertPoint(await dotFraction(page, projected, ".presentation-content .ss-page"), { x: 0.3, y: 0.6 }, "moved laser");

  // The pointer stays on the same slide point when the projection is resized or zoomed.
  await page.setViewportSize({ width: 1000, height: 640 });
  await nextFrame(page);
  assertPoint(await dotFraction(page, projected, ".presentation-content .ss-page"), { x: 0.3, y: 0.6 }, "resized laser");
  await page.locator(".presentation-stage").dispatchEvent("wheel", { ctrlKey: true, deltaY: -150, clientX: 300, clientY: 200 });
  await nextFrame(page);
  const zoomed = await page.locator(".presentation-content .ss-page").boundingBox();
  assert(zoomed.width > 1000, "pinch zoom had no effect");
  assertPoint(await dotFraction(page, projected, ".presentation-content .ss-page"), { x: 0.3, y: 0.6 }, "zoomed laser");
  await page.setViewportSize({ width: 1200, height: 800 });

  // Leaving the preview hides the pointer in both views.
  await popup.mouse.move(box.x + box.width * 0.5, box.y + box.height + 40);
  assert.equal(await projected.isHidden(), true);
  assert.equal(await preview.isHidden(), true);
}

async function exerciseShortcuts(page, popup) {
  const notes = popup.locator(".speaker-notes");
  // Reading notes keeps letter keys for the notes region.
  await notes.focus();
  await popup.keyboard.press("p");
  await assertTool(page, popup, "laser");
  await popup.locator(".speaker-counter").click();
  await popup.keyboard.press("p");
  await assertTool(page, popup, "pen");
  await page.keyboard.press("l");
  await assertTool(page, popup, "laser");
  await page.keyboard.press("l");
  await assertTool(page, popup, "none");
  assert.equal(await popup.locator(".speaker-current .speaker-preview").evaluate((frame) => getComputedStyle(frame).pointerEvents), "none",
    "the preview took pointer input without an active tool");
  await page.locator('[data-control-kind="pen"]').click({ force: true });
  await assertTool(page, popup, "pen");
  assert.equal(await page.locator('[data-control-kind="pen"]').evaluate((button) => button === document.activeElement), true,
    "selecting a tool rebuilt the control bar");

  assert.equal(await audienceStrokes(page).count(), 1);
  await drawInPreview(popup, [[0.1, 0.7], [0.3, 0.8]]);
  assert.equal(await audienceStrokes(page).count(), 2);
  await popup.keyboard.press(process.platform === "darwin" ? "Meta+z" : "Control+z");
  assert.equal(await audienceStrokes(page).count(), 1, "undo in the presenter view did not reach the projection");
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 1);
  await popup.keyboard.press("e");
  assert.equal(await audienceStrokes(page).count(), 0, "clearing in the presenter view did not reach the projection");
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 0);
  assert.equal(await page.locator('[data-control-kind="clear"]').isDisabled(), true);
  assert.equal(await popup.locator('[data-speaker-action="clear"]').isDisabled(), true);
}

async function exercisePageChanges(page, popup) {
  await drawInPreview(popup, [[0.2, 0.5], [0.5, 0.6]]);
  await popup.locator('[data-speaker-action="next"]').click();
  assert.equal(await page.locator(".presentation-counter").textContent(), "2 / 2");
  await popup.locator(".speaker-current .speaker-preview > .ss-page").waitFor();
  assert.equal(await audienceStrokes(page).count(), 0, "ink followed the presenter to another slide");
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 0);
  await assertTool(page, popup, "pen");
  await drawInPreview(popup, [[0.6, 0.2], [0.8, 0.35]]);
  assert.equal(await audienceStrokes(page).count(), 1);
  await assertSamePlacement(await strokeFractions(page, ".presentation-ink-layer", ".presentation-ink-stroke"),
    [{ left: 0.6, top: 0.2, right: 0.8, bottom: 0.35 }], "second slide stroke");
  await page.keyboard.press("Home");
  assert.equal(await popup.locator(".speaker-counter").textContent(), "1 / 2");
  assert.equal(await audienceStrokes(page).count(), 1);
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 1);
  await assertSamePlacement(await strokeFractions(popup, ".speaker-current .speaker-preview", ".presentation-ink-stroke"),
    [{ left: 0.2, top: 0.5, right: 0.5, bottom: 0.6 }], "first slide stroke after returning");
}

async function exerciseAudienceMirror(page, popup) {
  const bounds = await page.locator(".presentation-content .ss-page").boundingBox();
  await page.mouse.move(bounds.x + bounds.width * 0.7, bounds.y + bounds.height * 0.7);
  await page.mouse.down();
  await page.mouse.move(bounds.x + bounds.width * 0.85, bounds.y + bounds.height * 0.8, { steps: 4 });
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke--live").count(), 1,
    "the projection's stroke did not reach the presenter view while drawing");
  await page.mouse.up();
  assert.equal(await popup.locator(".speaker-ink-layer .presentation-ink-stroke").count(), 2);
  await page.keyboard.press("l");
  await page.mouse.move(bounds.x + bounds.width * 0.4, bounds.y + bounds.height * 0.45);
  const preview = popup.locator(".speaker-current .presentation-laser-dot");
  assert.equal(await preview.isVisible(), true);
  assertPoint(await dotFraction(popup, preview, ".speaker-current .speaker-preview"), { x: 0.4, y: 0.45 }, "mirrored laser");
  await popup.screenshot({ path: path.join(output, "presenter.png") });
  await page.screenshot({ path: path.join(output, "projection.png") });
}

function audienceStrokes(page) {
  return page.locator(".presentation-ink-layer .presentation-ink-stroke");
}

async function assertTool(page, popup, tool) {
  for (const name of ["laser", "pen"]) {
    const active = String(tool === name);
    assert.equal(await page.locator(`[data-control-kind="${name}"]`).getAttribute("aria-pressed"), active, `projection ${name}`);
    assert.equal(await popup.locator(`[data-speaker-action="${name}"]`).getAttribute("aria-pressed"), active, `presenter ${name}`);
  }
  assert.equal(await popup.locator(".speaker-view").getAttribute("data-tool"), tool);
  assert.equal(await page.locator(".presentation-stage").evaluate((stage, tool) =>
    stage.classList.contains("presentation-stage--pen") === (tool === "pen") &&
    stage.classList.contains("presentation-stage--laser") === (tool === "laser"), tool), true);
}

async function drawInPreview(popup, points) {
  await drag(popup, popup.locator(".speaker-current .speaker-preview"), points);
}

async function drag(target, locator, points) {
  const box = await locator.boundingBox();
  const at = ([x, y]) => [box.x + box.width * x, box.y + box.height * y];
  await target.mouse.move(...at(points[0]));
  await target.mouse.down();
  for (const point of points.slice(1)) await target.mouse.move(...at(point), { steps: 4 });
  await target.mouse.up();
}

// Rendered stroke bounds as fractions of the slide they are drawn over.
async function strokeFractions(target, containerSelector, strokeSelector) {
  return target.evaluate(([containerSelector, strokeSelector]) => {
    const container = document.querySelector(containerSelector);
    const page = container.closest(".presentation-page-surface")?.querySelector(".presentation-content .ss-page") ??
      container.querySelector(":scope > .ss-page");
    const slide = page.getBoundingClientRect();
    const layer = container.matches("svg") ? container : container.querySelector(".speaker-ink-layer");
    const area = layer.getBoundingClientRect();
    if (Math.abs(area.left - slide.left) > 1 || Math.abs(area.top - slide.top) > 1 ||
        Math.abs(area.width - slide.width) > 1 || Math.abs(area.height - slide.height) > 1) {
      throw new Error(`ink layer ${JSON.stringify(area)} does not cover the slide ${JSON.stringify(slide)}`);
    }
    return [...layer.querySelectorAll(strokeSelector)].map((line) => {
      const bounds = line.getBoundingClientRect();
      return {
        left: (bounds.left - slide.left) / slide.width,
        top: (bounds.top - slide.top) / slide.height,
        right: (bounds.right - slide.left) / slide.width,
        bottom: (bounds.bottom - slide.top) / slide.height,
      };
    });
  }, [containerSelector, strokeSelector]);
}

async function assertSamePlacement(actual, expected, label) {
  assert.equal(actual.length, expected.length, `${label}: stroke count`);
  for (const [index, bounds] of expected.entries()) {
    for (const side of ["left", "top", "right", "bottom"]) {
      assert(Math.abs(actual[index][side] - bounds[side]) <= tolerance,
        `${label}: ${side} ${actual[index][side]} is not ${bounds[side]}`);
    }
  }
}

async function dotFraction(target, dot, slideSelector) {
  const center = await dot.evaluate((element) => {
    const bounds = element.getBoundingClientRect();
    return { x: bounds.left + bounds.width / 2, y: bounds.top + bounds.height / 2 };
  });
  const slide = await target.locator(slideSelector).first().boundingBox();
  return { x: (center.x - slide.x) / slide.width, y: (center.y - slide.y) / slide.height };
}

function assertPoint(actual, expected, label) {
  assert(Math.abs(actual.x - expected.x) <= tolerance && Math.abs(actual.y - expected.y) <= tolerance,
    `${label}: ${JSON.stringify(actual)} is not ${JSON.stringify(expected)}`);
}

function nextFrame(target) {
  return target.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
}
