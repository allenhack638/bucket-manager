import { browser, $, $$, expect } from "@wdio/globals";
import {
  actionButton,
  answerConfirm,
  answerDialog,
  ensureLabAccount,
  invoke,
  openBucket,
  shot,
  waitForRow,
} from "../helpers.js";

async function logRows() {
  const rows = await $$(".logs-table tbody tr");
  const result = [];
  for (const item of rows) result.push(await item.getText());
  return result;
}

describe("Logs & Statistics window", () => {
  let mainHandle;

  before(async () => {
    await ensureLabAccount();
    await openBucket("lab");
    await answerDialog(() => actionButton("folder").click(), { input: "logs-proof" });
    await waitForRow("logs-proof");
    mainHandle = await browser.getWindowHandle();
  });

  it("opens through the Window > Logs & Statistics menu command", async () => {
    const result = await invoke("test_menu_action", { id: "window:logs" });
    expect(result.error).toBeUndefined();
  });

  it("opens as a second window", async () => {
    await browser.waitUntil(async () => (await browser.getWindowHandles()).length === 2, {
      timeout: 30000,
      timeoutMsg: "the Logs window did not open",
    });
    const handles = await browser.getWindowHandles();
    await browser.switchToWindow(handles.find((handle) => handle !== mainHandle));
    await $(".logs-shell").waitForExist({ timeout: 30000 });
    expect(await browser.getTitle()).toBe("Logs & Statistics");
    await expect($('.segmented button[aria-selected="true"]')).toHaveText("Logs");
  });

  it("lists the actions taken in the main window", async () => {
    // Newest first: the rows above this launch's "Startup" are this session's.
    const thisSession = (lines) => lines.slice(0, lines.findIndex((line) => line.includes("Startup")));
    await browser.waitUntil(
      async () => thisSession(await logRows()).some((line) => line.includes("PutObject") && line.includes("lab")),
      { timeout: 30000, timeoutMsg: "the new folder (PutObject in lab) never showed up in the logs" },
    );
    const lines = await logRows();
    // Object keys are left out of the log unless Settings turns them on.
    expect(lines.some((line) => line.includes("logs-proof"))).toBe(false);
    const has = (operation) => lines.some((line) => line.includes(operation));
    // From this session and the earlier specs (the log is kept on disk).
    for (const operation of ["PutObject", "ListObjectsV2", "ListBuckets", "SaveAccount", "DeleteObject", "CopyObject", "MoveObject", "GetObject"]) {
      expect({ operation, found: has(operation) }).toEqual({ operation, found: true });
    }
    await shot("logs-window");
  });

  it("searches the log", async () => {
    await $(".logs-search").setValue("MoveObject");
    await browser.waitUntil(async () => {
      const lines = await logRows();
      return lines.length > 0 && lines.every((line) => line.includes("MoveObject"));
    }, { timeoutMsg: "search did not narrow the log" });
    await $(".logs-search").setValue("");
  });

  it("shows request statistics", async () => {
    await $(".segmented").$("button=Statistics").click();
    await browser.waitUntil(async () => (await $$(".stats-table tbody tr")).length > 0, {
      timeoutMsg: "no statistics rows",
    });
    const text = await $(".stats-table").getText();
    expect(text).toContain("ListObjectsV2");
    expect(text).toContain("lab");
    await shot("statistics");
  });

  it("keeps statistics when Clear Statistics is cancelled, and clears them on OK", async () => {
    const clear = () => $("button=Clear Statistics").click();
    const message = await answerConfirm(clear, { accept: false });
    expect(message).toBe("Clear request statistics? Audit records are retained.");
    await browser.pause(1000);
    expect((await $$(".stats-table tbody tr td.logs-empty")).length).toBe(0);
    await answerConfirm(clear);
    await browser.waitUntil(async () => (await $$(".stats-table tbody tr td.logs-empty")).length === 1, {
      timeoutMsg: "statistics were not cleared",
    });
    await shot("statistics-cleared");
  });

  after(async () => {
    if (mainHandle) await browser.switchToWindow(mainHandle).catch(() => undefined);
  });
});
