// The 0.2.2 selection rules: a single click on a row changes nothing, only
// the checkbox (or Space) selects, and a double-click (or Enter) opens.
import fs from "node:fs";
import path from "node:path";
import { browser, $, expect } from "@wdio/globals";
import { DOWNLOADS, SEED } from "../lab.js";
import {
  actionButton,
  breadcrumbs,
  countLabel,
  ensureLabAccount,
  goToBreadcrumb,
  isSelected,
  openBucket,
  row,
  rowCheckbox,
  rowNames,
  shot,
  transfers,
  waitForListing,
  waitForTransfer,
} from "../helpers.js";

const ROOT = ["/", "lab/"];
const ROOT_ROWS = ["docs", "photos", "notes.txt", "readme.txt"];

async function expectNothingSelected() {
  for (const name of ROOT_ROWS) {
    expect(await isSelected(name)).toBe(false);
    await expect(rowCheckbox(name)).not.toBeSelected();
  }
  expect(await countLabel()).not.toContain("selected");
  for (const kind of ["download", "copy", "move", "open", "delete"]) {
    await expect(actionButton(kind)).toBeDisabled();
  }
}

/** A plain left click on a non-checkbox cell of the row. */
async function clickRow(name) {
  await row(name).$(".size-cell").click();
  // Give React a moment; a wrongly wired click would have rendered by now.
  await browser.pause(400);
}

describe("Selection rules (0.2.2)", () => {
  before(async () => {
    await ensureLabAccount();
    await openBucket("lab");
    expect(await rowNames()).toEqual(ROOT_ROWS);
  });

  it("a single click on a file row selects nothing and opens nothing", async () => {
    const tasksBefore = (await transfers()).length;
    await clickRow("readme.txt");
    await expectNothingSelected();
    expect(await breadcrumbs()).toEqual(ROOT);
    expect((await transfers()).length).toBe(tasksBefore);
    await shot("single-click-file-no-selection");
  });

  it("a single click on a folder row neither selects nor opens it", async () => {
    await clickRow("docs");
    await expectNothingSelected();
    expect(await breadcrumbs()).toEqual(ROOT);
    expect(await rowNames()).toEqual(ROOT_ROWS);
  });

  it("the checkbox selects the row", async () => {
    await rowCheckbox("readme.txt").click();
    await expect(rowCheckbox("readme.txt")).toBeSelected();
    expect(await isSelected("readme.txt")).toBe(true);
    expect(await countLabel()).toBe("4 items (20 bytes), 1 selected");
    for (const kind of ["download", "copy", "move", "open", "delete"]) {
      await expect(actionButton(kind)).toBeEnabled();
    }
    expect(await breadcrumbs()).toEqual(ROOT);
    await shot("checkbox-selects");
  });

  it("a single click on a selected row keeps it selected", async () => {
    await clickRow("readme.txt");
    expect(await isSelected("readme.txt")).toBe(true);
    expect(await countLabel()).toBe("4 items (20 bytes), 1 selected");
  });

  it("a single click on another row neither adds it nor replaces the selection", async () => {
    await clickRow("notes.txt");
    expect(await isSelected("notes.txt")).toBe(false);
    expect(await isSelected("readme.txt")).toBe(true);
    expect(await countLabel()).toBe("4 items (20 bytes), 1 selected");
  });

  it("checkboxes add to and remove from the selection", async () => {
    await rowCheckbox("notes.txt").click();
    expect(await countLabel()).toBe("4 items (20 bytes), 2 selected");
    expect(await isSelected("notes.txt")).toBe(true);
    await rowCheckbox("readme.txt").click();
    expect(await isSelected("readme.txt")).toBe(false);
    expect(await countLabel()).toBe("4 items (20 bytes), 1 selected");
    await rowCheckbox("notes.txt").click();
    await expectNothingSelected();
  });

  it("Select all selects every row and clears again", async () => {
    await $('input[aria-label="Select all"]').click();
    expect(await countLabel()).toBe("4 items (20 bytes), 4 selected");
    for (const name of ROOT_ROWS) expect(await isSelected(name)).toBe(true);
    // Files are part of the selection, so Download is available.
    await expect(actionButton("download")).toBeEnabled();
    await $('input[aria-label="Select all"]').click();
    await expectNothingSelected();
  });

  it("Download stays disabled when only a folder is selected", async () => {
    await rowCheckbox("docs").click();
    expect(await countLabel()).toBe("4 items (20 bytes), 1 selected");
    await expect(actionButton("download")).toBeDisabled();
    await expect(actionButton("open")).toBeEnabled();
    await rowCheckbox("docs").click();
    await expectNothingSelected();
  });

  it("double-clicking a folder's checkbox does not open the folder", async () => {
    await rowCheckbox("docs").doubleClick();
    await browser.pause(400);
    expect(await breadcrumbs()).toEqual(ROOT);
    // Two clicks toggle it on and off again.
    expect(await isSelected("docs")).toBe(false);
  });

  it("double-clicking a folder row opens it and clears the selection", async () => {
    await rowCheckbox("readme.txt").click();
    expect(await countLabel()).toContain("1 selected");
    await row("docs").$(".size-cell").doubleClick();
    await browser.waitUntil(async () => (await breadcrumbs()).at(-1) === "docs/", {
      timeoutMsg: "double-click did not open docs",
    });
    await waitForListing();
    expect(await breadcrumbs()).toEqual([...ROOT, "docs/"]);
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    expect(await countLabel()).not.toContain("selected");
    await shot("double-click-opens-folder");
    await goToBreadcrumb("lab/");
    await expectNothingSelected();
  });

  it("double-clicking a file row downloads it, without navigating or selecting", async () => {
    const target = path.join(DOWNLOADS, "readme.txt");
    fs.rmSync(target, { force: true });
    await row("readme.txt").$(".name-cell").doubleClick();
    await waitForTransfer("Download readme.txt");
    expect(fs.readFileSync(target, "utf8")).toBe(SEED["lab/readme.txt"]);
    expect(await breadcrumbs()).toEqual(ROOT);
    expect(await isSelected("readme.txt")).toBe(false);
    expect(await countLabel()).not.toContain("selected");
    await shot("double-click-downloads-file");
  });

  it("Space on a focused row toggles its selection; Enter opens a folder", async () => {
    await row("notes.txt").click();
    await browser.keys(" ");
    expect(await isSelected("notes.txt")).toBe(true);
    await browser.keys(" ");
    expect(await isSelected("notes.txt")).toBe(false);
    await row("photos").click();
    await browser.keys("Enter");
    await browser.waitUntil(async () => (await breadcrumbs()).at(-1) === "photos/", {
      timeoutMsg: "Enter did not open photos",
    });
    await waitForListing();
    expect(await rowNames()).toEqual(["cat.jpg"]);
    await goToBreadcrumb("lab/");
  });

  it("Open opens the selected folder", async () => {
    await rowCheckbox("docs").click();
    await actionButton("open").click();
    await browser.waitUntil(async () => (await breadcrumbs()).at(-1) === "docs/", {
      timeoutMsg: "Open did not open docs",
    });
    await waitForListing();
    await goToBreadcrumb("lab/");
  });
});
