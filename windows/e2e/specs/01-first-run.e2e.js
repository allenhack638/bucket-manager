import fs from "node:fs";
import path from "node:path";
import { browser, $, $$, expect } from "@wdio/globals";
import { ACCESS_KEY, ACCOUNT, PROFILE, SECRET, endpoint } from "../lab.js";
import { appReady, bucketRow, breadcrumbs, fillAccountForm, rowNames, shot, waitForListing } from "../helpers.js";

describe("First run", () => {
  it("starts with the empty state and no accounts", async () => {
    await appReady();
    await shot("first-run-empty");
    await expect($(".browser-empty h2")).toHaveText("No storage accounts yet");
    await expect($(".sidebar-empty-state strong")).toHaveText("No storage accounts yet");
    // Only the "Add account…" entry: no accounts leaked in from a real profile.
    const options = await $$("select.account-select option");
    expect(options.length).toBe(1);
    await expect(options[0]).toHaveText("Add account…");
  });

  it("validates the Add Account form", async () => {
    await $(".browser-empty button").click();
    await expect($(".account-sheet h2")).toHaveText("Add New Account");
    // Test connection needs a saved account.
    await expect($("button=Test connection")).toBeDisabled();
    await $("#display-name").setValue("Incomplete");
    await $(".account-sheet button[type=submit]").click();
    await expect($(".sheet-error")).toHaveText("Display name, access key ID, and region are required.");
    await $("#access-key").setValue(ACCESS_KEY);
    await $(".account-sheet button[type=submit]").click();
    await expect($(".sheet-error")).toHaveText("Secret access key is required for a new account.");
    await shot("add-account-validation");
    await $(".account-sheet").$("button=Cancel").click();
    await $(".account-sheet").waitForExist({ reverse: true });
  });

  it("refuses a plain-HTTP remote endpoint", async () => {
    await $(".browser-empty button").click();
    await fillAccountForm({
      name: "Remote HTTP",
      accessKey: ACCESS_KEY,
      secret: SECRET,
      endpointUrl: "http://s3.example.com",
    });
    await $(".account-sheet button[type=submit]").click();
    await expect($(".sheet-error")).toHaveText("The endpoint must use HTTPS, except for localhost.");
    await browser.keys("Escape");
    await $(".account-sheet").waitForExist({ reverse: true });
  });

  it("adds an account for the fake server and lists its buckets", async () => {
    await $(".browser-empty button").click();
    await fillAccountForm({ name: ACCOUNT, accessKey: ACCESS_KEY, secret: SECRET, endpointUrl: endpoint() });
    await shot("add-account-filled");
    await $(".account-sheet button[type=submit]").click();
    await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });

    expect(await $("select.account-select").getValue()).toMatch(/^[0-9a-f-]{36}$/);
    const selected = await $("select.account-select").$("option:checked").getText();
    expect(selected).toBe(ACCOUNT);
    for (const name of ["alpha", "beta", "lab", "lab-archive"]) {
      await bucketRow(name).waitForExist({ timeout: 30000 });
    }
    // The first bucket opens automatically.
    await expect(bucketRow("alpha")).toHaveElementClass("selected");
    expect(await breadcrumbs()).toEqual(["/", "alpha/"]);
    await waitForListing();
    expect(await rowNames()).toContain("readme.txt");
    await shot("account-added-buckets");
  });

  it("keeps account metadata in the test profile and never the secret", async () => {
    const file = path.join(PROFILE, "config", "BucketManager", "accounts.json");
    const accounts = JSON.parse(fs.readFileSync(file, "utf8"));
    expect(accounts).toHaveLength(1);
    expect(accounts[0]).toMatchObject({
      name: ACCOUNT,
      accessKeyId: ACCESS_KEY,
      endpoint: endpoint(),
      pathStyle: true,
      region: "us-east-1",
    });
    expect(fs.readFileSync(file, "utf8")).not.toContain(SECRET);
  });

  it("edits the account and tests the connection", async () => {
    await $("select.account-select").selectByAttribute("value", "__edit__");
    await expect($(".account-sheet h2")).toHaveText("Edit Account");
    await expect($("#display-name")).toHaveValue(ACCOUNT);
    await expect($("#secret-key")).toHaveValue("");
    // Test connection saves first, then closes the sheet when it connects.
    await $("button=Test connection").click();
    await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });
    expect(await $(".error-banner").isExisting()).toBe(false);
  });
});
