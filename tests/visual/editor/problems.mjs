import assert from "node:assert/strict";
import path from "node:path";

// Layout problems show where they are, once ss.toml turns them on: a marker on
// the placement, a count in the selection bar with the reasons, and a marker on
// the page thumbnail.
export async function exerciseLayoutProblems(browser, baseUrl, snapshot, output) {
  const page = await browser.newPage({ viewport: { width: 1024, height: 760 } });
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  try {
    const value = structuredClone(snapshot);
    value.layout.problems = [{
      code: "PageOverflow",
      severity: "warning",
      page_id: 22,
      node_id: 202,
      overflow_left: 0,
      overflow_right: 12.5,
      overflow_top: 0,
      overflow_bottom: 4,
    }];
    value.layout.failures = [{
      code: "ConstraintConflict",
      message: "detail.left is fixed at 240 and at 260",
      constraint: { target: { type: "node", node_id: 202, label: "detail", anchor: "left" } },
    }];
    await page.goto(`${baseUrl}/index.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => globalThis.__messages?.some((message) => message.type === "ready"));
    await page.evaluate((snapshot) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 100, snapshot, documentVersion: 1 },
    })), value);
    const markers = page.locator(".problem-marker, .page-problem-marker");
    await page.locator(".page-entry").nth(1).waitFor();
    assert.equal(await markers.count(), 0, "problems showed before the setting enabled them");

    await showProblems(page, true);
    const entries = page.locator(".page-entry");
    await entries.nth(1).locator(".page-problem-marker").waitFor();
    assert.equal(await entries.nth(0).locator(".page-problem-marker").count(), 0);
    assert.equal(await entries.nth(1).locator(".page-problem-marker").count(), 1,
      "the page with problems has no marker in the page list");
    assert.match(await entries.nth(1).getAttribute("title"), /\(2 layout problems\)$/);
    assert.match(await entries.nth(1).locator(".page-problem-marker").getAttribute("class"),
      /page-problem-marker--error/, "the page marker did not take the worst severity");

    await entries.nth(1).click();
    const target = page.locator('.object-hit[data-object-id="202"]');
    const marker = target.locator(".problem-marker");
    assert.equal(await marker.count(), 1, "the placement with problems has no marker");
    assert.match(await marker.getAttribute("class"), /problem-marker--error/,
      "a constraint failure did not raise the marker to an error");
    assert.equal(await page.locator(".problem-marker").count(), 1,
      "a placement without problems has a marker");

    await target.click();
    const button = page.getByRole("button", { name: "Layout problems", exact: true });
    assert.equal(await button.textContent(), "2");
    await button.click();
    const items = page.locator(".problem-list .problem");
    assert.deepEqual(await items.allInnerTexts(), [
      "PageOverflow\nExtends past the page: 12.5pt right, 4pt below.",
      "ConstraintConflict\ndetail.left is fixed at 240 and at 260",
    ]);
    if (output) await page.screenshot({ path: path.join(output, "layout-problems.png") });

    // A clean snapshot clears every marker.
    await page.evaluate((snapshot) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 101, snapshot, documentVersion: 2 },
    })), { ...snapshot, snapshot_id: "clean" });
    await page.waitForFunction(() => !document.querySelector(".problem-marker, .page-problem-marker"));
    assert.equal(await page.getByRole("button", { name: "Layout problems", exact: true }).count(), 0);

    // Turning the setting off hides the problems of the snapshot on screen.
    await page.evaluate((snapshot) => window.dispatchEvent(new MessageEvent("message", {
      data: { type: "snapshot", revision: 102, snapshot, documentVersion: 3 },
    })), { ...value, snapshot_id: "problems-again" });
    await entries.nth(1).locator(".page-problem-marker").waitFor();
    await showProblems(page, false);
    await page.waitForFunction(() => !document.querySelector(".problem-marker, .page-problem-marker"));
    assert.deepEqual(errors, []);
  } finally {
    await page.close();
  }
}

function showProblems(page, value) {
  return page.evaluate((showProblems) => window.dispatchEvent(new MessageEvent("message", {
    data: { type: "settings", showProblems },
  })), value);
}
