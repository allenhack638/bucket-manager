import fs from "node:fs";
import path from "node:path";
import { browser, $, $$, expect } from "@wdio/globals";
import { ACCESS_KEY, ACCOUNT, PROFILE, endpoint, serverOutage } from "../lab.js";
import {
  answerConfirm,
  bucketRow,
  ensureLabAccount,
  errorBanner,
  fillAccountForm,
  openBucket,
  openFolder,
  rowNames,
  shot,
  waitForListing,
} from "../helpers.js";

const WRONG = "Wrong Secret";
const SIGNATURE_ERROR =
  "SignatureDoesNotMatch (HTTP 403): The request signature we calculated does not match the signature you provided. Check your key and signing method.";

async function waitForBanner(timeout = 60000) {
  await browser.waitUntil(async () => (await errorBanner()) !== "", {
    timeout,
    timeoutMsg: "no error banner appeared",
  });
  return errorBanner();
}

describe("Error paths", () => {
  before(async () => {
    await ensureLabAccount();
  });

  it("shows S3's own message for a denied folder", async () => {
    await openBucket("alpha");
    await $("//div[contains(@class,'file-row')][.//span[@class='row-name' and normalize-space(.)='deniedfolder']]")
      .$(".size-cell")
      .doubleClick();
    expect(await waitForBanner()).toBe("AccessDenied (HTTP 403): Access Denied");
    await expect($(".browser-status > span:first-child")).toHaveText("Error");
    await shot("denied-folder");
    await $(".error-banner button").click();
    await openBucket("lab");
  });

  it("an account with the wrong secret shows a readable signature error", async () => {
    await $("select.account-select").selectByAttribute("value", "__add__");
    await $(".account-sheet").waitForDisplayed();
    await fillAccountForm({ name: WRONG, accessKey: ACCESS_KEY, secret: "not-the-secret", endpointUrl: endpoint() });
    await $(".account-sheet button[type=submit]").click();
    await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });
    expect(await $("select.account-select").$("option:checked").getText()).toBe(WRONG);
    expect(await waitForBanner()).toBe(SIGNATURE_ERROR);
    await expect($(".sidebar-empty-state strong")).toHaveText("No buckets");
    await shot("wrong-secret-banner");
  });

  it("Test connection reports the same error inside the account sheet", async () => {
    await $(".error-banner button").click();
    await $("select.account-select").selectByAttribute("value", "__edit__");
    await expect($(".account-sheet h2")).toHaveText("Edit Account");
    await $("button=Test connection").click();
    await expect($(".sheet-error")).toHaveText(SIGNATURE_ERROR, { wait: 30000 });
    await shot("wrong-secret-test-connection");
  });

  it("fixing the secret makes the account work", async () => {
    await $("#secret-key").setValue("lab-secret-0123");
    await $("button=Test connection").click();
    await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });
    // Saving reloads the account; refresh to list with the new secret.
    await $('button[aria-label="Refresh buckets list"]').click();
    await bucketRow("lab").waitForExist({ timeout: 30000 });
  });

  it("removes the extra account after confirmation, deleting its saved data", async () => {
    await $("select.account-select").selectByAttribute("value", "__edit__");
    await expect($("#display-name")).toHaveValue(WRONG);
    const message = await answerConfirm(() => $("button=Remove account").click());
    expect(message).toContain(`Remove the account "${WRONG}" from Bucket Manager?`);
    await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });
    const names = [];
    for (const option of await $$("select.account-select option")) names.push(await option.getText());
    expect(names).not.toContain(WRONG);
    expect(names).toContain(ACCOUNT);
    const accounts = JSON.parse(fs.readFileSync(path.join(PROFILE, "config", "BucketManager", "accounts.json"), "utf8"));
    expect(accounts.map((account) => account.name)).toEqual([ACCOUNT]);
  });

  it("reports a stopped server readably and recovers when it is back", async () => {
    await $("select.account-select").selectByVisibleText(ACCOUNT);
    await openBucket("lab-browse");
    await openFolder("docs");
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);

    await serverOutage(25);
    await browser.pause(1500);
    await $('button[aria-label="Refresh"]').click();
    const message = await waitForBanner(60000);
    await shot("server-stopped");
    // A sentence about the connection, not "[object Object]" or a bare "dispatch failure".
    expect(message).toMatch(/connect|refused|dispatch|io error|timed out/i);
    expect(message).not.toMatch(/\[object Object\]/);
    expect(message.length).toBeGreaterThan(20);
    await expect($(".browser-status > span:first-child")).toHaveText("Error");

    // When the server is back, Refresh lists the folder again and clears the error.
    await browser.waitUntil(
      async () => {
        await $('button[aria-label="Refresh"]').click();
        await waitForListing();
        return (await errorBanner()) === "";
      },
      { timeout: 90000, interval: 3000, timeoutMsg: "the app did not recover after the server came back" },
    );
    expect(await rowNames()).toEqual(["deep", "guide.txt"]);
    await shot("server-recovered");
  });
});
