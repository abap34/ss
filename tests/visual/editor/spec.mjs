#!/usr/bin/env node
import assert from "node:assert/strict";
import { cp, mkdir, readdir, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { pdfAsset } from "../render/assets.mjs";
import { withBrowser } from "../render/capture.mjs";
import { exerciseBuildDiagnosticMessages } from "./diagnostics.mjs";
import { editorSnapshot, testDocument } from "./fixture.mjs";
import { exerciseTranslationLifecycle } from "./translation.mjs";
import { exerciseRelativeAdjustment } from "./relative-adjustment.mjs";
import { exerciseObjectDrag } from "./drag.mjs";
import { exerciseSnapping } from "./snapping.mjs";
import { exerciseObjectDetails } from "./details.mjs";
import { exerciseKeyboardEditing } from "./keyboard.mjs";
import { exerciseLayoutProblems } from "./problems.mjs";
import { exerciseOffsetEditing } from "./offsets.mjs";
import { exercisePageOperations } from "./pages.mjs";
import { exerciseRestart } from "./restart.mjs";
import { exerciseThumbnails } from "./thumbnails.mjs";
import { exercisePdfViewportLifecycle } from "./pdf-lifecycle.mjs";
import { exercisePageWindow } from "./viewport.mjs";
import { exercisePageNavigation } from "./navigation.mjs";
import { exerciseSelectionClearing } from "./selection.mjs";
import { exerciseRetainedUpdates, exercisePdfUpdates, exerciseContinuousEdits } from "./updates.mjs";

const repository = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const source = path.join(repository, "editor/vscode/media/editor");
const output = path.join(repository, ".test-tmp/editor-ui-test");
const require = createRequire(import.meta.url);
const esbuild = require(path.join(repository, "editor/vscode/node_modules/esbuild"));

await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });
for (const entry of await readdir(source, { withFileTypes: true })) {
  await cp(path.join(source, entry.name), path.join(output, entry.name), { recursive: entry.isDirectory() });
}
await mkdir(path.join(output, "out/render"), { recursive: true });
await mkdir(path.join(output, "out/pdfjs"), { recursive: true });
const pdfSourceRoot = path.join(repository, "src/render/html/pdf");
await esbuild.build({
  entryPoints: [path.join(pdfSourceRoot, "index.js")],
  bundle: true,
  outfile: path.join(output, "out/render/pdf.js"),
  format: "esm",
  platform: "browser",
  target: "chrome120",
  plugins: [{
    name: "ss-pdf-runtime-imports",
    setup(build) {
      build.onResolve({ filter: /^@ss\/pdf\/[^/]+$/ }, (args) => ({
        path: path.join(pdfSourceRoot, `${args.path.slice("@ss/pdf/".length)}.js`),
      }));
    },
  }],
});
await esbuild.build({
  entryPoints: [path.join(repository, "src/render/html/presentation.js")],
  bundle: true,
  outfile: path.join(output, "out/render/presentation.js"),
  format: "esm",
  platform: "browser",
  plugins: [{ name: "ss-dom", setup(build) {
    build.onResolve({ filter: /^@ss\/dom$/ }, () => ({ path: path.join(repository, "src/render/html/dom.js") }));
    build.onResolve({ filter: /^@ss\/speaker$/ }, () => ({ path: path.join(repository, "src/render/html/speaker.js") }));
  } }],
});
for (const name of ["text.js", "dom.js", "presentation.css"]) {
  await cp(path.join(repository, "src/render/html", name), path.join(output, "out/render", name));
}
await cp(path.join(repository, "third_party/pdfjs/pdf.mjs"), path.join(output, "out/pdfjs/pdf.mjs"));
await cp(path.join(repository, "third_party/pdfjs/pdf.worker.mjs"), path.join(output, "out/pdfjs/pdf.worker.mjs"));
await writeFile(path.join(output, "asset.pdf"), pdfAsset());
await writeFile(path.join(output, "index.html"), testDocument(), "utf8");
await writeFile(path.join(output, "thumbnails.html"),
  '<!doctype html><meta charset="utf-8"><link rel="stylesheet" href="main.css">');

await withBrowser(output, async (browser, baseUrl) => {
  await exerciseRetainedUpdates(browser, baseUrl, editorSnapshot());
  await exercisePdfUpdates(browser, baseUrl, editorSnapshot());
  await exerciseContinuousEdits(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--updates-only")) {
    console.log("WYSIWYG retained update checks passed.");
    return;
  }
  await exerciseSelectionClearing(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--selection-only")) {
    console.log("WYSIWYG selection clearing checks passed.");
    return;
  }
  await exercisePageNavigation(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--navigation-only")) {
    console.log("WYSIWYG page source navigation checks passed.");
    return;
  }
  await exercisePdfViewportLifecycle(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--pdf-lifecycle-only")) {
    console.log("WYSIWYG PDF viewport lifecycle checks passed.");
    return;
  }
  await exercisePageWindow(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--viewport-only")) {
    console.log("WYSIWYG bounded page window checks passed.");
    return;
  }
  await exerciseThumbnails(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--thumbnails-only")) {
    console.log("WYSIWYG lightweight thumbnail checks passed.");
    return;
  }
  await exerciseRestart(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--restart-only")) {
    console.log("WYSIWYG restart UI checks passed.");
    return;
  }
  await exerciseObjectDetails(browser, baseUrl, editorSnapshot(), output);
  if (process.argv.includes("--details-only")) {
    console.log("WYSIWYG compact object details checks passed.");
    return;
  }
  await exerciseKeyboardEditing(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--keyboard-only")) {
    console.log("WYSIWYG keyboard editing checks passed.");
    return;
  }
  await exerciseLayoutProblems(browser, baseUrl, editorSnapshot(), output);
  if (process.argv.includes("--problems-only")) {
    console.log("WYSIWYG layout problem checks passed.");
    return;
  }
  await exerciseOffsetEditing(browser, baseUrl, editorSnapshot());
  if (process.argv.includes("--offsets-only")) {
    console.log("WYSIWYG offset editing checks passed.");
    return;
  }
  await exercisePageOperations(browser, baseUrl, editorSnapshot(), output);
  if (process.argv.includes("--pages-only")) {
    console.log("WYSIWYG page operation checks passed.");
    return;
  }
  if (!process.argv.includes("--drag-only") && !process.argv.includes("--relative-adjustment-only")) {
    await exerciseSnapping(browser, baseUrl, editorSnapshot(), output);
  }
  if (process.argv.includes("--snapping-only")) {
    console.log("WYSIWYG snapping UI checks passed.");
    return;
  }
  if (!process.argv.includes("--relative-adjustment-only")) {
    await exerciseObjectDrag(browser, baseUrl, editorSnapshot());
  }
  if (process.argv.includes("--drag-only")) {
    console.log("WYSIWYG object drag checks passed.");
    return;
  }
  await exerciseRelativeAdjustment(browser, baseUrl, editorSnapshot(), output);
  if (process.argv.includes("--relative-adjustment-only")) {
    console.log("WYSIWYG relative adjustment checks passed.");
    return;
  }
  await exerciseBuildDiagnosticMessages(browser, baseUrl, editorSnapshot());
  await exerciseDeferredSnapshotDuringDrag(browser, baseUrl, editorSnapshot());
  const page = await browser.newPage({ viewport: { width: 560, height: 920 } });
  let releasePdfRequest;
  try {
    let pdfRequests = 0;
    const pdfRequestGate = new Promise((resolve) => {
      releasePdfRequest = resolve;
    });
    await page.route("**/asset.pdf", async (route) => {
      await pdfRequestGate;
      await route.continue();
    });
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.endsWith("/asset.pdf")) pdfRequests += 1;
    });
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => globalThis.__messages?.some((message) => message.type === "ready"));
    assert.equal(await page.locator(".sidebar").count(), 0,
      "a narrow webview did not start with the page list folded");
    await page.getByRole("button", { name: "Pages", exact: true }).click();
    await expectBuildStatus(page, "starting", "Starting…");
    await postBuildStatus(page, 100, "building");
    await expectBuildStatus(page, "building", "Building…");
    const current = editorSnapshot();
    await postSnapshot(page, 100, current);
    await expectBuildStatus(page, "complete", "Build complete");
    assert.equal(await page.locator(".build-status-duration").textContent(), "1.2 s");
    assert.equal(
      await page.locator(".build-status-duration").getAttribute("title"),
      "Build time: 1.2 s",
    );
    await page.waitForSelector('.page-shell[data-page-id="11"]');
    await page.waitForFunction(() => document.getElementById("app")?.dataset.ssTextAligned === "true");
    assert.match(
      await page.locator(".ss-text-run[data-ss-baseline-y]").first().getAttribute("style"),
      /top:\s*calc\(/,
      "editor preview did not align an HTML text run to its IR baseline",
    );
    assert.equal(await page.locator(".ss-pdf > canvas").count(), 0,
      "editor exposed an empty PDF canvas while the source was loading");
    releasePdfRequest();
    await page.waitForFunction(() => {
      const placements = [...document.querySelectorAll(".ss-pdf")];
      return placements.length === 2 && placements.every((placement) =>
        placement.dataset.ssPdfRendered === "true" || placement.dataset.error
      );
    });
    const pdfErrors = await page.locator(".ss-pdf[data-error]").evaluateAll((placements) =>
      placements.map((placement) => placement.dataset.error)
    );
    assert.deepEqual(pdfErrors, [], `editor PDF rendering failed: ${pdfErrors.join("; ")}`);
    assert.equal(await page.locator(".ss-pdf[data-ss-pdf-rendered='true']").count(), 2,
      "editor PDF rendering did not complete");

    assert.equal(await page.locator(".page-entry").count(), 2, "page sidebar omitted a page");
    assert.equal(await page.locator(".page-thumbnail .ss-page").count(), 2, "page thumbnails did not reuse shared HTML pages");
    assert.equal(await page.locator(".page-shell").count(), 2, "editor omitted a page from continuous display");
    const firstPageSource = page.locator('.page-shell[data-page-id="11"] .page-source-button');
    assert.equal(await firstPageSource.textContent(), "Open in Editor");
    await firstPageSource.click();
    assert.deepEqual(await lastMessage(page, "revealSource"), {
      type: "revealSource",
      path: "/workspace/slide.ss",
      start: 0,
      end: 30,
    });
    assert.equal(await page.locator('.page-shell[data-page-id="11"] .ss-item[data-ss-node-id="101"]').count(), 1,
      "central preview did not reuse the shared HTML item");
    assert.equal(pdfRequests, 1, "central preview loaded the same PDF more than once");
    assert.equal(await page.locator(".page-thumbnail canvas").count(), 0,
      "page thumbnails retained a PDF canvas");
    assert.equal(await page.locator(".page-thumbnail .ss-pdf > img").count(), 1,
      "page thumbnail omitted the fixed PDF image");
    assert.equal(await page.locator(".page-thumbnail .ss-pdf > img").evaluate((image) =>
      image.naturalWidth), 256, "PDF thumbnail did not use a fixed resolution");
    assert.equal(await page.locator('.page-shell[data-page-id="11"] .ss-pdf .textLayer').count(), 0,
      "central editor preview created an unreachable PDF text layer");
    await page.setViewportSize({ width: 1200, height: 920 });
    await page.waitForFunction(() =>
      !document.querySelector(".viewport")?.classList.contains("viewport--rulers-hidden")
    );
    assert(!((await page.locator(".ruler-tick small").allTextContents()).includes("0")), "rulers displayed a zero label");
    const verticalRulerPositions = await page.locator(".ruler--vertical small").evaluateAll((labels) =>
      Object.fromEntries(labels.map((label) => [
        label.textContent,
        label.parentElement.getBoundingClientRect().top,
      ]))
    );
    assert(verticalRulerPositions[100] > verticalRulerPositions[700],
      "vertical ruler values did not increase upward from the page bottom");

    const selectTool = page.getByRole("button", { name: "Select" });
    assert.equal(await selectTool.locator("svg.pointer-mode-icon--select").count(), 1,
      "selection mode did not use its toolbar SVG icon");
    const zoom = page.locator('.zoom-select[aria-label="Zoom"]');
    const shell = page.locator('.page-shell[data-page-id="11"]');
    assert.equal(await zoom.inputValue(), "fit",
      "the editor did not start in fit zoom mode");
    assert.match(await zoom.locator('option[value="fit"]').textContent(), /^Fit \d+%$/,
      "fit zoom did not report its current percentage");
    const fitScale = await shell.evaluate((node) =>
      Number(node.style.getPropertyValue("--preview-scale"))
    );
    const fitWidth = (await shell.boundingBox()).width;
    assert.equal(await page.getByRole("button", { name: /Zoom (in|out)/ }).count(), 0,
      "the toolbar retained button-based zoom controls");
    await dispatchPinch(page, -120);
    await page.waitForFunction((previousScale) =>
      Number(document.querySelector('.page-shell[data-page-id="11"]')
        ?.style.getPropertyValue("--preview-scale")) > previousScale,
    fitScale);
    const enlargedScale = await shell.evaluate((node) =>
      Number(node.style.getPropertyValue("--preview-scale"))
    );
    assert.equal(await zoom.inputValue(), "manual",
      "zooming in did not switch to a manual percentage");
    assert(enlargedScale > fitScale,
      "pinching out did not enlarge the page");
    assert(enlargedScale / fitScale > 1.5,
      "pinch zoom sensitivity remained too low for a deliberate gesture");
    await dispatchPinch(page, 120);
    await page.waitForFunction((previousScale) =>
      Number(document.querySelector('.page-shell[data-page-id="11"]')
        ?.style.getPropertyValue("--preview-scale")) < previousScale,
    enlargedScale);
    assert(Math.abs((await shell.boundingBox()).width - fitWidth) < 2,
      "pinching in did not reverse the previous pinch");
    await zoom.selectOption("actual");
    await page.waitForFunction(() =>
      document.querySelector('.page-shell[data-page-id="11"]')
        ?.style.getPropertyValue("--preview-scale") === "1"
    );
    assert(Math.abs((await shell.boundingBox()).width - 1280) < 1,
      "100% zoom did not map one page point to one CSS pixel");
    const centerBeforeZoom = await horizontalViewportCenterRatio(page);
    await dispatchPinch(page, -90);
    const centerAfterZoom = await horizontalViewportCenterRatio(page);
    assert(Math.abs(centerAfterZoom - centerBeforeZoom) < 0.01,
      "pinch zoom changed the horizontal point under its anchor");

    const panTool = page.getByRole("button", { name: "Pan view" });
    assert.equal(await panTool.locator("svg.pointer-mode-icon--pan").count(), 1,
      "view movement mode did not use its toolbar SVG icon");
    assert.equal((await panTool.textContent()).trim(), "",
      "view movement mode retained a text or emoji glyph");
    await panTool.click();
    assert.equal(await panTool.getAttribute("aria-pressed"), "true",
      "the view movement mode did not activate");
    assert.equal(await page.locator(".object-hit").count(), 0,
      "view movement mode retained object editing hit targets");
    const viewport = page.locator(".viewport");
    const panStart = await viewport.evaluate((node) => {
      node.scrollLeft = Math.max(0, node.scrollWidth - node.clientWidth) * 0.25;
      node.scrollTop = Math.max(0, node.scrollHeight - node.clientHeight) * 0.25;
      return { left: node.scrollLeft, top: node.scrollTop };
    });
    const viewportBox = await viewport.boundingBox();
    assert(viewportBox, "the editor viewport had no interactive bounds");
    await page.mouse.move(
      viewportBox.x + viewportBox.width * 0.55,
      viewportBox.y + viewportBox.height * 0.55,
    );
    await page.mouse.down();
    await page.mouse.move(
      viewportBox.x + viewportBox.width * 0.55 - 70,
      viewportBox.y + viewportBox.height * 0.55 - 55,
      { steps: 3 },
    );
    await page.mouse.up();
    const panEnd = await viewport.evaluate((node) => ({
      left: node.scrollLeft,
      top: node.scrollTop,
    }));
    assert(panEnd.left > panStart.left && panEnd.top > panStart.top,
      `dragging in view movement mode did not move the viewpoint: ${JSON.stringify({ panStart, panEnd })}`);
    await selectTool.click();
    assert((await page.locator(".object-hit").count()) > 0,
      "selection mode did not restore object editing hit targets");
    await zoom.selectOption("fit");
    await page.waitForFunction((expectedScale) =>
      Math.abs(Number(document.querySelector('.page-shell[data-page-id="11"]')
        ?.style.getPropertyValue("--preview-scale")) - expectedScale) < 0.001,
    fitScale);

    assert.equal(await page.locator(".insert-style-bar").count(), 0,
      "selection mode displayed shape or icon color controls");
    await zoom.focus();
    await page.keyboard.press("l");
    assert.equal(await selectTool.getAttribute("aria-pressed"), "true",
      "the line shortcut activated while a form control had focus");

    const shapePicker = page.locator(".shape-picker");
    await shapePicker.locator("summary").click();
    assert.equal(await page.locator(".shape-picker-panel").isVisible(), true,
      "shape gallery did not open from the toolbar");
    assert.deepEqual(
      await shapePicker.locator(".shape-picker-section > strong").allTextContents(),
      ["Lines", "Basic shapes"],
      "shape gallery did not separate line and basic shape tools",
    );
    assert.equal(
      await shapePicker.getByRole("button", { name: "Block arrow" }).count(),
      1,
      "the block arrow tool was not distinguished from a line arrow",
    );
    assert.equal(
      await shapePicker.getByRole("button", { name: "Speech bubble" }).count(),
      1,
      "the shape gallery omitted the speech bubble",
    );
    assert.equal(
      await shapePicker.getByRole("button", { name: "Elbow line" }).count(),
      1,
      "the shape gallery omitted the elbow line",
    );
    assert.equal(
      await shapePicker.getByRole("button", { name: "Line" })
        .locator(".shape-choice-shortcut").textContent(),
      "L",
      "the line shortcut was not discoverable from the gallery",
    );
    const rectangleTool = shapePicker.getByRole("button", { name: "Rectangle" });
    assert.equal(await rectangleTool.isEnabled(), true,
      "an editable page disabled its rectangle tool");
    const rectangleTile = await rectangleTool.boundingBox();
    assert(rectangleTile?.width >= 70 && rectangleTile?.height >= 70,
      `shape gallery tile was too small: ${JSON.stringify(rectangleTile)}`);
    await rectangleTool.click();
    const insertionStyle = page.locator(".insert-style-bar");
    await insertionStyle.waitFor({ state: "visible" });
    assert.equal(await insertionStyle.getAttribute("aria-label"), "Style of new shapes");
    const insertionBox = await insertionStyle.boundingBox();
    const pickerBox = await shapePicker.locator("summary").boundingBox();
    assert(insertionBox.y >= pickerBox.y + pickerBox.height && insertionBox.y - pickerBox.y - pickerBox.height < 12,
      "the style of new shapes did not open under the shape tool");
    await insertionStyle.getByRole("button", { name: "Stroke style", exact: true }).click();
    await insertionStyle.getByRole("button", { name: "Dotted" }).click();
    const placement = page.locator('.page-shell[data-page-id="11"] .shape-placement-hit');
    const placementBox = await placement.boundingBox();
    assert(placementBox, "shape placement layer was not rendered");
    const startX = placementBox.x + placementBox.width * 0.2;
    const startY = placementBox.y + placementBox.height * 0.25;
    const endX = placementBox.x + placementBox.width * 0.42;
    const endY = placementBox.y + placementBox.height * 0.48;
    await page.mouse.move(startX, startY);
    await page.mouse.down();
    await page.mouse.move(endX, endY, { steps: 3 });
    assert.equal(await page.locator(".shape-placement-ghost").count(), 1,
      "shape drag did not display its provisional bounds");
    await page.mouse.up();
    const inserted = await lastMessage(page, "insertShape");
    assert(inserted, "shape placement did not send an insertion request");
    assert.equal(inserted.pageId, 11);
    assert.equal(inserted.kind, "rectangle");
    assert(inserted.bounds.width > 4 && inserted.bounds.height > 4,
      `shape placement sent invalid bounds: ${JSON.stringify(inserted.bounds)}`);
    assert.deepEqual(inserted.fill, {
      enabled: true,
      color: "#e8f1ff",
      opacity: 1,
    });
    assert.deepEqual(inserted.stroke, {
      enabled: true,
      color: "#2563eb",
      width: 1.6,
      style: "dotted",
    });
    const provisional = page.locator(".shape-placement-preview");
    assert.equal(await provisional.count(), 1,
      "the provisional shape disappeared before the source edit was reflected");
    assert.equal(await provisional.evaluate((node) => getComputedStyle(node).fill), "rgb(232, 241, 255)",
      "the provisional shape did not use the requested fill color");
    assert.match(await provisional.evaluate((node) => getComputedStyle(node).strokeDasharray), /1\.6px.*4px/,
      "the provisional shape did not use the requested dotted stroke");
    await shapePicker.locator("summary").click();
    assert.equal(await shapePicker.getByRole("button", { name: "Circle" }).isEnabled(), true,
      "a pending insertion disabled choosing the next drawing tool");
    await postShapeEditResult(page, {
      requestId: inserted.requestId,
      operation: "insert",
      status: "rejected",
    });
    await page.waitForFunction(() =>
      document.querySelector('.shape-tool[aria-label="Select"]')
        ?.getAttribute("aria-pressed") === "true"
    );
    assert.equal(await page.locator(".shape-placement-preview").count(), 0,
      "a rejected provisional shape remained on the page");

    const iconPicker = page.locator(".icon-picker");
    assert.equal(await iconPicker.locator(".icon-picker-placeholder").count(), 1,
      "the icon picker header did not use its neutral collection marker");
    const placeholderSize = await iconPicker.locator(".icon-picker-placeholder")
      .evaluate((node) => {
        const bounds = node.getBoundingClientRect();
        return { width: bounds.width, height: bounds.height };
      });
    assert.deepEqual(placeholderSize, { width: 12, height: 12 },
      "the icon picker marker did not reserve its full visible area");
    await iconPicker.locator("summary").click();
    assert.equal(await page.locator(".icon-picker-panel").isVisible(), true,
      "icon gallery did not open from the toolbar");
    assert.deepEqual(
      await iconPicker.locator(".icon-style-tab").allTextContents(),
      ["All", "Solid", "Regular", "Brands"],
      "icon gallery did not expose its style filters",
    );
    await page.waitForFunction(() =>
      globalThis.__messages.some((message) => message.type === "queryIcons")
    );
    const initialIconQuery = await lastMessage(page, "queryIcons");
    assert(initialIconQuery, "opening the icon gallery did not request the catalog");
    assert.equal(initialIconQuery.query, "");
    assert.equal(initialIconQuery.style, "all");
    assert.equal(initialIconQuery.category, "all");
    assert.equal(initialIconQuery.offset, 0);
    await postIconCatalogError(page, initialIconQuery.requestId,
      "Icon catalog is temporarily unavailable.");
    const retryIcons = iconPicker.getByRole("button", { name: "Retry" });
    await retryIcons.waitFor();
    assert.match(await iconPicker.locator(".icon-catalog-status").textContent(),
      /temporarily unavailable/,
      "icon catalog failure was not shown inside the picker");
    await retryIcons.click();
    await page.waitForFunction((previousRequestId) =>
      globalThis.__messages.some((message) =>
        message.type === "queryIcons" && message.requestId > previousRequestId
      ), initialIconQuery.requestId);
    const retriedIconQuery = await lastMessage(page, "queryIcons");
    assert.equal(retriedIconQuery.offset, 0);
    const iconSearch = iconPicker.getByRole("searchbox", { name: "Search icon names" });
    await iconSearch.fill("star");
    await page.waitForFunction((previousRequestId) =>
      globalThis.__messages.some((message) =>
        message.type === "queryIcons" &&
        message.requestId > previousRequestId &&
        message.query === "star" &&
        message.style === "all"
      ), retriedIconQuery.requestId);
    const searchedIconQuery = await lastMessage(page, "queryIcons");
    assert.equal(searchedIconQuery.offset, 0);
    assert.equal(searchedIconQuery.category, "all");
    const starIcon = {
      id: "fa-solid:star",
      name: "star",
      style: "solid",
      svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><path fill="currentColor" d="M256 32L320 192L480 192L352 288L400 448L256 352L112 448L160 288L32 192L192 192Z"/></svg>',
    };
    await postIconCatalog(page, searchedIconQuery.requestId, {
      schema: 1,
      collection: "fontawesome-free",
      version: "7.2.0",
      query: "star",
      style: "all",
      category: "all",
      offset: 0,
      total_available: 2141,
      total_matches: 61,
      has_more: true,
      categories: [
        { id: "animals", label: "Animals" },
        { id: "shapes", label: "Shapes" },
      ],
      icons: [
        starIcon,
        ...Array.from({ length: 59 }, (_, index) => ({
          id: `fa-solid:test-icon-${index}`,
          name: `test-icon-${index}`,
          style: "solid",
          svg: starIcon.svg,
        })),
      ],
    });
    await page.waitForFunction(() =>
      document.querySelector(".icon-catalog-status")?.textContent === "60 of 61 icons"
    );
    const starPreview = iconPicker.getByRole("button", { name: "star, solid" })
      .locator(".icon-choice-preview");
    assert.equal(await starPreview.evaluate((node) => getComputedStyle(node).color),
      "rgb(55, 65, 81)",
      "icon previews did not start with the dark gray default color");
    assert.equal(await iconPicker.getByRole("button", { name: "Load more" }).count(), 0,
      "the icon gallery retained a manual pagination button");
    await iconPicker.locator(".icon-picker-gallery").evaluate((gallery) => {
      gallery.scrollTop = gallery.scrollHeight;
      gallery.dispatchEvent(new Event("scroll"));
    });
    await page.waitForFunction((previousRequestId) =>
      globalThis.__messages.some((message) =>
        message.type === "queryIcons" &&
        message.requestId > previousRequestId &&
        message.query === "star" &&
        message.style === "all" &&
        message.category === "all" &&
        message.offset === 60
      ), searchedIconQuery.requestId);
    const moreIconQuery = await lastMessage(page, "queryIcons");
    const regularStar = {
      id: "fa-regular:star",
      name: "star",
      style: "regular",
      svg: starIcon.svg,
    };
    await postIconCatalog(page, moreIconQuery.requestId, {
      schema: 1,
      collection: "fontawesome-free",
      version: "7.2.0",
      query: "star",
      style: "all",
      category: "all",
      offset: 60,
      total_available: 2141,
      total_matches: 61,
      has_more: false,
      categories: [
        { id: "animals", label: "Animals" },
        { id: "shapes", label: "Shapes" },
      ],
      icons: [regularStar],
    });
    await page.waitForFunction(() =>
      document.querySelector(".icon-catalog-status")?.textContent === "61 of 61 icons"
    );
    assert.equal(await iconPicker.locator(".icon-choice").count(), 61,
      "loading more icons replaced the first catalog page");
    const iconCategory = iconPicker.getByRole("combobox", { name: "Icon category" });
    await iconCategory.selectOption("shapes");
    await page.waitForFunction((previousRequestId) =>
      globalThis.__messages.some((message) =>
        message.type === "queryIcons" &&
        message.requestId > previousRequestId &&
        message.query === "star" &&
        message.style === "all" &&
        message.category === "shapes" &&
        message.offset === 0
      ), moreIconQuery.requestId);
    const categoryIconQuery = await lastMessage(page, "queryIcons");
    await postIconCatalog(page, categoryIconQuery.requestId, {
      schema: 1,
      collection: "fontawesome-free",
      version: "7.2.0",
      query: "star",
      style: "all",
      category: "shapes",
      offset: 0,
      total_available: 2141,
      total_matches: 1,
      has_more: false,
      categories: [
        { id: "animals", label: "Animals" },
        { id: "shapes", label: "Shapes" },
      ],
      icons: [starIcon],
    });
    await page.waitForFunction(() =>
      document.querySelector(".icon-catalog-status")?.textContent === "1 of 1 icons"
    );
    const starTool = iconPicker.getByRole("button", { name: "star, solid" });
    assert.equal(await starTool.isEnabled(), true,
      "an editable page disabled its icon choice");
    assert.equal(await starTool.locator("svg").count(), 1,
      "icon catalog omitted the SVG preview");
    await starTool.click();
    assert.equal(await iconPicker.locator("summary").getAttribute("aria-pressed"), "true",
      "selecting an icon did not activate icon placement");
    const iconStyle = page.locator(".insert-style-bar");
    await iconStyle.waitFor({ state: "visible" });
    assert.equal(await iconStyle.getAttribute("aria-label"), "Style of new icons");
    const iconColorButton = iconStyle.getByRole("button", { name: "Icon color", exact: true });
    assert.equal(await iconColorButton.getAttribute("title"), "Icon color: #374151",
      "icon placement did not use the dark gray default color");
    await iconColorButton.click();
    const iconColor = iconStyle.locator('input[type="color"][aria-label="Icon color"]');
    await iconColor.fill("#f59e0b");
    await iconColor.evaluate((input) => input.dispatchEvent(new Event("change", { bubbles: true })));
    await iconStyle.getByRole("button", { name: "Icon color", exact: true }).click();
    assert.equal(await iconStyle.locator(".sheet-panel:not([hidden])").count(), 0,
      "the icon color panel did not close from its button");
    const iconPlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    const iconPlacementBox = await iconPlacement.boundingBox();
    assert(iconPlacementBox, "icon placement layer was not rendered");
    await page.mouse.click(
      iconPlacementBox.x + iconPlacementBox.width * 0.62,
      iconPlacementBox.y + iconPlacementBox.height * 0.34,
    );
    const insertedIcon = await lastMessage(page, "insertIcon");
    assert(insertedIcon, "icon placement did not send an insertion request");
    assert.equal(insertedIcon.pageId, 11);
    assert.equal(insertedIcon.source, "fa-solid:star");
    assert.equal(insertedIcon.color, "#f59e0b");
    assert.equal(insertedIcon.bounds.width, 72);
    assert.equal(insertedIcon.bounds.height, 72);
    const provisionalIcon = page.locator("image.icon-placement-ghost.shape-placement-preview");
    assert.equal(await provisionalIcon.count(), 1,
      "the provisional icon disappeared before the source edit was reflected");
    assert.match(await provisionalIcon.getAttribute("href"), /^data:image\/svg\+xml,/,
      "the provisional icon did not embed its SVG preview");
    assert.match(await provisionalIcon.getAttribute("href"), /%23f59e0b/,
      "the provisional icon did not use the selected color");
    assert.equal(await selectTool.isEnabled(), true,
      "a pending icon disabled selection mode");
    await selectTool.click();
    assert.equal(await provisionalIcon.count(), 1,
      "selection mode discarded the pending icon preview");
    await postIconEditResult(page, {
      requestId: insertedIcon.requestId,
      status: "rejected",
    });
    await page.waitForFunction(() =>
      !document.querySelector("image.icon-placement-ghost.shape-placement-preview")
    );
    assert.equal(await provisionalIcon.count(), 0,
      "a rejected provisional icon remained on the page");

    assert.equal(await page.locator(".insert-style-bar").count(), 0,
      "selection mode retained icon color controls");
    await shapePicker.locator("summary").click();
    await shapePicker.getByRole("button", { name: "Speech bubble" }).click();
    const shapeStyle = page.locator(".insert-style-bar");
    await shapeStyle.waitFor({ state: "visible" });
    await shapeStyle.getByRole("button", { name: "Stroke", exact: true }).click();
    await shapeStyle.getByRole("button", { name: "No stroke", exact: true }).click();
    assert.match(await page.locator(".insert-style-bar")
      .getByRole("button", { name: "Stroke", exact: true }).getAttribute("title"), /none/,
    "the stroke button did not show that new shapes have no stroke");
    await page.locator(".insert-style-bar").getByRole("button", { name: "Stroke", exact: true }).click();
    const speechBubblePlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    const speechBubblePlacementBox = await speechBubblePlacement.boundingBox();
    assert(speechBubblePlacementBox, "speech bubble placement layer was not rendered");
    await page.mouse.click(
      speechBubblePlacementBox.x + speechBubblePlacementBox.width * 0.54,
      speechBubblePlacementBox.y + speechBubblePlacementBox.height * 0.42,
    );
    const insertedSpeechBubble = await lastMessage(page, "insertShape");
    assert.equal(insertedSpeechBubble.kind, "speech_bubble");
    assert.equal(insertedSpeechBubble.bounds.width, 180);
    assert.equal(insertedSpeechBubble.bounds.height, 120);
    assert.equal(insertedSpeechBubble.stroke.enabled, false);
    assert.equal(await page.locator("path.shape-placement-preview").count(), 1,
      "pending speech bubble did not retain its path preview");
    await postShapeEditResult(page, {
      requestId: insertedSpeechBubble.requestId,
      operation: "insert",
      status: "rejected",
    });
    await page.waitForFunction(() =>
      document.querySelector('.shape-tool[aria-label="Select"]')
        ?.getAttribute("aria-pressed") === "true"
    );
    await page.keyboard.press("l");
    assert.equal(await shapePicker.locator("summary").getAttribute("aria-pressed"), "true");
    assert.match(await shapePicker.locator("summary").textContent(), /Line/,
      "the L shortcut did not activate the line tool");
    const lineControls = page.locator(".insert-style-bar");
    await lineControls.waitFor({ state: "visible" });
    assert.equal(await lineControls.getAttribute("aria-label"), "Style of new lines");
    assert.equal(await lineControls.getByRole("button", { name: "Fill", exact: true }).count(), 0,
      "the line tool displayed fill controls");
    assert.equal(await lineControls.getByRole("button", { name: "Line color", exact: true }).count(), 1,
      "the line tool omitted its color control");
    assert.equal(await lineControls.locator('input[aria-label="Line weight"]').count(), 1,
      "the line tool omitted its weight control");
    const lineStartArrow = lineControls.getByRole("button", { name: "Start arrow", exact: true });
    assert.equal(await lineStartArrow.count(), 1,
      "the line tool omitted its start-arrow control");
    assert.equal(await lineControls.getByRole("button", { name: "End arrow", exact: true }).count(), 1,
      "the line tool omitted its end-arrow control");
    await lineControls.getByRole("button", { name: "End arrow", exact: true }).click();
    assert.equal(await page.locator(".insert-style-bar")
      .getByRole("button", { name: "End arrow", exact: true }).getAttribute("aria-pressed"), "true",
    "the end-arrow toggle did not stay on for new lines");

    const linePlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    const linePlacementBox = await linePlacement.boundingBox();
    assert(linePlacementBox, "line placement layer was not rendered");
    const lineStartX = linePlacementBox.x + linePlacementBox.width * 0.72;
    const lineStartY = linePlacementBox.y + linePlacementBox.height * 0.2;
    const lineEndX = linePlacementBox.x + linePlacementBox.width * 0.37;
    const lineEndY = linePlacementBox.y + linePlacementBox.height * 0.61;
    await page.mouse.move(lineStartX, lineStartY);
    await page.mouse.down();
    await page.keyboard.down("Shift");
    await page.mouse.move(lineEndX, lineEndY, { steps: 3 });
    const lineGhost = page.locator("path.shape-placement-ghost");
    assert.equal(await lineGhost.count(), 1,
      "line drag did not render an SVG path ghost");
    assert.equal(
      await lineGhost.evaluate((node) => getComputedStyle(node).stroke),
      "rgb(37, 99, 235)",
      "line ghost did not use the selected line color",
    );
    assert.match(
      await lineGhost.evaluate((node) => getComputedStyle(node).strokeDasharray),
      /1\.6px.*4px/,
      "line ghost did not use the selected dotted style",
    );
    await page.mouse.up();
    await page.keyboard.up("Shift");
    const insertedLine = await lastMessage(page, "insertShape");
    assert.equal(insertedLine.kind, "line");
    assert.equal(Object.hasOwn(insertedLine, "bounds"), false,
      "line insertion was collapsed into unordered bounds");
    assert.equal(Object.hasOwn(insertedLine, "fill"), false,
      "line insertion sent an inapplicable fill style");
    assert.equal(insertedLine.stroke.enabled, true,
      "line insertion inherited the hidden closed-shape stroke toggle");
    assert.equal(insertedLine.arrowStart, false);
    assert.equal(insertedLine.arrowEnd, true);
    assert(insertedLine.start.x > insertedLine.end.x &&
      insertedLine.start.y < insertedLine.end.y,
    `line insertion lost endpoint order: ${JSON.stringify(insertedLine)}`);
    const snappedAngle = Math.atan2(
      insertedLine.end.y - insertedLine.start.y,
      insertedLine.end.x - insertedLine.start.x,
    ) / (Math.PI / 12);
    assert(Math.abs(snappedAngle - Math.round(snappedAngle)) < 0.001,
      `Shift did not snap the line to 15 degree increments: ${snappedAngle}`);
    assert.equal(await page.locator("path.shape-placement-preview").count(), 1,
      "pending line did not retain its SVG preview");
    await postShapeEditResult(page, {
      requestId: insertedLine.requestId,
      operation: "insert",
      status: "rejected",
    });
    await page.waitForFunction(() =>
      document.querySelector('.shape-tool[aria-label="Select"]')
        ?.getAttribute("aria-pressed") === "true"
    );

    await page.keyboard.press("l");
    const clickPlacementBox = await page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    ).boundingBox();
    assert(clickPlacementBox, "line click placement layer was not rendered");
    await page.mouse.click(
      clickPlacementBox.x + clickPlacementBox.width * 0.25,
      clickPlacementBox.y + clickPlacementBox.height * 0.72,
    );
    const defaultLine = await lastMessage(page, "insertShape");
    assert.equal(defaultLine.kind, "line");
    assert(Math.abs(defaultLine.end.y - defaultLine.start.y) < 0.001,
      `a short gesture did not create a horizontal line: ${JSON.stringify(defaultLine)}`);
    assert(Math.abs(Math.abs(defaultLine.end.x - defaultLine.start.x) - 160) < 0.1,
      `a short gesture used the wrong default line length: ${JSON.stringify(defaultLine)}`);
    await postShapeEditResult(page, {
      requestId: defaultLine.requestId,
      operation: "insert",
      status: "rejected",
    });
    await page.waitForFunction(() =>
      document.querySelector('.shape-tool[aria-label="Select"]')
        ?.getAttribute("aria-pressed") === "true"
    );

    await page.keyboard.press("l");
    const edgePlacementBox = await page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    ).boundingBox();
    assert(edgePlacementBox, "right-edge line placement layer was not rendered");
    await page.mouse.click(
      edgePlacementBox.x + edgePlacementBox.width * (1270 / 1280),
      edgePlacementBox.y + edgePlacementBox.height * 0.4,
    );
    const edgeLine = await lastMessage(page, "insertShape");
    assert(edgeLine.start.x > edgeLine.end.x,
      `a right-edge click did not choose the side with room: ${JSON.stringify(edgeLine)}`);
    assert(Math.abs(edgeLine.start.x - edgeLine.end.x - 160) < 0.1,
      `a right-edge click produced a truncated line: ${JSON.stringify(edgeLine)}`);
    await postShapeEditResult(page, {
      requestId: edgeLine.requestId,
      operation: "insert",
      status: "rejected",
    });
    await page.waitForFunction(() =>
      document.querySelector('.shape-tool[aria-label="Select"]')
        ?.getAttribute("aria-pressed") === "true"
    );

    await shapePicker.locator("summary").click();
    await shapePicker.getByRole("button", { name: "Circle" }).click();
    assert.equal(await shapePicker.locator("summary").getAttribute("aria-pressed"), "true");
    assert.match(await shapePicker.locator("summary").textContent(), /Circle/,
      "shape picker did not reflect the active drawing tool");
    assert.match(
      await page.locator(".insert-style-bar")
        .getByRole("button", { name: "Stroke", exact: true }).getAttribute("title"),
      /none/,
      "using the line tool changed the closed-shape stroke preference",
    );
    await page.keyboard.press("Escape");
    assert.equal(
      await page.getByRole("button", { name: "Select" }).getAttribute("aria-pressed"),
      "true",
      "Escape did not return the drawing tool to selection mode",
    );

    await page.locator('.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]').click();
    const shapeBar = page.locator(".object-sheet .sheet-heading");
    await shapeBar.getByRole("button", { name: "Stroke style", exact: true }).waitFor();
    assert.deepEqual(
      await shapeBar.locator("button").evaluateAll((buttons) =>
        buttons.map((button) => button.getAttribute("aria-label"))),
      ["Fill", "Stroke", "Stroke style", "Constraints", "Lock placement"],
      "a rectangle's selection bar did not list its applicable controls",
    );
    assert.match(await shapeBar.getByRole("button", { name: "Fill", exact: true }).getAttribute("title"),
      /#E8F1FF/, "the fill button did not show the shape's fill color");
    const resizeHandles = page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"] .shape-resize-handle',
    );
    assert.equal(await resizeHandles.count(), 8,
      "selecting a standard shape did not expose all axis and corner handles");
    const bottomRightResize = page.locator(
      '.object-hit[data-object-id="101"] .shape-resize-handle[data-direction="bottom-right"]',
    );
    const bottomRightHit = page.locator(
      '.object-hit[data-object-id="101"] .shape-resize-handle[data-direction="bottom-right"] .shape-resize-hit',
    );
    assert.equal(await bottomRightResize.count(), 1,
      "the standard shape omitted its bottom-right resize handle");
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    await bottomRightHit.hover();
    const resizeBox = await bottomRightHit.boundingBox();
    assert(resizeBox, "the shape resize handle had no interactive bounds");
    await page.mouse.move(
      resizeBox.x + resizeBox.width / 2,
      resizeBox.y + resizeBox.height / 2,
    );
    const resizeHitClass = await page.evaluate(({ x, y }) =>
      document.elementFromPoint(x, y)?.getAttribute("class"), {
      x: resizeBox.x + resizeBox.width / 2,
      y: resizeBox.y + resizeBox.height / 2,
    });
    assert.equal(resizeHitClass, "shape-resize-hit",
      `the resize handle was covered by ${resizeHitClass}`);
    await page.mouse.down();
    assert.equal(
      await page.locator('.object-hit[data-object-id="101"]')
        .evaluate((node) => node.classList.contains("is-editing-shape-bounds")),
      true,
      "pressing the shape handle did not start resizing",
    );
    await page.mouse.move(
      resizeBox.x + resizeBox.width / 2 + 42,
      resizeBox.y + resizeBox.height / 2 + 28,
      { steps: 3 },
    );
    assert.equal(
      await page.locator('.object-hit[data-object-id="101"]')
        .evaluate((node) => node.classList.contains("is-editing-shape-bounds")),
      true,
      "shape resizing did not show provisional bounds",
    );
    await page.mouse.up();
    const boundsEdit = await lastMessage(page, "editShapeBounds");
    assert.equal(boundsEdit.nodeId, 101);
    assert.equal(boundsEdit.kind, "rectangle");
    assert(boundsEdit.bounds.width > 360 && boundsEdit.bounds.height > 100,
      `corner resizing did not enlarge both axes: ${JSON.stringify(boundsEdit.bounds)}`);
    assert.equal(await page.locator(".shape-resize-preview").count(), 1,
      "the resized shape disappeared before the source edit was reflected");
    assert.equal(
      await page.locator('.shape-resize-handle[data-direction="bottom-right"]')
        .getAttribute("aria-disabled"),
      "false",
      "pending shape resize disabled further edits to the same shape",
    );
    const shapeStrokeStyle = page.locator(".object-sheet")
      .getByRole("button", { name: "Stroke style", exact: true });
    assert.equal(await shapeStrokeStyle.isEnabled(), true,
      "pending shape resize disabled the style editor");
    const styleMessageCount = await messageCount(page, "editShapeStyle");
    await shapeStrokeStyle.click();
    await page.locator(".object-sheet .dash-panel").getByRole("button", { name: "Dashed", exact: true }).click();
    assert.equal(await messageCount(page, "editShapeStyle"), styleMessageCount,
      "a follow-up style edit was sent before the resize completed");
    await postShapeEditResult(page, {
      requestId: boundsEdit.requestId,
      operation: "resize",
      status: "rejected",
    });
    await page.waitForFunction((count) =>
      globalThis.__messages.filter((message) => message.type === "editShapeStyle").length > count,
    styleMessageCount);
    const styleEdit = await lastMessage(page, "editShapeStyle");
    assert(styleEdit, "shape details did not send a style edit");
    assert.equal(styleEdit.nodeId, 101);
    assert.equal(styleEdit.stroke.style, "dashed");
    await postShapeEditResult(page, {
      requestId: styleEdit.requestId,
      operation: "style",
      status: "rejected",
      message: "This shape does not have an editable standard style.",
    });
    await page.waitForSelector(".toast--error");
    assert.equal(
      await page.locator(".toast--error").textContent(),
      "This shape does not have an editable standard style.",
      "a shape capability error was replaced by an unrelated message",
    );
    await page.getByRole("button", { name: "Lock placement" }).click();
    assert.equal(
      await page.locator(".object-sheet [data-lock-editable]")
        .evaluateAll((controls) => controls.length > 0 && controls.every((control) => control.disabled)),
      true,
      "locking a shape left its style controls enabled",
    );
    await page.getByRole("button", { name: "Unlock placement" }).click();
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");

    const existingLineHit = page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"] .object-hit-line',
    );
    assert.equal(await existingLineHit.getAttribute("d"), "M 760 170 L 520 290");
    assert.equal(
      await existingLineHit.evaluate((node) => getComputedStyle(node).strokeWidth),
      "12px",
      "line hit target was not widened independently of its visible stroke",
    );
    await existingLineHit.click();
    const lineHandles = page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"] .line-endpoint-handle',
    );
    assert.equal(await lineHandles.count(), 2,
      "selecting a line did not expose both ordered endpoint handles");
    assert.equal(await existingLineHit.count(), 1,
      "endpoint handles replaced the widened line hit target");
    const startHandleNode = page.locator(
      '.line-endpoint-handle[data-endpoint="start"]',
    );
    assert.equal(await startHandleNode.getAttribute("aria-disabled"), "false",
      "the selected line exposed a disabled start handle");
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    const startHandleBox = await startHandleNode.locator(
      ".line-endpoint-hit",
    ).boundingBox();
    assert(startHandleBox, "the line start handle had no interactive bounds");
    const endpointHitClass = await page.evaluate(({ x, y }) =>
      document.elementFromPoint(x, y)?.getAttribute("class"), {
      x: startHandleBox.x + startHandleBox.width / 2,
      y: startHandleBox.y + startHandleBox.height / 2,
    });
    await page.mouse.move(
      startHandleBox.x + startHandleBox.width / 2,
      startHandleBox.y + startHandleBox.height / 2,
    );
    await page.mouse.down();
    await page.keyboard.down("Shift");
    await page.mouse.move(
      startHandleBox.x + startHandleBox.width / 2 + 55,
      startHandleBox.y + startHandleBox.height / 2 - 23,
      { steps: 3 },
    );
    assert.equal(
      await page.locator('.object-hit[data-object-id="102"]')
        .evaluate((node) => node.classList.contains("is-editing-line-geometry")),
      true,
      `endpoint dragging did not show provisional line geometry; hit ${endpointHitClass}`,
    );
    await page.mouse.up();
    await page.keyboard.up("Shift");
    const geometryEdit = await lastMessage(page, "editLineGeometry");
    assert.equal(geometryEdit.nodeId, 102);
    assert.deepEqual(geometryEdit.end, { x: 520, y: 290 },
      "dragging the start handle changed or reordered the end point");
    assert.notDeepEqual(geometryEdit.start, { x: 760, y: 170 },
      "dragging the start handle retained the old start point");
    const geometryAngle = Math.atan2(
      geometryEdit.start.y - geometryEdit.end.y,
      geometryEdit.start.x - geometryEdit.end.x,
    ) / (Math.PI / 12);
    assert(Math.abs(geometryAngle - Math.round(geometryAngle)) < 0.001,
      `Shift did not snap endpoint editing to 15 degree increments: ${geometryAngle}`);
    const provisionalLine = page.locator(
      '.object-hit[data-object-id="102"] .object-hit-line-outline',
    );
    assert.equal(
      await provisionalLine.getAttribute("d"),
      `M ${geometryEdit.start.x} ${geometryEdit.start.y} ` +
        `L ${geometryEdit.end.x} ${geometryEdit.end.y}`,
    );
    assert.equal(
      await page.locator('.line-endpoint-handle[data-endpoint="start"]')
        .getAttribute("aria-disabled"),
      "false",
      "pending line geometry disabled further edits to the same line",
    );
    await openSelectionStyle(page);
    assert.deepEqual(
      await page.locator(".object-sheet .sheet-heading button").evaluateAll((buttons) =>
        buttons.map((button) => button.getAttribute("aria-label"))),
      ["Line color", "Line style", "Start arrow", "End arrow", "Constraints", "Lock placement"],
      "a selected line's bar did not list its applicable controls",
    );
    const lineStartArrowControl = page.locator(".object-sheet")
      .getByRole("button", { name: "Start arrow", exact: true });
    const selectedLineStyle = page.locator(".object-sheet")
      .getByRole("button", { name: "Line style", exact: true });
    assert.equal(await selectedLineStyle.isEnabled(), true,
      "pending line geometry disabled the line style editor");
    const lineStyleMessageCount = await messageCount(page, "editShapeStyle");
    await chooseSelectionStrokeStyle(page, "dotted");
    assert.equal(await messageCount(page, "editShapeStyle"), lineStyleMessageCount,
      "a follow-up line style edit was sent before geometry completed");
    await postShapeEditResult(page, {
      requestId: geometryEdit.requestId,
      operation: "geometry",
      status: "rejected",
    });
    await page.waitForFunction((count) =>
      globalThis.__messages.filter((message) => message.type === "editShapeStyle").length > count,
    lineStyleMessageCount);
    const lineStyleEdit = await lastMessage(page, "editShapeStyle");
    assert.equal(lineStyleEdit.nodeId, 102);
    assert.equal(lineStyleEdit.kind, "line");
    assert.equal(lineStyleEdit.stroke.style, "dotted");
    assert.equal(lineStyleEdit.arrowStart, false);
    assert.equal(lineStyleEdit.arrowEnd, false);
    assert.equal(Object.hasOwn(lineStyleEdit, "fill"), false,
      "line style edit sent an inapplicable fill style");
    await postShapeEditResult(page, {
      requestId: lineStyleEdit.requestId,
      operation: "style",
      status: "rejected",
    });
    await lineStartArrowControl.click();
    const lineArrowEdit = await lastMessage(page, "editShapeStyle");
    assert.equal(lineArrowEdit.arrowStart, true);
    assert.equal(lineArrowEdit.arrowEnd, false);
    await postShapeEditResult(page, {
      requestId: lineArrowEdit.requestId,
      operation: "style",
      status: "rejected",
    });
    await page.getByRole("button", { name: "Lock placement" }).click();
    assert.equal(
      await page.locator(".object-sheet [data-lock-editable]")
        .evaluateAll((controls) => controls.length > 0 && controls.every((control) => control.disabled)),
      true,
      "locking a line left its style controls enabled",
    );
    assert.equal(
      await page.locator('.line-endpoint-handle[data-endpoint="start"]')
        .getAttribute("aria-disabled"),
      "true",
      "locking a line left its endpoint handles enabled",
    );
    const geometryMessageCount = await messageCount(page, "editLineGeometry");
    const lockedHandleBox = await page.locator(
      '.line-endpoint-handle[data-endpoint="start"] .line-endpoint-hit',
    ).boundingBox();
    assert(lockedHandleBox, "the locked line handle disappeared");
    await page.mouse.move(
      lockedHandleBox.x + lockedHandleBox.width / 2,
      lockedHandleBox.y + lockedHandleBox.height / 2,
    );
    await page.mouse.down();
    await page.mouse.move(lockedHandleBox.x + lockedHandleBox.width / 2 + 30,
      lockedHandleBox.y + lockedHandleBox.height / 2 + 20);
    await page.mouse.up();
    assert.equal(await messageCount(page, "editLineGeometry"), geometryMessageCount,
      "a locked line accepted an endpoint edit");
    await page.getByRole("button", { name: "Unlock placement" }).click();
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");
    await page.keyboard.press("l");
    const rememberedLineStyle = page.locator(".insert-style-bar");
    await rememberedLineStyle.waitFor({ state: "visible" });
    assert.equal(
      await rememberedLineStyle.locator('input[type="color"][aria-label="Line color"]').inputValue(),
      "#dc2626",
      "the next line did not inherit the last edited line color",
    );
    assert.equal(
      await rememberedLineStyle.locator('input[aria-label="Line weight"]').inputValue(),
      "2.4",
      "the next line did not inherit the last edited line width",
    );
    assert.equal(
      await rememberedLineStyle.getByRole("button", { name: "Line style", exact: true }).getAttribute("title"),
      "Line style: Dashed",
      "the next line did not inherit the last edited line style",
    );
    assert.equal(
      await rememberedLineStyle.getByRole("button", { name: "Start arrow", exact: true }).getAttribute("aria-pressed"),
      "true",
      "the next line did not inherit the last edited endpoint arrows",
    );
    await page.keyboard.press("Escape");

    await page.setViewportSize({ width: 480, height: 560 });
    await page.waitForFunction(() =>
      document.querySelector(".viewport")?.classList.contains("viewport--rulers-hidden")
    );
    assert.equal(await page.locator(".ruler--vertical:visible").count(), 0,
      "rulers remained visible at a scale where their fixed labels obscure the page");
    const narrowToolbarBox = await page.locator(".toolbar").boundingBox();
    const narrowZoomBox = await page.locator(".zoom-controls").boundingBox();
    assert(narrowToolbarBox && narrowZoomBox &&
      narrowZoomBox.x >= narrowToolbarBox.x &&
      narrowZoomBox.y >= narrowToolbarBox.y &&
      narrowZoomBox.x + narrowZoomBox.width <= narrowToolbarBox.x + narrowToolbarBox.width &&
      narrowZoomBox.y + narrowZoomBox.height <= narrowToolbarBox.y + narrowToolbarBox.height,
    "narrow editor placed zoom controls outside the toolbar");
    assert.equal(await page.locator(".insert-style-bar").count(), 0,
      "selection mode displayed the style of new shapes");
    await shapePicker.locator("summary").click();
    await shapePicker.getByRole("button", { name: "Rectangle" }).click();
    await page.locator(".insert-style-bar").waitFor({ state: "visible" });
    const narrowInsertStyle = await page.locator(".insert-style-bar").boundingBox();
    assert(narrowInsertStyle && narrowInsertStyle.x >= 0 && narrowInsertStyle.x + narrowInsertStyle.width <= 480,
      `the style of new shapes did not fit a narrow window: ${JSON.stringify(narrowInsertStyle)}`);
    const narrowMarginRatio = await horizontalPageMarginRatio(page);
    assert(Math.abs(narrowMarginRatio - 0.04) < 0.005,
      `narrow editor margin was not proportional to its viewport: ${narrowMarginRatio}`);
    await page.setViewportSize({ width: 400, height: 560 });
    const narrowerMarginRatio = await horizontalPageMarginRatio(page);
    assert(Math.abs(narrowerMarginRatio - narrowMarginRatio) < 0.005,
      "editor margin occupied a growing proportion of a narrower viewport");
    await page.keyboard.press("Escape");
    await page.setViewportSize({ width: 560, height: 920 });
    await page.evaluate(() => {
      globalThis.__retiringPdfRoots = [
        ...document.querySelectorAll("[data-ss-pdf-render-root='true']"),
      ];
    });

    await page.setViewportSize({ width: 560, height: 110 });
    const pageListScrollTop = await page.locator(".sidebar").evaluate((sidebar) => {
      sidebar.scrollTop = sidebar.scrollHeight;
      return sidebar.scrollTop;
    });
    assert(pageListScrollTop > 0,
      "page sidebar fixture did not produce a scrollable page list");
    await page.locator(".page-entry").nth(1).evaluate((button) => button.click());
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    const pageListAfterSelection = await page.locator(".sidebar").evaluate((sidebar) => ({
      top: sidebar.scrollTop,
      maximum: Math.max(0, sidebar.scrollHeight - sidebar.clientHeight),
    }));
    assert.equal(
      pageListAfterSelection.top,
      Math.min(pageListScrollTop, pageListAfterSelection.maximum),
      "selecting a page changed its position in the page list",
    );
    await page.setViewportSize({ width: 560, height: 920 });
    await page.waitForSelector('.page-shell[data-page-id="22"]');
    assert.equal(await page.locator('.page-entry.is-active small').textContent(), "Details");

    await zoom.focus();
    await page.keyboard.press("ArrowUp");
    assert.equal(await page.locator('.page-entry.is-active small').textContent(), "Details",
      "an arrow key changed pages while a form control had focus");
    await page.evaluate(() => document.activeElement?.blur());
    await page.keyboard.press("ArrowUp");
    await page.waitForSelector('.page-shell[data-page-id="11"]');
    assert.equal(await page.locator('.page-entry.is-active small').textContent(), "Overview",
      "ArrowUp did not select the previous page");
    await page.keyboard.press("ArrowDown");
    await page.waitForSelector('.page-shell[data-page-id="22"]');
    assert.equal(await page.locator('.page-entry.is-active small').textContent(), "Details",
      "ArrowDown did not select the next page");

    await page.waitForFunction(() => document.querySelectorAll(".page-shell").length === 2);
    assert.deepEqual(await page.locator(".page-caption").allTextContents(), ["Overview", "Details"]);
    await page.locator('.page-shell[data-page-id="22"] .page-source-button').click();
    assert.deepEqual(await lastMessage(page, "revealSource"), {
      type: "revealSource",
      path: "/workspace/slide.ss",
      start: 31,
      end: 90,
    });
    assert(Math.abs(await horizontalPageMarginRatio(page) - 0.04) < 0.005,
      "continuous editor margin was not proportional to its viewport");
    await zoom.selectOption("actual");
    await page.waitForFunction(() => [...document.querySelectorAll(".page-shell")].every((shell) =>
      shell.style.getPropertyValue("--preview-scale") === "1"
    ));
    assert.equal(
      await page.locator(".page-shell").evaluateAll((shells) =>
        shells.every((shell) => Math.abs(shell.getBoundingClientRect().width - 1280) < 1)
      ),
      true,
      "100% zoom was not applied to every page in continuous display",
    );
    await zoom.selectOption("fit");
    await page.waitForFunction(() => [...document.querySelectorAll(".page-shell")].every((shell) =>
      Number(shell.style.getPropertyValue("--preview-scale")) < 1
    ));
    await page.setViewportSize({ width: 560, height: 420 });
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    await page.keyboard.press("ArrowUp");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Overview"
    );
    const previousPageScrollTop = await page.locator(".viewport").evaluate((viewport) =>
      viewport.scrollTop
    );
    await page.keyboard.press("ArrowDown");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Details"
    );
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    const nextPageScrollTop = await page.locator(".viewport").evaluate((viewport) =>
      viewport.scrollTop
    );
    assert(
      nextPageScrollTop > previousPageScrollTop,
      `ArrowDown did not reveal the next page in continuous display: ${previousPageScrollTop} -> ${nextPageScrollTop}`,
    );
    await page.waitForFunction(() => {
      const shells = [...document.querySelectorAll(".page-shell")];
      if (shells.length !== 2) return false;
      const first = shells[0].getBoundingClientRect();
      const second = shells[1].getBoundingClientRect();
      return second.top - first.bottom >= 19;
    });
    assert.equal(await page.locator(".page-caption").evaluateAll((captions) =>
      captions.every((caption) => caption.hidden)
    ), true, "small page previews retained their captions");
    const pageSelectionScrollTop = await page.locator(".viewport").evaluate((viewport) => {
      viewport.scrollTop = Math.min(37, viewport.scrollHeight - viewport.clientHeight);
      return viewport.scrollTop;
    });
    assert(pageSelectionScrollTop > 0, "editor fixture did not produce a scrollable viewport");
    await page.locator(".page-entry").first().click();
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    assert(
      await page.locator(".viewport").evaluate((viewport) => viewport.scrollTop) <
        pageSelectionScrollTop,
      "selecting a page from the sidebar did not scroll it into view",
    );
    await page.setViewportSize({ width: 560, height: 920 });
    await page.waitForTimeout(100);
    await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas').evaluate((canvas) => {
      canvas.dataset.identity = "retained";
    });

    await page.locator('.page-shell[data-page-id="22"] .object-hit[data-object-id="201"]').click();
    await page.waitForSelector(".object-sheet");
    assert.equal(await page.locator(".object-sheet").getAttribute("data-object-id"), "201",
      "an object without a source edit target could not be selected");
    await page.keyboard.press("Escape");

    await page.locator('.page-shell[data-page-id="22"] .object-hit[data-object-id="202"]').click();
    await page.waitForSelector(".object-sheet");
    assert.equal(
      await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas').getAttribute("data-identity"),
      "retained",
      "object selection recreated an unrelated PDF canvas",
    );
    await page.getByRole("button", { name: "Constraints", exact: true }).click();
    assert.equal(await page.locator(".relation-row").count(), 3, "object details omitted explicit or fallback constraints");
    assert.equal(await page.locator(".relation-row--fallback").count(), 1, "fallback constraint was not marked");
    assert.equal(await page.locator(".relation-icon--absolute").count(), 2, "absolute constraints did not use their icon");
    assert.equal(await page.locator(".relation-icon--relative").count(), 1, "relative constraint did not use its icon");
    assert.equal(await page.locator('.page-shell[data-page-id="11"] .constraint').count(), 0,
      "selected-page constraints leaked onto another page");
    assert.equal(await page.locator('.page-shell[data-page-id="22"] .constraint').count(), 3,
      "selected-page constraints were not drawn");

    await page.locator(".object-sheet").getByRole("button", { name: "Open in Editor" }).click();
    const reveal = await lastMessage(page, "revealSource");
    assert.deepEqual(reveal, {
      type: "revealSource",
      path: "/workspace/slide.ss",
      start: 40,
      end: 75,
    });

    const detailTarget = page.locator(
      '.page-shell[data-page-id="22"] .object-hit[data-object-id="202"]',
    );
    const detailPreview = page.locator(
      '.page-shell[data-page-id="22"] .ss-item[data-ss-node-id="202"]',
    );
    const detailBeforeLock = await detailPreview.boundingBox();
    const translationsBeforeLock = await page.evaluate(() =>
      globalThis.__messages.filter((message) => message.type === "translate").length
    );
    await page.getByRole("button", { name: "Lock placement" }).click();
    assert.equal(await detailTarget.getAttribute("data-object-locked"), "true",
      "locking an object did not mark its canvas target");
    assert.equal(
      await page.evaluate(() => globalThis.__persisted.objectLocks?.keys.length),
      1,
      "object locks were not persisted in the webview state",
    );
    const lockedBox = await detailTarget.boundingBox();
    await page.mouse.move(lockedBox.x + lockedBox.width / 2, lockedBox.y + lockedBox.height / 2);
    await page.mouse.down();
    await page.mouse.move(lockedBox.x + lockedBox.width / 2 + 18, lockedBox.y + lockedBox.height / 2 + 12);
    await page.mouse.up();
    assert.equal(
      await page.evaluate(() =>
        globalThis.__messages.filter((message) => message.type === "translate").length
      ),
      translationsBeforeLock,
      "dragging a locked object sent a source translation",
    );
    assert.deepEqual(await detailPreview.boundingBox(), detailBeforeLock,
      "dragging a locked object moved its preview");
    await page.getByRole("button", { name: "Unlock placement" }).click();
    assert.equal(await detailTarget.getAttribute("data-object-locked"), null,
      "unlocking an object left its canvas target locked");

    const outOfOrder = structuredClone(current);
    outOfOrder.generation = current.generation + 1;
    outOfOrder.snapshot_id = "out-of-order";
    outOfOrder.layout.pages = [outOfOrder.layout.pages[0]];
    await postSnapshot(page, 99, outOfOrder);
    await page.evaluate(() => new Promise((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))
    ));
    assert.equal(await page.locator(".page-shell").count(), 2, "an older snapshot replaced the current editor view");
    assert.equal(await page.locator(".object-sheet").count(), 1, "an older snapshot cleared the current selection");

    const finalSnapshot = await exerciseTranslationLifecycle(page, current);

    await page.waitForFunction(() =>
      document.querySelector('.page-shell[data-page-id="11"] .ss-pdf')
        ?.dataset.ssPdfRendered === "true"
    );
    await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas').evaluate((canvas) => {
      canvas.dataset.identity = "retained-after-update";
    });
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");
    assert.equal(await page.locator(".object-sheet").count(), 0, "details sheet did not close");
    await page.locator(".theme-toggle").click();
    assert.equal(await page.locator("html").getAttribute("data-theme"), "light");
    assert.equal(await page.evaluate(() => globalThis.__persisted.theme), "light");
    assert.equal(
      await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas').getAttribute("data-identity"),
      "retained-after-update",
      "theme change recreated a rendered PDF canvas",
    );

    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    ).click();
    await openSelectionStyle(page);
    await chooseSelectionStrokeStyle(page, "dashed");
    const failingStyleEdit = await lastMessage(page, "editShapeStyle");

    const failed = structuredClone(finalSnapshot);
    failed.stale = true;
    failed.build_diagnostics = [
      {
        uri: "file:///workspace/slide.ss",
        range: {
          start: { line: 11, character: 3 },
          end: { line: 11, character: 8 },
        },
        code: "ExpectedExpression",
        message: "expected an expression after '='",
      },
    ];
    await postSnapshot(page, 109, failed, 6);
    await page.waitForSelector(".toast--error");
    await expectBuildStatus(page, "failed", "Build failed");
    assert.equal(
      await page.locator(".toast--error").textContent(),
      "Build failed. The preview is showing the last successful result.\n" +
        "slide.ss:12:4 [ExpectedExpression] expected an expression after '='",
      "stale preview did not explain its build failure",
    );
    await postShapeEditResult(page, {
      requestId: failingStyleEdit.requestId,
      operation: "style",
      status: "rejected",
      message: "The edit request failed.",
    });
    assert.equal(
      await page.locator(".toast--error").textContent(),
      "Build failed. The preview is showing the last successful result.\n" +
        "slide.ss:12:4 [ExpectedExpression] expected an expression after '='",
      "a generic edit failure replaced the actual build diagnostic",
    );
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");
    await postSnapshot(page, 110, failed, 6);
    assert.equal(
      await page.locator(".toast--error").count(),
      1,
      "a repeated failed build cleared its diagnostic message",
    );
    const insertionCountBeforeStalePreview = await messageCount(page, "insertShape");
    await shapePicker.locator("summary").click();
    const staleRectangleTool = shapePicker.getByRole("button", { name: "Rectangle" });
    assert.equal(await staleRectangleTool.isEnabled(), true,
      "a failed build disabled shape insertion from the retained preview");
    await staleRectangleTool.click();
    const stalePlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    const stalePlacementBox = await stalePlacement.boundingBox();
    assert(stalePlacementBox, "the retained preview omitted its shape placement layer");
    await page.mouse.move(
      stalePlacementBox.x + stalePlacementBox.width * 0.3,
      stalePlacementBox.y + stalePlacementBox.height * 0.3,
    );
    await page.mouse.down();
    await page.mouse.move(
      stalePlacementBox.x + stalePlacementBox.width * 0.45,
      stalePlacementBox.y + stalePlacementBox.height * 0.46,
      { steps: 3 },
    );
    await page.mouse.up();
    assert.equal(await messageCount(page, "insertShape"), insertionCountBeforeStalePreview,
      "a stale preview sent shape insertion before a successful rebuild");
    assert.equal(await page.locator(".shape-placement-preview").count(), 1,
      "a stale preview did not retain the provisional shape");
    await page.keyboard.press("Escape");
    assert.equal(await page.locator(".shape-placement-preview").count(), 0,
      "Escape did not cancel the provisional shape queued during a failed build");

    await shapePicker.locator("summary").click();
    await shapePicker.getByRole("button", { name: "Elbow line" }).click();
    assert.equal(await shapePicker.locator("summary").getAttribute("aria-label"), "Elbow line",
      "the elbow-line tool did not activate during a failed build");
    const queuedArrowEnd = page.locator(".insert-style-bar")
      .getByRole("button", { name: "End arrow", exact: true });
    if (await queuedArrowEnd.getAttribute("aria-pressed") !== "true") await queuedArrowEnd.click();
    const insertionCountBeforeQueuedArrow = await messageCount(page, "insertShape");
    const queuedArrowPlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    await queuedArrowPlacement.scrollIntoViewIfNeeded();
    const queuedArrowBox = await queuedArrowPlacement.boundingBox();
    assert(queuedArrowBox, "the failed build omitted the elbow-line placement layer");
    await page.mouse.move(
      queuedArrowBox.x + queuedArrowBox.width * 0.62,
      queuedArrowBox.y + queuedArrowBox.height * 0.24,
    );
    await page.mouse.down();
    await page.mouse.move(
      queuedArrowBox.x + queuedArrowBox.width * 0.38,
      queuedArrowBox.y + queuedArrowBox.height * 0.58,
      { steps: 3 },
    );
    assert.equal(await page.locator("path.shape-placement-ghost").count(), 1,
      "dragging did not start an elbow-line preview");
    await page.mouse.up();
    assert.equal(await messageCount(page, "insertShape"), insertionCountBeforeQueuedArrow,
      "a queued elbow arrow was sent before a successful rebuild");
    assert.equal(await page.locator(".shape-placement-preview").count(), 1,
      "the queued elbow arrow did not remain visible");
    assert.equal(await selectTool.isEnabled(), true,
      "a queued elbow arrow disabled selection mode");
    assert.equal(await panTool.isEnabled(), true,
      "a queued elbow arrow disabled view movement mode");
    assert.equal(await queuedArrowEnd.isEnabled(), true,
      "a queued elbow arrow disabled insertion style controls");
    await shapePicker.locator("summary").click();
    assert.equal(
      await shapePicker.getByRole("button", { name: "Rectangle" }).isEnabled(),
      true,
      "a queued elbow arrow disabled choosing the next shape tool",
    );
    await shapePicker.getByRole("button", { name: "Rectangle" }).click();
    const queuedRectanglePlacement = page.locator(
      '.page-shell[data-page-id="11"] .shape-placement-hit',
    );
    await queuedRectanglePlacement.scrollIntoViewIfNeeded();
    const queuedRectangleBox = await queuedRectanglePlacement.boundingBox();
    assert(queuedRectangleBox,
      "the queued elbow arrow prevented placing the next shape");
    await page.mouse.move(
      queuedRectangleBox.x + queuedRectangleBox.width * 0.2,
      queuedRectangleBox.y + queuedRectangleBox.height * 0.62,
    );
    await page.mouse.down();
    await page.mouse.move(
      queuedRectangleBox.x + queuedRectangleBox.width * 0.34,
      queuedRectangleBox.y + queuedRectangleBox.height * 0.78,
      { steps: 3 },
    );
    await page.mouse.up();
    assert.equal(await messageCount(page, "insertShape"), insertionCountBeforeQueuedArrow,
      "a second queued shape was sent before a successful rebuild");
    assert.equal(await page.locator(".shape-placement-preview").count(), 2,
      "the editor did not retain both queued shape previews");
    assert.equal(await page.locator('.page-entry.is-active small').textContent(), "Overview");
    await page.keyboard.press("ArrowDown");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Details"
    );
    await page.keyboard.press("ArrowUp");
    await page.waitForFunction(() =>
      document.querySelector(".page-entry.is-active small")?.textContent === "Overview"
    );
    assert.equal(await page.locator(".shape-placement-preview").count(), 2,
      "page navigation discarded queued shape previews");
    await panTool.click();
    assert.equal(await panTool.getAttribute("aria-pressed"), "true",
      "view movement mode did not activate while an elbow arrow was queued");
    assert.equal(await page.locator(".shape-placement-preview").count(), 2,
      "view movement mode hid queued shape previews");
    await selectTool.click();
    assert.equal(await selectTool.getAttribute("aria-pressed"), "true",
      "selection mode did not activate while an elbow arrow was queued");
    assert.equal(await page.locator(".shape-placement-preview").count(), 2,
      "selection mode discarded queued shape previews");
    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    ).click();
    assert.equal(
      await page.locator('.object-hit[data-object-id="101"]')
        .evaluate((node) => node.classList.contains("is-selected")),
      true,
      "a queued elbow arrow prevented selecting an existing shape",
    );
    assert.equal(
      await page.locator(".object-sheet .sheet-heading .style-pick")
        .evaluateAll((controls) => controls.length > 0 && controls.every((control) => !control.disabled)),
      true,
      "a queued elbow arrow disabled editing an existing shape",
    );
    await page.keyboard.press("Escape");
    assert.equal(await page.locator(".shape-placement-preview").count(), 1,
      "Escape did not cancel the newest queued shape first");
    await page.keyboard.press("Escape");
    assert.equal(await page.locator(".shape-placement-preview").count(), 0,
      "Escape did not cancel the queued elbow arrow from selection mode");

    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    ).click();
    await openSelectionStyle(page);
    const queuedStyleMessageCount = await messageCount(page, "editShapeStyle");
    assert.equal(await page.locator(".object-sheet")
      .getByRole("button", { name: "Fill", exact: true }).isEnabled(), true,
    "a failed build disabled the retained shape fill control");
    await setSelectionFillColor(page, "#7c3aed");
    assert.equal(await page.locator(".object-sheet")
      .getByRole("button", { name: "Stroke style", exact: true }).isEnabled(), true,
    "a failed build disabled the retained shape stroke control");
    await chooseSelectionStrokeStyle(page, "dash_dot");
    assert.equal(await messageCount(page, "editShapeStyle"), queuedStyleMessageCount,
      "a stale preview sent shape style edits before a successful rebuild");
    assert.equal(
      await page.locator('.object-sheet .paint-panel input[aria-label="Fill color"]').inputValue(),
      "#7c3aed",
      "a later stroke change discarded the queued fill color",
    );
    assert.equal(await selectionStrokeStyle(page), "dash_dot",
      "the retained preview did not show the queued stroke style");
    const queuedShapePreview = page.locator(
      '.page-shell[data-page-id="11"] .shape-edit-preview',
    );
    assert.equal(await queuedShapePreview.count(), 1,
      "the retained page did not render its queued shape style");
    assert.equal(
      await queuedShapePreview.evaluate((node) => getComputedStyle(node).fill),
      "rgb(124, 58, 237)",
      "the retained page did not render the queued fill color",
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .ss-item[data-ss-node-id="101"]',
      ).evaluate((node) => getComputedStyle(node).visibility),
      "hidden",
      "the previous shape rendering remained visible below its queued style",
    );
    await postBuildStatus(page, 111, "building");
    await page.waitForFunction(() => !document.querySelector(".toast--error"));
    await expectBuildStatus(page, "building", "Building…");
    assert.equal(await page.locator(".build-status-duration").count(), 0,
      "a new build retained the previous build duration");
    await postSnapshot(page, 111, finalSnapshot, 7);
    await page.waitForFunction(() => !document.querySelector(".toast--error"));
    await expectBuildStatus(page, "complete", "Build complete");
    await page.waitForFunction((count) =>
      globalThis.__messages.filter((message) => message.type === "editShapeStyle").length ===
        count + 1,
    queuedStyleMessageCount);
    const queuedStyleEdit = await lastMessage(page, "editShapeStyle");
    assert.equal(queuedStyleEdit.fill.color, "#7c3aed");
    assert.equal(queuedStyleEdit.stroke.style, "dash_dot");
    await postShapeEditResult(page, {
      requestId: queuedStyleEdit.requestId,
      operation: "style",
      status: "rejected",
    });
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");

    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    ).click();
    await page.keyboard.press("Delete");
    const deletion = await lastMessage(page, "deleteComponent");
    assert.equal(deletion.nodeId, 101);
    assert.equal(deletion.pageId, 11);
    assert.equal(deletion.snapshotId, finalSnapshot.snapshot_id);
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .ss-pending-component-deletion',
      ).count(),
      1,
      "Delete did not hide the component while its source edit was pending",
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
      ).count(),
      0,
      "Delete retained the interaction target of a pending deletion",
    );
    const firstDeletionMessageCount = await messageCount(page, "deleteComponent");
    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"]',
    ).click();
    await page.keyboard.press("Delete");
    assert.equal(
      await messageCount(page, "deleteComponent"),
      firstDeletionMessageCount,
      "continuous deletion sent a second source edit before rebuilding",
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"]',
      ).count(),
      0,
      "a queued continuous deletion retained its interaction target",
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .ss-pending-component-deletion',
      ).count(),
      2,
      "continuous deletion did not hide every queued component",
    );
    await postComponentDeleteResult(page, {
      requestId: deletion.requestId,
      status: "rejected",
      message: "Rejected component deletion for the UI test.",
    });
    await page.waitForFunction(
      (count) => globalThis.__messages.filter((message) =>
        message.type === "deleteComponent"
      ).length > count,
      firstDeletionMessageCount,
    );
    const secondDeletion = await lastMessage(page, "deleteComponent");
    assert.equal(secondDeletion.nodeId, 102);
    assert.equal(secondDeletion.pageId, 11);
    await page.waitForSelector(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
      ).count(),
      1,
      "a rejected component deletion did not restore its interaction target",
    );
    assert.equal(
      await page.locator(
        '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"]',
      ).count(),
      0,
      "dispatching the next queued deletion restored its interaction target",
    );
    await postComponentDeleteResult(page, {
      requestId: secondDeletion.requestId,
      status: "rejected",
      message: "Rejected queued component deletion for the UI test.",
    });
    await page.waitForSelector(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="102"]',
    );

    await page.evaluate(() => {
      window.postMessage({
        type: "error",
        revision: 112,
        buildDurationMs: 456,
        message: "WYSIWYG preview update failed.",
      }, "*");
    });
    await page.waitForSelector(".toast--error");
    await expectBuildStatus(page, "failed", "Build failed");
    assert.equal(await page.locator(".build-status-duration").textContent(), "456 ms");
    await postSnapshot(page, 113, finalSnapshot, 7);
    await page.waitForFunction(() => !document.querySelector(".toast--error"));
    await expectBuildStatus(page, "complete", "Build complete");
    await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas')
      .evaluate((canvas) => {
        canvas.dataset.identity = "retained-through-status";
      });
    assert.equal(
      await page.locator(".toast--error").count(),
      0,
      "a successful recovery retained the previous preview error",
    );

    await page.evaluate(() => {
      window.postMessage({
        type: "error",
        revision: 112,
        buildDurationMs: 1,
        message: "obsolete preview failure",
      }, "*");
    });
    await page.waitForTimeout(50);
    assert.equal(
      await page.locator(".toast--error").count(),
      0,
      "an obsolete preview error replaced a newer snapshot",
    );

    const staleReconciliation = structuredClone(finalSnapshot);
    staleReconciliation.stale = true;
    staleReconciliation.build_diagnostics = failed.build_diagnostics;
    await postSnapshot(page, 114, staleReconciliation, 8);
    await page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    ).click();
    await openSelectionStyle(page);
    const editCountBeforeMissingTarget = await messageCount(page, "editShapeStyle");
    await setSelectionFillColor(page, "#0f766e");
    assert.equal(await messageCount(page, "editShapeStyle"), editCountBeforeMissingTarget,
      "a stale style edit was sent before target reconciliation");
    const missingShapeTarget = structuredClone(finalSnapshot);
    missingShapeTarget.shape_editing = missingShapeTarget.shape_editing.filter((target) =>
      target.binding !== "summary"
    );
    await postSnapshot(page, 115, missingShapeTarget, 9);
    await page.waitForFunction(() => document.querySelector(".toast--error")?.textContent ===
      "The target shape changed before the edit could be applied.");
    assert.equal(
      await page.locator(".toast--error").textContent(),
      "The target shape changed before the edit could be applied.",
      "a queued shape reconciliation failure was hidden or mislabeled",
    );
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");
    await postSnapshot(page, 116, finalSnapshot, 9);
    await page.waitForFunction(() => !document.querySelector(".toast--error"));
    await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas')
      .evaluate((canvas) => {
        canvas.dataset.identity = "retained-through-status";
      });

    await postBuildStatus(page, 117, "building");
    await expectBuildStatus(page, "building", "Building…");
    await postBuildStatus(page, 117, "unavailable");
    await expectBuildStatus(
      page,
      "unavailable",
      "Language server unavailable",
    );
    await postBuildStatus(page, 116, "building");
    await expectBuildStatus(
      page,
      "unavailable",
      "Language server unavailable",
    );
    assert.equal(
      await page.locator('.page-shell[data-page-id="11"] .ss-pdf > canvas')
        .getAttribute("data-identity"),
      "retained-through-status",
      "build status changes recreated the rendered preview",
    );

    await page.getByRole("button", { name: "Pages" }).click();
    assert.equal(await page.locator("aside.sidebar").count(), 0, "active sidebar did not close through its toolbar button");
    await page.getByRole("button", { name: "Outline" }).click();
    assert.equal(await page.locator(".sidebar-title").textContent(), "Outline");
    assert(await page.locator(".outline-row").count() >= 4, "outline sidebar omitted document structure");
    const outlineLock = page.getByRole("button", { name: "Lock Detail" });
    await outlineLock.click();
    assert.equal(
      await page.locator('.object-hit[data-object-id="202"]').first()
        .getAttribute("data-object-locked"),
      "true",
      "the outline lock did not affect the canvas object",
    );
    await page.locator('.object-hit[data-object-id="202"]').first().click();
    assert.equal(
      await page.locator('.object-hit[data-object-id="202"].is-selected').count(),
      0,
      "clicking a locked object selected it on the canvas",
    );
    assert.equal(
      await page.locator(".object-sheet").count(),
      0,
      "clicking a locked object opened its editing controls",
    );
    await page.getByRole("button", { name: "Detail", exact: true }).click();
    assert.equal(
      await page.locator('.object-hit[data-object-id="202"].is-selected').count(),
      0,
      "choosing a locked object in the outline selected it",
    );
    await page.getByRole("button", { name: "Unlock Detail" }).click();

    const restarted = structuredClone(finalSnapshot);
    restarted.generation = 1;
    restarted.snapshot_id = "1-restarted";
    restarted.layout.pages[1].name = "Restarted";
    await postBuildStatus(page, 118, "building");
    await expectBuildStatus(page, "building", "Building…");
    await postSnapshot(page, 118, restarted, 9);
    await expectBuildStatus(page, "complete", "Build complete");
    await page.waitForFunction(() => [...document.querySelectorAll(".page-caption")]
      .some((caption) => caption.textContent === "Restarted"));
    assert.equal(await page.evaluate(() => globalThis.__retiringPdfRoots.every((root) =>
      !root.isConnected && root.dataset.ssPdfRenderRoot === undefined
    )), true, "snapshot replacement retained PDF controllers from the old snapshot");

    const lifecycle = await page.evaluate(async () => {
      const pdf = await import("./pdf.js");
      const emptied = document.createElement("div");
      emptied.innerHTML = '<div class="ss-pdf"></div>';
      document.body.append(emptied);
      const obsolete = pdf.renderPdfItems(emptied);
      emptied.replaceChildren();
      await pdf.renderPdfItems(emptied);
      await obsolete;

      const pending = document.createElement("div");
      pending.innerHTML = '<div class="ss-pdf"></div>';
      document.body.append(pending);
      const starting = pdf.renderPdfItems(pending);
      await pdf.disposePdfRuntime();
      await starting;
      return {
        emptied: emptied.dataset.ssPdfRenderRoot,
        pending: pending.dataset.ssPdfRenderRoot,
      };
    });
    assert.equal(lifecycle.emptied, undefined,
      "removing every PDF item retained the old editor mount");
    assert.equal(lifecycle.pending, undefined,
      "editor PDF runtime disposal retained an in-flight mount");
  } finally {
    releasePdfRequest?.();
    await page.close();
  }
  await exerciseComponentWidth(browser, baseUrl, editorSnapshot());
});

async function exerciseDeferredSnapshotDuringDrag(browser, baseUrl, initial) {
  const page = await browser.newPage({ viewport: { width: 760, height: 720 } });
  try {
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() =>
      globalThis.__messages?.some((message) => message.type === "ready")
    );
    await postSnapshot(page, 1, initial, 1);
    assert.deepEqual(await lastMessage(page, "snapshotResources"), {
      type: "snapshotResources",
      observedSnapshotId: initial.snapshot_id,
      retainedSnapshotIds: [initial.snapshot_id],
    });
    const target = page.locator(
      '.page-shell[data-page-id="11"] .object-hit[data-object-id="101"]',
    );
    const preview = page.locator(
      '.page-shell[data-page-id="11"] .ss-item[data-ss-node-id="101"]',
    );
    const bounds = await target.boundingBox();
    assert(bounds, "drag deferral fixture omitted its movable object");
    const x = bounds.x + bounds.width / 2;
    const y = bounds.y + bounds.height / 2;
    await page.mouse.move(x, y);
    await page.mouse.down();
    await page.mouse.move(x + 32, y + 24, { steps: 3 });
    const dragged = await preview.boundingBox();
    assert(dragged, "drag deferral fixture lost its provisional object");
    assert.equal(await target.evaluate((node) => node.classList.contains("is-dragging")), true);

    const refreshCount = await messageCount(page, "refreshFull");
    await page.evaluate(() => {
      const surface = document.querySelector(
        '.page-shell[data-page-id="11"] .page-surface',
      );
      globalThis.__deferredInteractionUpdates = 0;
      globalThis.__deferredInteractionObserver = new MutationObserver(
        (records) => {
          for (const record of records) {
            for (const node of record.addedNodes) {
              if (node instanceof Element &&
                  node.classList.contains("interaction-layer")) {
                globalThis.__deferredInteractionUpdates += 1;
              }
            }
          }
        },
      );
      globalThis.__deferredInteractionObserver.observe(surface, {
        childList: true,
      });
    });
    const firstPatch = deferredTranslationPatch(
      initial,
      101,
      { x: 7, y: 4 },
      "first-deferred-patch",
    );
    await postSnapshot(page, 2, firstPatch, 1);
    const latestPatch = deferredTranslationPatch(
      firstPatch,
      101,
      { x: 5, y: -1 },
      "latest-deferred-patch",
    );
    await postSnapshot(page, 3, latestPatch, 1);
    assert.deepEqual(await lastMessage(page, "snapshotResources"), {
      type: "snapshotResources",
      observedSnapshotId: latestPatch.snapshot_id,
      retainedSnapshotIds: [initial.snapshot_id, latestPatch.snapshot_id],
    });
    await page.waitForTimeout(50);
    assert.equal(
      await page.locator(
        '[data-ss-node-id="101"][data-ss-base-translation-x]',
      ).count(),
      0,
      "a deferred translation patch was rendered before the drag ended",
    );
    assert.equal(await target.evaluate((node) => node.classList.contains("is-dragging")), true,
      "a compiled snapshot canceled the active drag");
    const retainedDuringDrag = await preview.boundingBox();
    assert(
      Math.abs(retainedDuringDrag.x - dragged.x) < 1 &&
        Math.abs(retainedDuringDrag.y - dragged.y) < 1,
      "a compiled snapshot reset the provisional position during the drag",
    );

    await page.mouse.up();
    const translation = await lastMessage(page, "translate");
    assert.equal(translation.snapshotId, initial.snapshot_id,
      "the drag was submitted against a snapshot that was not yet visible");
    await page.waitForSelector("[data-ss-pending-translation='true']");
    await page.waitForFunction(() => {
      const item = document.querySelector(
        '.page-shell[data-page-id="11"] [data-ss-node-id="101"]',
      );
      return Number(item?.dataset.ssBaseTranslationX) === 12 &&
        Number(item?.dataset.ssBaseTranslationY) === 3;
    });
    assert.equal(
      await page.evaluate(() => {
        globalThis.__deferredInteractionObserver.disconnect();
        return globalThis.__deferredInteractionUpdates;
      }),
      1,
      "a deferred patch chain triggered more than one interaction update",
    );
    assert.equal(await messageCount(page, "refreshFull"), refreshCount,
      "a chained deferred patch requested an unnecessary full snapshot");
    assert.deepEqual(await lastMessage(page, "snapshotResources"), {
      type: "snapshotResources",
      observedSnapshotId: latestPatch.snapshot_id,
      retainedSnapshotIds: [latestPatch.snapshot_id],
    });
    const retainedAfterDrag = await preview.boundingBox();
    assert(
      Math.abs(retainedAfterDrag.x - dragged.x) < 1 &&
        Math.abs(retainedAfterDrag.y - dragged.y) < 1,
      "applying the deferred snapshot reset the completed drag",
    );

    await page.getByRole("button", { name: "Pan view" }).click();
    const viewport = page.locator(".viewport");
    const viewportBounds = await viewport.boundingBox();
    assert(viewportBounds, "deferred full-display fixture lost its viewport");
    await page.mouse.move(
      viewportBounds.x + viewportBounds.width / 2,
      viewportBounds.y + viewportBounds.height / 2,
    );
    await page.mouse.down();
    await page.mouse.move(
      viewportBounds.x + viewportBounds.width / 2 + 18,
      viewportBounds.y + viewportBounds.height / 2 + 12,
      { steps: 2 },
    );
    assert.equal(await viewport.evaluate((node) =>
      node.classList.contains("viewport--panning")
    ), true, "the full-display deferral fixture did not start panning");

    const beforeFull = deferredTranslationPatch(
      latestPatch,
      102,
      { x: 4, y: 2 },
      "deferred-before-full-display",
    );
    await postSnapshot(page, 4, beforeFull, 1);
    const full = structuredClone(initial);
    full.generation += 4;
    full.snapshot_id = "deferred-full-display";
    full.display.html = full.display.html.replace(
      'class="ss-page"',
      'class="ss-page" data-deferred-snapshot="true"',
    );
    await postSnapshot(page, 5, full, 1);
    const afterFull = deferredTranslationPatch(
      full,
      102,
      { x: 9, y: 6 },
      "deferred-after-full-display",
    );
    await postSnapshot(page, 6, afterFull, 1);
    assert.deepEqual(await lastMessage(page, "snapshotResources"), {
      type: "snapshotResources",
      observedSnapshotId: afterFull.snapshot_id,
      retainedSnapshotIds: [latestPatch.snapshot_id, afterFull.snapshot_id],
    });
    await page.waitForTimeout(50);
    assert.equal(await page.locator("[data-deferred-snapshot]").count(), 0,
      "a full display was rendered before panning ended");

    await page.mouse.up();
    await page.waitForSelector("[data-deferred-snapshot]");
    await page.waitForFunction(() => {
      const item = document.querySelector(
        '.page-shell[data-page-id="11"] [data-ss-node-id="102"]',
      );
      return Number(item?.dataset.ssBaseTranslationX) === 9 &&
        Number(item?.dataset.ssBaseTranslationY) === 6;
    });
    assert.equal(await messageCount(page, "refreshFull"), refreshCount,
      "a patch after a deferred full display lost its new display base");
    assert.deepEqual(await lastMessage(page, "snapshotResources"), {
      type: "snapshotResources",
      observedSnapshotId: afterFull.snapshot_id,
      retainedSnapshotIds: [afterFull.snapshot_id],
    });
  } finally {
    await page.close();
  }
}

async function exerciseComponentWidth(browser, baseUrl, initial) {
  const page = await browser.newPage({ viewport: { width: 560, height: 920 } });
  try {
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() =>
      globalThis.__messages?.some((message) => message.type === "ready")
    );
    const grouped = structuredClone(initial);
    grouped.layout.objects.push({
      id: 203,
      page_id: 22,
      name: "detail_child",
      x: 580,
      y: 500,
      width: 30,
      height: 30,
      group: false,
    });
    grouped.outline.push({
      id: 203,
      parent_id: 202,
      page_id: 22,
      kind: "object",
      label: "Detail child",
    });
    await postSnapshot(page, 1, grouped);
    const childRect = page.locator(
      '.page-shell[data-page-id="22"] ' +
      '.object-hit[data-object-id="203"] > .object-hit-rect',
    );
    assert.deepEqual(
      await childRect.evaluate((node) => ({
        x: Number(node.getAttribute("x")),
        width: Number(node.getAttribute("width")),
      })),
      { x: 580, width: 30 },
      "a rendered descendant expanded its editable ancestor across the page",
    );
    const target = page.locator(
      '.page-shell[data-page-id="22"] .object-hit[data-object-id="202"]',
    );
    const preview = page.locator(
      '.page-shell[data-page-id="22"] .ss-item[data-ss-node-id="202"]',
    );
    await target.click();
    assert.equal(await page.locator('input[aria-label="Placement width"]').count(), 0,
      "the selection bar offered a width field; widths change on the page");
    const handle = page.locator(
      '.page-shell[data-page-id="22"] .component-width-handle',
    );
    assert.equal(await handle.count(), 1,
      "the selected component omitted or duplicated its right-side width handle");
    await handle.scrollIntoViewIfNeeded();
    const box = await handle.boundingBox();
    assert(box, "the component width handle had no bounds");
    const x = box.x + box.width / 2;
    const y = box.y + box.height / 2;
    await page.mouse.move(x, y);
    assert.equal(
      await page.evaluate(({ x: clientX, y: clientY }) =>
        document.elementFromPoint(clientX, clientY)?.getAttribute("class"), { x, y }),
      "component-width-hit",
      "the component width handle was covered by another editor control",
    );
    await page.mouse.down();
    assert.equal(
      await target.evaluate((node) =>
        node.classList.contains("is-editing-component-width")
      ),
      true,
      "pressing the component width handle did not start resizing",
    );
    await page.mouse.move(x + 50, y, { steps: 3 });
    await page.mouse.up();
    const edit = await lastMessage(page, "resizeComponentWidth");
    assert.equal(edit.nodeId, 202);
    assert.equal(edit.pageId, 22);
    assert(edit.toBounds.width > 380,
      `the right-side handle did not increase component width: ${JSON.stringify(edit)}`);
    const provisionalWidth = await preview.evaluate((node) =>
      Number.parseFloat(node.style.width)
    );
    assert(Math.abs(provisionalWidth - edit.toBounds.width) < 0.01,
      "the provisional component rendering did not use the requested width");
    await postComponentWidthEditResult(page, {
      requestId: edit.requestId,
      status: "rejected",
      message: "width rejected for visual test",
    });
    await page.waitForFunction(() =>
      !document.querySelector("[data-ss-pending-width]")
    );
    assert.equal(
      await preview.evaluate((node) => Number.parseFloat(node.style.width)),
      380,
      "rejecting a component width edit did not restore the authoritative width",
    );
  } finally {
    await page.close();
  }
}

async function postSnapshot(page, revision, value, documentVersion = 1) {
  await page.evaluate(({ deliveryRevision, snapshotValue, version }) => {
    window.postMessage({
      type: "snapshot",
      revision: deliveryRevision,
      documentVersion: version,
      buildDurationMs: 1234,
      snapshot: snapshotValue,
    }, "*");
  }, { deliveryRevision: revision, snapshotValue: value, version: documentVersion });
}

function deferredTranslationPatch(source, nodeId, translation, snapshotId) {
  const result = structuredClone(source);
  result.generation += 1;
  result.snapshot_id = snapshotId;
  const object = result.layout.objects.find((candidate) =>
    candidate.id === nodeId
  );
  assert(object, `deferred translation fixture omitted object ${nodeId}`);
  object.x += translation.x;
  object.y -= translation.y;
  result.display = {
    schema: 3,
    kind: "translation_patch",
    base_snapshot_id: source.snapshot_id,
    translations: [{
      node_id: nodeId,
      x: translation.x,
      y: translation.y,
    }],
  };
  return result;
}

async function postBuildStatus(page, revision, status) {
  await page.evaluate((message) => window.postMessage(message, "*"), {
    type: "buildStatus",
    revision,
    status,
  });
}

async function postShapeEditResult(page, result) {
  await page.evaluate((message) => window.postMessage({
    type: "shapeEditResult",
    ...message,
  }, "*"), result);
}

async function postComponentDeleteResult(page, result) {
  await page.evaluate((message) => window.postMessage({
    type: "componentDeleteResult",
    ...message,
  }, "*"), result);
}

async function postComponentWidthEditResult(page, result) {
  await page.evaluate((message) => window.postMessage({
    type: "componentWidthEditResult",
    ...message,
  }, "*"), result);
}

async function postIconCatalog(page, requestId, result) {
  await page.evaluate(({ catalogRequestId, catalogResult }) => window.postMessage({
    type: "iconCatalog",
    requestId: catalogRequestId,
    result: catalogResult,
  }, "*"), { catalogRequestId: requestId, catalogResult: result });
}

async function postIconCatalogError(page, requestId, message) {
  await page.evaluate((error) => window.postMessage({
    type: "iconCatalogError",
    requestId: error.requestId,
    message: error.message,
  }, "*"), { requestId, message });
}

async function postIconEditResult(page, result) {
  await page.evaluate((message) => window.postMessage({
    type: "iconEditResult",
    ...message,
  }, "*"), result);
}

async function horizontalViewportCenterRatio(page) {
  return page.locator(".viewport").evaluate((viewport) =>
    (viewport.scrollLeft + viewport.clientWidth / 2) / viewport.scrollWidth
  );
}

async function dispatchPinch(page, deltaY) {
  const viewport = page.locator(".viewport");
  const box = await viewport.boundingBox();
  assert(box, "the editor viewport had no bounds for pinch zoom");
  await viewport.dispatchEvent("wheel", {
    ctrlKey: true,
    deltaMode: 0,
    deltaY,
    clientX: box.x + box.width / 2,
    clientY: box.y + box.height / 2,
  });
}

async function expectBuildStatus(page, status, label) {
  await page.waitForFunction(({ expectedStatus, expectedLabel }) => {
    const node = document.querySelector(".build-status");
    return node?.classList.contains(`build-status--${expectedStatus}`) &&
      node.querySelector(".build-status-label")?.textContent === expectedLabel;
  }, { expectedStatus: status, expectedLabel: label });
  const node = page.locator(".build-status");
  assert.equal(await node.getAttribute("role"), "status");
  assert.equal(await node.getAttribute("title"), label);
}

async function horizontalPageMarginRatio(page) {
  await page.waitForFunction(() => {
    const viewport = document.querySelector(".viewport");
    const surface = document.querySelector(".page-surface");
    if (!viewport || !surface) return false;
    const viewportRect = viewport.getBoundingClientRect();
    const surfaceRect = surface.getBoundingClientRect();
    const expectedMargin = viewportRect.width * 0.04;
    return Math.abs(surfaceRect.left - viewportRect.left - expectedMargin) < 1;
  });
  return await page.evaluate(() => {
    const viewportRect = document.querySelector(".viewport").getBoundingClientRect();
    const surfaceRect = document.querySelector(".page-surface").getBoundingClientRect();
    return (surfaceRect.left - viewportRect.left) / viewportRect.width;
  });
}

async function lastMessage(page, type) {
  return await page.evaluate((messageType) => {
    const values = globalThis.__messages.filter((message) => message.type === messageType);
    return values.at(-1) ?? null;
  }, type);
}

async function messageCount(page, type) {
  return await page.evaluate(
    (messageType) => globalThis.__messages.filter((message) =>
      message.type === messageType
    ).length,
    type,
  );
}


// The selection bar shows a shape's style controls whenever it is selected.
async function openSelectionStyle(page) {
  await page.locator(".object-sheet .style-pick").first().waitFor();
}

// Function declarations are hoisted above the top-level checks; a constant
// here would not be initialized yet.
function strokeStyleLabels() {
  return { solid: "Solid", dashed: "Dashed", dotted: "Dotted", dash_dot: "Dash-dot" };
}

// Picks a dash pattern from the selection bar's stroke or line style menu.
async function chooseSelectionStrokeStyle(page, style) {
  const sheet = page.locator(".object-sheet");
  await sheet.locator(".dash-pick").click();
  await sheet.locator(".dash-panel").getByRole("button", { name: strokeStyleLabels()[style], exact: true }).click();
}

// Sets the color field in the selection bar's fill panel.
async function setSelectionFillColor(page, color) {
  await page.locator('.object-sheet .paint-panel input[aria-label="Fill color"]').evaluate((input, value) => {
    input.value = value;
    input.dispatchEvent(new Event("change", { bubbles: true }));
  }, color);
}

async function selectionStrokeStyle(page) {
  const title = await page.locator(".object-sheet .dash-pick").getAttribute("title");
  return Object.entries(strokeStyleLabels()).find(([, label]) => title.endsWith(`: ${label}`))?.[0];
}
