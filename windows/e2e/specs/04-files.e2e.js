import fs from "node:fs";
import path from "node:path";
import { browser, $, expect } from "@wdio/globals";
import { DOWNLOADS, WORK, ensureDir, serverObjects } from "../lab.js";
import {
  actionButton,
  answerConfirm,
  answerDialog,
  breadcrumbs,
  bucketRow,
  countLabel,
  ensureLabAccount,
  errorBanner,
  goToBreadcrumb,
  openBucket,
  openFolder,
  queueUploadDialog,
  requestCounts,
  row,
  rowCheckbox,
  rowNames,
  shot,
  waitForListing,
  waitForNoRow,
  waitForRow,
  waitForTransfer,
} from "../helpers.js";

const UPLOAD_A = "upload-alpha.txt";
const UPLOAD_B = "upload-beta.csv";
const CONTENT_A = "uploaded from the Windows UI lab\n";
const CONTENT_B = "a,b\n1,2\n";

describe("Files: upload, download, folders, delete, buckets", () => {
  before(async () => {
    await ensureLabAccount();
    await openBucket("lab");
    ensureDir(WORK);
    fs.writeFileSync(path.join(WORK, UPLOAD_A), CONTENT_A);
    fs.writeFileSync(path.join(WORK, UPLOAD_B), CONTENT_B);
  });

  it("uploads two files into the current folder", async () => {
    await openFolder("docs");
    queueUploadDialog([path.join(WORK, UPLOAD_A), path.join(WORK, UPLOAD_B)]);
    await actionButton("upload").click();
    await waitForTransfer(`Upload ${UPLOAD_A}`);
    await waitForTransfer(`Upload ${UPLOAD_B}`);
    // A finished upload into the open folder refreshes the listing.
    await waitForRow(UPLOAD_A);
    await waitForRow(UPLOAD_B);
    await expect(row(UPLOAD_B).$(".type-cell")).toHaveText("CSV File");
    const objects = await serverObjects();
    expect(objects[`lab/docs/${UPLOAD_A}`]).toBe(Buffer.byteLength(CONTENT_A));
    expect(objects[`lab/docs/${UPLOAD_B}`]).toBe(Buffer.byteLength(CONTENT_B));
    expect(await $(".tab.selected").getText()).toContain("Tasks");
    await shot("uploaded");
  });

  it("a cancelled Upload dialog uploads nothing", async () => {
    const before = await serverObjects();
    const requests = await requestCounts();
    await actionButton("upload").click();
    await browser.pause(1000);
    expect(await serverObjects()).toEqual(before);
    expect(await requestCounts()).toEqual(requests);
    expect(await errorBanner()).toBe("");
  });

  it("downloads the selected file with the Download button", async () => {
    const target = path.join(DOWNLOADS, UPLOAD_A);
    fs.rmSync(target, { force: true });
    await rowCheckbox(UPLOAD_A).click();
    await actionButton("download").click();
    await waitForTransfer(`Download ${UPLOAD_A}`);
    expect(fs.readFileSync(target, "utf8")).toBe(CONTENT_A);
    await shot("downloaded");
  });

  it("creates a folder and opens it", async () => {
    await rowCheckbox(UPLOAD_A).click(); // clear the selection
    const message = await answerDialog(() => actionButton("folder").click(), { input: "reports" });
    expect(message).toContain("New Folder");
    await waitForRow("reports");
    await expect(row("reports").$(".type-cell")).toHaveText("Folder");
    expect((await serverObjects())["lab/docs/reports/"]).toBe(0);
    await openFolder("reports");
    await expect($(".table-message")).toHaveText("This folder is empty.");
    await shot("new-folder-empty");
    await goToBreadcrumb("docs/");
  });

  it("cancelling the New Folder prompt creates nothing", async () => {
    const before = await serverObjects();
    const requests = await requestCounts();
    await answerDialog(() => actionButton("folder").click(), { accept: false });
    await browser.pause(500);
    expect(await serverObjects()).toEqual(before);
    expect(await requestCounts()).toEqual(requests);
  });

  it("asks before deleting, and dismissing keeps the file", async () => {
    await rowCheckbox(UPLOAD_B).click();
    const requests = await requestCounts();
    const message = await answerConfirm(() => actionButton("delete").click(), { accept: false });
    expect(message).toBe("Delete 1 item? This cannot be undone.");
    await browser.pause(500);
    // No DeleteObject (or any other request) reached the server.
    expect(await requestCounts()).toEqual(requests);
    expect(await rowNames()).toContain(UPLOAD_B);
    expect((await serverObjects())[`lab/docs/${UPLOAD_B}`]).toBeDefined();
  });

  it("deletes the selected file after confirmation", async () => {
    const message = await answerConfirm(() => actionButton("delete").click());
    expect(message).toBe("Delete 1 item? This cannot be undone.");
    await waitForNoRow(UPLOAD_B);
    expect((await serverObjects())[`lab/docs/${UPLOAD_B}`]).toBeUndefined();
    expect(await countLabel()).not.toContain("selected");
    await shot("deleted-file");
  });

  it("deletes a folder with everything in it", async () => {
    await rowCheckbox("reports").click();
    await rowCheckbox(UPLOAD_A).click();
    const message = await answerConfirm(() => actionButton("delete").click());
    expect(message).toBe("Delete 2 items? This cannot be undone.");
    await waitForNoRow("reports");
    await waitForNoRow(UPLOAD_A);
    const keys = Object.keys(await serverObjects());
    expect(keys.filter((key) => key.startsWith("lab/docs/reports/"))).toEqual([]);
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    await goToBreadcrumb("lab/");
  });

  it("creates a bucket, which opens empty", async () => {
    await answerDialog(() => $("button.sidebar-action.with-label").click(), { input: "e2e-new-bucket" });
    await bucketRow("e2e-new-bucket").waitForExist({ timeout: 20000 });
    await browser.waitUntil(async () => (await breadcrumbs()).includes("e2e-new-bucket/"), {
      timeoutMsg: "the new bucket did not open",
    });
    await waitForListing();
    await expect($(".table-message")).toHaveText("This folder is empty.");
    await shot("new-bucket");
  });

  it("refuses to delete a bucket when the typed name does not match", async () => {
    const message = await answerDialog(() => $('button[aria-label="Delete bucket"]').click(), { input: "nope" });
    expect(message).toContain('Delete the bucket "e2e-new-bucket"?');
    expect(await errorBanner()).toBe("The bucket name did not match; nothing was deleted.");
    await expect(bucketRow("e2e-new-bucket")).toExist();
    await $(".error-banner button").click();
  });

  it("deletes the bucket after its name is typed", async () => {
    await answerDialog(() => $('button[aria-label="Delete bucket"]').click(), { input: "e2e-new-bucket" });
    await bucketRow("e2e-new-bucket").waitForExist({ reverse: true, timeout: 20000 });
    expect(await errorBanner()).toBe("");
    await openBucket("lab");
  });

  it("will not delete a bucket that still has objects", async () => {
    await answerDialog(() => $('button[aria-label="Delete bucket"]').click(), { input: "lab" });
    await browser.waitUntil(async () => (await errorBanner()) !== "", { timeoutMsg: "no error for a non-empty bucket" });
    expect(await errorBanner()).toContain("BucketNotEmpty");
    await expect(bucketRow("lab")).toExist();
    await shot("bucket-not-empty");
    await $(".error-banner button").click();
  });

  it("has a Rename button that is not wired up yet", async () => {
    // The pencil in the path bar has no action in this build; it must at
    // least do nothing harmful.
    const before = await serverObjects();
    await rowCheckbox("notes.txt").click();
    const requests = await requestCounts();
    await $('button[aria-label="Rename selected object"]').click();
    await browser.pause(500);
    expect(await serverObjects()).toEqual(before);
    expect(await requestCounts()).toEqual(requests);
    expect(await rowNames()).toContain("notes.txt");
    await rowCheckbox("notes.txt").click();
  });
});
