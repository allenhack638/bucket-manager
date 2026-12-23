import fs from "node:fs";
import path from "node:path";
import { browser, $, $$, expect } from "@wdio/globals";
import { ACCESS_KEY, ACCOUNT, PROFILE, SCREENSHOTS, SECRET, endpoint, serverStats } from "./lab.js";

let shotCounter = 0;

/** A numbered screenshot of the current window, for the run's artifacts. */
export async function shot(name) {
  shotCounter += 1;
  const spec = path.basename(browser.config?.specs?.[0] ?? "spec").replace(/\W+/g, "-");
  const file = `${process.env.WDIO_WORKER_ID ?? "0"}-${String(shotCounter).padStart(2, "0")}-${name}.png`;
  try {
    await browser.saveScreenshot(path.join(SCREENSHOTS, file.replace(/[^\w.-]+/g, "_")));
  } catch (error) {
    console.warn(`screenshot ${name} (${spec}) failed: ${error.message}`);
  }
}

/** Waits for the app's first render (the accounts load). */
export async function appReady() {
  await browser.waitUntil(async () => (await $(".app-shell").isExisting()), {
    timeout: 60000,
    timeoutMsg: "the main window never rendered .app-shell",
  });
}

export const text = async (selector) => (await $(selector)).getText();

export async function rowNames() {
  const names = await $$(".file-row .row-name");
  const result = [];
  for (const name of names) result.push(await name.getText());
  return result;
}

export function row(name) {
  return $(`//div[contains(concat(' ', normalize-space(@class), ' '), ' file-row ')][.//span[@class='row-name' and normalize-space(.)='${name}']]`);
}

export function rowCheckbox(name) {
  return $(`input[aria-label="Select ${name}"]`);
}

export async function waitForRow(name, timeout = 20000) {
  await row(name).waitForExist({ timeout, timeoutMsg: `row "${name}" never appeared; rows: ${await rowNames()}` });
}

export async function waitForNoRow(name, timeout = 20000) {
  await browser.waitUntil(async () => !(await row(name).isExisting()), {
    timeout,
    timeoutMsg: `row "${name}" is still listed`,
  });
}

export async function isSelected(name) {
  const classes = (await row(name).getAttribute("class")) ?? "";
  return classes.split(/\s+/).includes("selected");
}

export async function breadcrumbs() {
  const buttons = await $$(".breadcrumbs button");
  const result = [];
  for (const button of buttons) result.push(await button.getText());
  return result;
}

export async function countLabel() {
  return (await $(".count-label").getText()).trim();
}

/** Waits until the listing shows exactly these rows, in this order. */
export async function expectRows(names) {
  let last = [];
  await browser
    .waitUntil(
      async () => {
        last = await rowNames();
        return JSON.stringify(last) === JSON.stringify(names);
      },
      { timeoutMsg: "rows did not match" },
    )
    .catch(() => {
      throw new Error(`expected rows ${JSON.stringify(names)}, saw ${JSON.stringify(last)}`);
    });
}

export function actionButton(kind) {
  return $(`.action-bar .action-button.${kind}`);
}

export function bucketRow(name) {
  return $(`//button[contains(@class,'bucket-row')][.//span[normalize-space(.)='${name}']]`);
}

export async function openBucket(name) {
  const bucket = bucketRow(name);
  await bucket.waitForExist({ timeout: 30000 });
  await bucket.click();
  await browser.waitUntil(async () => (await breadcrumbs()).includes(`${name}/`), {
    timeoutMsg: `bucket ${name} did not open`,
  });
  await waitForListing();
}

/** Waits until the listing is idle (status "Ready" or "Error"). */
export async function waitForListing() {
  await browser.waitUntil(
    async () => {
      const status = await $(".browser-status > span:first-child");
      if (!(await status.isExisting())) return false;
      const value = await status.getText();
      return value === "Ready" || value === "Error";
    },
    { timeout: 30000, timeoutMsg: "the listing never finished loading" },
  );
}

/** Opens a folder of the current listing by double-clicking its row. */
export async function openFolder(name) {
  await waitForRow(name);
  await row(name).$(".size-cell").doubleClick();
  await browser.waitUntil(async () => (await breadcrumbs()).at(-1) === `${name}/`, {
    timeoutMsg: `double-click did not open folder ${name}; breadcrumbs ${await breadcrumbs()}`,
  });
  await waitForListing();
}

export async function goToBreadcrumb(label) {
  const button = $(`//div[@class='breadcrumbs']/button[normalize-space(.)='${label}']`);
  await button.click();
  await browser.waitUntil(async () => (await breadcrumbs()).at(-1) === label, {
    timeoutMsg: `breadcrumb ${label} did not navigate`,
  });
  await waitForListing();
}

/**
 * Answers the window.prompt that `trigger` opens (New Folder, New bucket,
 * Delete bucket) and returns its message. Prompts are real WebView2 script
 * dialogs, driven through WebDriver's alert commands.
 */
export async function answerDialog(trigger, { accept = true, input } = {}) {
  await trigger();
  await browser.waitUntil(
    async () => {
      try {
        await browser.getAlertText();
        return true;
      } catch {
        return false;
      }
    },
    { timeout: 10000, timeoutMsg: "no confirm/prompt dialog opened" },
  );
  const message = await browser.getAlertText();
  if (input !== undefined) await browser.sendAlertText(input);
  if (accept) await browser.acceptAlert();
  else await browser.dismissAlert();
  return message;
}

/** Transfer rows in the Tasks tab as { name, status }. */
export async function transfers() {
  const rows = await $$(".transfer-row");
  const result = [];
  for (const item of rows) {
    const name = (await item.$(".transfer-name").getText()).split("\n")[0].trim();
    const status = (await item.$(".transfer-status").getText()).trim();
    result.push({ name, status });
  }
  return result;
}

export async function waitForTransfer(name, status = "completed", timeout = 30000) {
  await browser.waitUntil(
    async () => (await transfers()).some((task) => task.name === name && task.status === status),
    { timeout, timeoutMsg: `no ${status} transfer "${name}"; tasks: ${JSON.stringify(await transfers())}` },
  );
}

export async function errorBanner() {
  const banner = $(".error-banner span");
  return (await banner.isExisting()) ? (await banner.getText()).trim() : "";
}

/** Queues `paths` for the app's next Upload dialog (test-mode seam). */
export function queueUploadDialog(paths) {
  const directory = path.join(PROFILE, "dialog");
  fs.mkdirSync(directory, { recursive: true });
  fs.writeFileSync(path.join(directory, "open.txt"), paths.join("\n"));
}

/** Calls a Tauri command from the page, like the app's own api.ts does. */
export async function invoke(command, args = {}) {
  return browser.execute(
    (name, payload) =>
      window.__TAURI_INTERNALS__
        .invoke(name, payload)
        .then((value) => ({ value }), (error) => ({ error: String(error) })),
    command,
    args,
  );
}

/**
 * Answers the OK/Cancel question that `trigger` asks and returns its text.
 * The app asks through a native dialog, which WebDriver cannot reach; in test
 * mode it takes the answer from the profile instead (test_dialog_confirm).
 */
export async function answerConfirm(trigger, { accept = true } = {}) {
  const directory = path.join(PROFILE, "dialog");
  fs.mkdirSync(directory, { recursive: true });
  const log = path.join(directory, "confirm-log.txt");
  const asked = () => (fs.existsSync(log) ? fs.readFileSync(log, "utf8").split(/\r?\n/).filter(Boolean) : []);
  const before = asked().length;
  fs.writeFileSync(path.join(directory, "confirm.txt"), accept ? "ok" : "cancel");
  await trigger();
  try {
    await browser.waitUntil(async () => asked().length > before, { timeoutMsg: "no confirmation was asked" });
  } finally {
    // The app consumes the answer; make sure an unused one cannot leak on.
    fs.rmSync(path.join(directory, "confirm.txt"), { force: true });
  }
  return asked()[before].replaceAll("\\n", "\n");
}

export async function fillAccountForm({ name, accessKey, secret, endpointUrl, pathStyle = true }) {
  await $("#display-name").setValue(name);
  await $("#access-key").setValue(accessKey);
  await $("#secret-key").setValue(secret);
  await $("#region").setValue("us-east-1");
  await $("#endpoint").setValue(endpointUrl);
  const pathStyleBox = $("//label[contains(., 'Use path-style addressing')]/input");
  if ((await pathStyleBox.isSelected()) !== pathStyle) await pathStyleBox.click();
}

/** Adds the lab account through the UI unless an earlier spec already did. */
export async function ensureLabAccount() {
  await appReady();
  const select = $("select.account-select");
  const options = await select.$$("option");
  for (const option of options) {
    if ((await option.getText()) === ACCOUNT) {
      if ((await select.getValue()) !== (await option.getValue())) {
        await select.selectByVisibleText(ACCOUNT);
      }
      await bucketRow("lab").waitForExist({ timeout: 30000 });
      return;
    }
  }
  await select.selectByAttribute("value", "__add__");
  await $(".account-sheet").waitForDisplayed();
  await fillAccountForm({ name: ACCOUNT, accessKey: ACCESS_KEY, secret: SECRET, endpointUrl: endpoint() });
  await $(".account-sheet button[type=submit]").click();
  await $(".account-sheet").waitForExist({ reverse: true, timeout: 20000 });
  await bucketRow("lab").waitForExist({ timeout: 30000 });
}

export { expect };

/** fake_s3 counters for every request that lists, reads, writes or deletes. */
export async function requestCounts() {
  const stats = await serverStats();
  const kinds = ["list", "getObject", "put", "delete", "createMultipart", "uploadPart"];
  return Object.fromEntries(kinds.map((kind) => [kind, stats[kind] ?? 0]));
}
