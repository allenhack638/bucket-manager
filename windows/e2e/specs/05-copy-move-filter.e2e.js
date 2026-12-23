import { browser, $, $$, expect } from "@wdio/globals";
import { SEED, serverObjects } from "../lab.js";
import {
  actionButton,
  countLabel,
  ensureLabAccount,
  goToBreadcrumb,
  openBucket,
  openFolder,
  rowCheckbox,
  rowNames,
  shot,
  waitForNoRow,
  waitForRow,
  waitForTransfer,
} from "../helpers.js";

/** Opens Copy to… / Move to… for the current selection and picks a target. */
async function openTransferSheet(mode, { bucket, prefix = "" }) {
  await actionButton(mode).click();
  const sheet = $(".cross-sheet");
  await sheet.waitForDisplayed();
  await expect(sheet.$("h2")).toHaveText(mode === "move" ? "Move to Account" : "Copy to Account");
  // One account: the destination is the same account.
  const account = await $("#destination-account").$("option:checked").getText();
  expect(account).toContain("(same account)");
  await browser.waitUntil(async () => (await $$("#destination-bucket option")).length > 1, {
    timeoutMsg: "destination buckets never loaded",
  });
  await $("#destination-bucket").selectByAttribute("value", bucket);
  if (prefix) await $("#destination-prefix").setValue(prefix);
  return sheet;
}

async function submitSheet(sheet) {
  await sheet.$("button[type=submit]").click();
}

describe("Copy to, Move to, conflicts and filter", () => {
  before(async () => {
    await ensureLabAccount();
    await openBucket("lab");
  });

  it("copies a file to another bucket", async () => {
    await rowCheckbox("readme.txt").click();
    const sheet = await openTransferSheet("copy", { bucket: "lab-archive" });
    await expect(sheet.$("button[type=submit]")).toHaveText("Copy 1 item");
    await shot("copy-sheet");
    await submitSheet(sheet);
    await sheet.waitForExist({ reverse: true, timeout: 20000 });
    await waitForTransfer("Copy readme.txt");
    expect(await countLabel()).not.toContain("selected");
    const objects = await serverObjects();
    expect(objects["lab-archive/readme.txt"]).toBe(SEED["lab/readme.txt"].length);
    expect(objects["lab/readme.txt"]).toBe(SEED["lab/readme.txt"].length);
  });

  it("refuses to overwrite: a second copy reports the conflict and queues nothing", async () => {
    await rowCheckbox("readme.txt").click();
    const sheet = await openTransferSheet("copy", { bucket: "lab-archive" });
    await submitSheet(sheet);
    await expect(sheet.$(".sheet-error")).toHaveText(
      "Destination already contains 1 object(s); choose an empty prefix.",
    );
    await shot("copy-conflict");
    // The sheet stays open; Esc closes it and keeps the selection.
    await browser.keys("Escape");
    await sheet.waitForExist({ reverse: true });
    expect(await countLabel()).toContain("1 selected");
  });

  it("refuses to copy an object onto itself", async () => {
    const sheet = await openTransferSheet("copy", { bucket: "lab" });
    await submitSheet(sheet);
    await expect(sheet.$(".sheet-error")).toHaveText("The source and destination resolve to the same object.");
    await sheet.$("button=Cancel").click();
    await sheet.waitForExist({ reverse: true });
    await rowCheckbox("readme.txt").click();
  });

  it("copies a folder with its contents under a destination prefix", async () => {
    await rowCheckbox("docs").click();
    const sheet = await openTransferSheet("copy", { bucket: "lab-archive", prefix: "backup" });
    await submitSheet(sheet);
    await sheet.waitForExist({ reverse: true, timeout: 20000 });
    await waitForTransfer("Copy guide.txt");
    await waitForTransfer("Copy inner.txt");
    const objects = await serverObjects();
    expect(objects["lab-archive/backup/docs/guide.txt"]).toBe(SEED["lab/docs/guide.txt"].length);
    expect(objects["lab-archive/backup/docs/deep/inner.txt"]).toBe(SEED["lab/docs/deep/inner.txt"].length);
  });

  it("moves a file: it lands in the destination and leaves the source", async () => {
    await rowCheckbox("notes.txt").click();
    const sheet = await openTransferSheet("move", { bucket: "lab-archive", prefix: "moved/" });
    await expect(sheet.$("button[type=submit]")).toHaveText("Move 1 item");
    await submitSheet(sheet);
    await sheet.waitForExist({ reverse: true, timeout: 20000 });
    await waitForTransfer("Move notes.txt");
    // The listing refreshes itself once the move finishes.
    await waitForNoRow("notes.txt");
    const objects = await serverObjects();
    expect(objects["lab/notes.txt"]).toBeUndefined();
    expect(objects["lab-archive/moved/notes.txt"]).toBe(SEED["lab/notes.txt"].length);
    await shot("moved");
  });

  it("shows the copies in the destination bucket", async () => {
    await openBucket("lab-archive");
    expect(await rowNames()).toEqual(["backup", "moved", "readme.txt"]);
    await openFolder("moved");
    expect(await rowNames()).toEqual(["notes.txt"]);
    await goToBreadcrumb("lab-archive/");
    await openBucket("lab");
  });

  it("filters the listing by name, case-insensitively", async () => {
    await $('button[aria-label="Filter objects"]').click();
    const field = $(".filter-field");
    await field.waitForDisplayed();
    await field.setValue("READ");
    await browser.waitUntil(async () => (await rowNames()).length === 1);
    expect(await rowNames()).toEqual(["readme.txt"]);
    expect(await countLabel()).toBe("1 item (10 bytes)");
    await shot("filtered");
    await field.setValue("zzz");
    await expect($(".table-message")).toHaveText("No matching objects.");
    await field.setValue("o");
    expect(await rowNames()).toEqual(["docs", "photos"]);
  });

  it("closing the filter shows every object again", async () => {
    await $('button[aria-label="Filter objects"]').click();
    await $(".filter-field").waitForExist({ reverse: true });
    await waitForRow("readme.txt");
    expect(await rowNames()).toEqual(["docs", "photos", "readme.txt"]);
  });
});
