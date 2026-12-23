// The 0.2.2 selection rules: a single click on a row changes nothing, only
// the checkbox (or Space) selects, and a double-click (or Enter) opens.
// Reads only the "lab-browse" bucket, so it does not depend on other specs.
import fs from "node:fs";
import path from "node:path";
import { browser, $, expect } from "@wdio/globals";
import { DOWNLOADS, SEED } from "../lab.js";
import {
  actionButton,
  breadcrumbs,
  ensureLabAccount,
  goToBreadcrumb,
  openBucket,
  requestCounts,
  row,
  rowCheckbox,
  rowNames,
  shot,
  transfers,
  waitForListing,
  waitForTransfer,
} from "../helpers.js";

const ROOT = ["/", "lab-browse/"];
const ROOT_ROWS = ["docs", "photos", "notes.txt", "readme.txt"];
const ROOT_COUNT = "4 items (20 bytes)";
const ACTIONS = ["download", "copy", "move", "open", "delete"];

// Retrying assertions: each waits until the UI settles or times out.
const expectSelected = async (name) => {
  await expect(row(name)).toHaveElementClass("selected");
  await expect(rowCheckbox(name)).toBeSelected();
};
const expectNotSelected = async (name) => {
  await expect(row(name)).not.toHaveElementClass("selected");
  await expect(rowCheckbox(name)).not.toBeSelected();
};
const expectCount = (text) => expect($(".count-label")).toHaveText(text);
const expectCrumbs = (crumbs) =>
  browser.waitUntil(async () => JSON.stringify(await breadcrumbs()) === JSON.stringify(crumbs), {
    timeoutMsg: `breadcrumbs never became ${crumbs.join(" ")}`,
  });

async function expectNothingSelected() {
  for (const name of ROOT_ROWS) await expectNotSelected(name);
  await expectCount(ROOT_COUNT);
  for (const kind of ACTIONS) await expect(actionButton(kind)).toBeDisabled();
}

/**
 * A plain left click on a non-checkbox cell, checked to change nothing: the
 * pause gives a wrongly wired click time to render, and the fake server's
 * counters prove it sent no request (no listing, download, upload or delete).
 */
async function clickRowExpectingNoEffect(name) {
  const before = await requestCounts();
  await row(name).$(".size-cell").click();
  await browser.pause(400);
  expect(await requestCounts()).toEqual(before);
}

describe("Selection rules (0.2.2)", () => {
  before(async () => {
    await ensureLabAccount();
    await openBucket("lab-browse");
    expect(await rowNames()).toEqual(ROOT_ROWS);
  });

  it("a single click on a file row selects nothing and opens nothing", async () => {
    const tasksBefore = (await transfers()).length;
    await clickRowExpectingNoEffect("readme.txt");
    await expectNothingSelected();
    expect(await breadcrumbs()).toEqual(ROOT);
    expect((await transfers()).length).toBe(tasksBefore);
    await shot("single-click-file-no-selection");
  });

  it("a single click on a folder row neither selects nor opens it", async () => {
    await clickRowExpectingNoEffect("docs");
    await expectNothingSelected();
    expect(await breadcrumbs()).toEqual(ROOT);
    expect(await rowNames()).toEqual(ROOT_ROWS);
  });

  it("the checkbox selects the row", async () => {
    await rowCheckbox("readme.txt").click();
    await expectSelected("readme.txt");
    await expectCount(`${ROOT_COUNT}, 1 selected`);
    for (const kind of ACTIONS) await expect(actionButton(kind)).toBeEnabled();
    expect(await breadcrumbs()).toEqual(ROOT);
    await shot("checkbox-selects");
  });

  it("a single click on a selected row keeps it selected", async () => {
    await clickRowExpectingNoEffect("readme.txt");
    await expectSelected("readme.txt");
    await expectCount(`${ROOT_COUNT}, 1 selected`);
  });

  it("a single click on another row neither adds it nor replaces the selection", async () => {
    await clickRowExpectingNoEffect("notes.txt");
    await expectNotSelected("notes.txt");
    await expectSelected("readme.txt");
    await expectCount(`${ROOT_COUNT}, 1 selected`);
  });

  it("checkboxes add to and remove from the selection", async () => {
    await rowCheckbox("notes.txt").click();
    await expectSelected("notes.txt");
    await expectCount(`${ROOT_COUNT}, 2 selected`);
    await rowCheckbox("readme.txt").click();
    await expectNotSelected("readme.txt");
    await expectCount(`${ROOT_COUNT}, 1 selected`);
    await rowCheckbox("notes.txt").click();
    await expectNothingSelected();
  });

  it("Select all selects every row and clears again", async () => {
    await $('input[aria-label="Select all"]').click();
    await expectCount(`${ROOT_COUNT}, 4 selected`);
    for (const name of ROOT_ROWS) await expectSelected(name);
    // Files are part of the selection, so Download is available.
    await expect(actionButton("download")).toBeEnabled();
    await $('input[aria-label="Select all"]').click();
    await expectNothingSelected();
  });

  it("Download stays disabled when only a folder is selected", async () => {
    await rowCheckbox("docs").click();
    await expectCount(`${ROOT_COUNT}, 1 selected`);
    await expect(actionButton("download")).toBeDisabled();
    await expect(actionButton("open")).toBeEnabled();
    await rowCheckbox("docs").click();
    await expectNothingSelected();
  });

  it("double-clicking a folder's checkbox does not open the folder", async () => {
    const before = await requestCounts();
    await rowCheckbox("docs").doubleClick();
    await browser.pause(400);
    // Opening the folder would have listed it.
    expect(await requestCounts()).toEqual(before);
    expect(await breadcrumbs()).toEqual(ROOT);
    // Two clicks toggle it on and off again.
    await expectNotSelected("docs");
  });

  it("double-clicking a folder row opens it and clears the selection", async () => {
    await rowCheckbox("readme.txt").click();
    await expectCount(`${ROOT_COUNT}, 1 selected`);
    await row("docs").$(".size-cell").doubleClick();
    await expectCrumbs([...ROOT, "docs/"]);
    await waitForListing();
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    await expectCount("2 items (10 bytes)");
    await shot("double-click-opens-folder");
    await goToBreadcrumb("lab-browse/");
    await expectNothingSelected();
  });

  it("double-clicking a file row downloads it, without navigating or selecting", async () => {
    const target = path.join(DOWNLOADS, "readme.txt");
    fs.rmSync(target, { force: true });
    await row("readme.txt").$(".name-cell").doubleClick();
    await waitForTransfer("Download readme.txt");
    expect(fs.readFileSync(target, "utf8")).toBe(SEED["lab-browse/readme.txt"]);
    expect(await breadcrumbs()).toEqual(ROOT);
    await expectNotSelected("readme.txt");
    await expectCount(ROOT_COUNT);
    await shot("double-click-downloads-file");
  });

  it("Space on a focused row toggles its selection; Enter opens a folder", async () => {
    await row("notes.txt").click();
    await browser.keys(" ");
    await expectSelected("notes.txt");
    await browser.keys(" ");
    await expectNotSelected("notes.txt");
    await row("photos").click();
    await browser.keys("Enter");
    await expectCrumbs([...ROOT, "photos/"]);
    await waitForListing();
    expect(await rowNames()).toEqual(["cat.jpg"]);
    await goToBreadcrumb("lab-browse/");
  });

  it("Open opens the selected folder", async () => {
    await rowCheckbox("docs").click();
    await actionButton("open").click();
    await expectCrumbs([...ROOT, "docs/"]);
    await waitForListing();
    await goToBreadcrumb("lab-browse/");
  });
});
