import { browser, $, expect } from "@wdio/globals";
import {
  breadcrumbs,
  bucketRow,
  ensureLabAccount,
  goToBreadcrumb,
  openBucket,
  openFolder,
  row,
  rowNames,
  shot,
  waitForListing,
} from "../helpers.js";

describe("Browse", () => {
  before(async () => {
    await ensureLabAccount();
  });

  it("opens a bucket and lists folders first, then files", async () => {
    await openBucket("lab-browse");
    await expect(bucketRow("lab-browse")).toHaveElementClass("selected");
    expect(await breadcrumbs()).toEqual(["/", "lab-browse/"]);
    expect(await rowNames()).toEqual(["docs", "photos", "notes.txt", "readme.txt"]);
    await expect(row("docs").$(".type-cell")).toHaveText("Folder");
    await expect(row("readme.txt").$(".type-cell")).toHaveText("Text File");
    await expect(row("readme.txt").$(".size-cell")).toHaveText("10 bytes");
    await expect($(".count-label")).toHaveText("4 items (20 bytes)");
    await shot("lab-root");
  });

  it("opens nested folders and walks back with the breadcrumbs", async () => {
    await openFolder("docs");
    expect(await breadcrumbs()).toEqual(["/", "lab-browse/", "docs/"]);
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    await openFolder("deep");
    expect(await breadcrumbs()).toEqual(["/", "lab-browse/", "docs/", "deep/"]);
    expect(await rowNames()).toEqual(["inner.txt"]);
    await shot("nested-folder");

    await goToBreadcrumb("docs/");
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    await goToBreadcrumb("lab-browse/");
    expect(await rowNames()).toEqual(["docs", "photos", "notes.txt", "readme.txt"]);
  });

  it("goes back to the bucket root from the / crumb", async () => {
    await openFolder("photos");
    expect(await rowNames()).toEqual(["cat.jpg"]);
    await $("//div[@class='breadcrumbs']/button[normalize-space(.)='/']").click();
    await browser.waitUntil(async () => (await breadcrumbs()).length === 2);
    await waitForListing();
    expect(await rowNames()).toEqual(["docs", "photos", "notes.txt", "readme.txt"]);
  });

  it("switches buckets from the sidebar, starting at the new bucket's root", async () => {
    await openFolder("docs");
    await openBucket("alpha");
    expect(await breadcrumbs()).toEqual(["/", "alpha/"]);
    expect(await rowNames()).toContain("photos");
    await openBucket("lab-browse");
    expect(await breadcrumbs()).toEqual(["/", "lab-browse/"]);
  });

  it("refreshes with F5 without reloading the app", async () => {
    await browser.execute(() => {
      window.__labMarker = "still here";
    });
    await $(".file-scroll").click();
    await browser.keys("F5");
    await waitForListing();
    expect(await browser.execute(() => window.__labMarker)).toBe("still here");
    expect(await rowNames()).toEqual(["docs", "photos", "notes.txt", "readme.txt"]);
  });

  it("shows an empty folder", async () => {
    await openBucket("alpha");
    await openFolder("emptyfolder");
    await expect($(".table-message")).toHaveText("This folder is empty.");
    await goToBreadcrumb("alpha/");
    await openBucket("lab-browse");
  });
});
