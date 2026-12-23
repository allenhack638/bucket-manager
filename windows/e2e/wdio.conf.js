// WebdriverIO drives the built app through tauri-driver, which forwards to
// Microsoft Edge WebDriver (msedgedriver) for the app's WebView2.
// https://v2.tauri.app/develop/tests/webdriver/
//
// Environment:
//   BM_APP        app binary (default: the release build from `tauri build --no-bundle`)
//   TAURI_DRIVER  tauri-driver binary (default: ~/.cargo/bin/tauri-driver)
//   MSEDGEDRIVER  msedgedriver.exe matching the WebView2 runtime (default: from PATH)
//   PYTHON        interpreter for scripts/fake_s3.py
//
// msedgedriver hands the app its WebView2 settings in environment variables,
// which the runtime ignores when the app passes its own options; in test mode
// the app applies them itself (src-tauri/src/test_mode.rs).
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { ARTIFACTS, E2E_DIR, PROFILE, SCREENSHOTS, WORK, ACCESS_KEY, SECRET, ensureDir, seed } from "./lab.js";

const windows = process.platform === "win32";
const exe = windows ? ".exe" : "";
const APP =
  process.env.BM_APP ??
  path.resolve(E2E_DIR, "..", "src-tauri", "target", "release", `bucket-manager-windows${exe}`);
const TAURI_DRIVER = process.env.TAURI_DRIVER ?? path.join(os.homedir(), ".cargo", "bin", `tauri-driver${exe}`);
const FAKE_S3 = path.resolve(E2E_DIR, "..", "..", "scripts", "fake_s3.py");

let fakeServer;
let tauriDriver;
let driverExpectedExit = false;

const PID_FILE = path.join(PROFILE, "app.pid");
// Keyring entries the app makes in test mode carry this in their target name.
const CREDENTIAL_MARK = `.e2e-test.${path.basename(PROFILE)}`;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** PIDs of every running copy of the app's executable. */
function runningPids() {
  if (!windows) return [];
  const { stdout } = spawnSync("tasklist", ["/FI", `IMAGENAME eq ${path.basename(APP)}`, "/FO", "CSV", "/NH"], {
    encoding: "utf8",
  });
  return (stdout ?? "")
    .split(/\r?\n/)
    .map((line) => line.split('","')[1])
    .filter(Boolean)
    .map(Number);
}

/**
 * Stops the instance this lab started (its PID is in the test profile) and
 * waits for it to go. Never touches any other copy of the app.
 */
async function stopTestApp() {
  if (!fs.existsSync(PID_FILE)) return;
  const pid = Number(fs.readFileSync(PID_FILE, "utf8").trim());
  fs.rmSync(PID_FILE, { force: true });
  if (!pid || !runningPids().includes(pid)) return;
  spawnSync("taskkill", ["/F", "/T", "/PID", String(pid)], { stdio: "ignore" });
  for (let i = 0; i < 40 && runningPids().includes(pid); i += 1) await sleep(250);
}

/**
 * The app allows one instance, so a copy the user already has open would
 * take over the lab's launch. Refuse rather than close it.
 */
async function refuseOtherInstances() {
  let others = runningPids();
  for (let i = 0; i < 40 && others.length; i += 1) {
    await sleep(250); // an instance the lab just stopped may still be exiting
    others = runningPids();
  }
  if (others.length) {
    throw new Error(
      `Bucket Manager is already running (PID ${others.join(", ")}). Quit it before running the UI lab: ` +
        "the app allows only one instance, so the lab's copy would hand over to it. The lab never closes an app it did not start.",
    );
  }
}

/** Removes the lab's own entries from Windows Credential Manager. */
function removeLabCredentials(when) {
  if (!windows) return;
  const labTargets = () =>
    [...(spawnSync("cmdkey", ["/list"], { encoding: "utf8" }).stdout ?? "").matchAll(/Target:\s*(.+)$/gm)]
      .map((match) => match[1].trim())
      .filter((target) => target.includes(CREDENTIAL_MARK));
  const found = labTargets();
  for (const target of found) {
    spawnSync("cmdkey", [`/delete:${target.replace(/^LegacyGeneric:target=/, "")}`], { stdio: "ignore" });
  }
  const left = labTargets();
  fs.appendFileSync(
    path.join(ARTIFACTS, "credentials.log"),
    `${when}: found ${found.length} lab credential(s), ${left.length} left\n${found.join("\n")}\n`,
  );
  if (left.length) console.warn(`Could not remove lab credentials: ${left.join(", ")}`);
}

/** Dialog answers queued for the app must never outlive the test that queued them. */
function clearQueuedDialogs() {
  for (const name of ["confirm.txt", "open.txt"]) {
    fs.rmSync(path.join(PROFILE, "dialog", name), { force: true });
  }
}

async function waitForUrl(url, what, timeoutMs = 30000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(url);
      if (response.ok) return;
    } catch {
      // not listening yet
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(`${what} did not start listening (${url})`);
}

/** msedgedriver behind a wrapper that keeps a verbose log per session. */
function nativeDriver(name) {
  const driver = process.env.MSEDGEDRIVER;
  if (!driver || !windows) return driver;
  const wrapper = path.join(ARTIFACTS, `msedgedriver-${name}.cmd`);
  const log = path.join(ARTIFACTS, `msedgedriver-${name}.log`);
  fs.writeFileSync(wrapper, `@"${driver}" %* --verbose "--log-path=${log}"\r\n`);
  return wrapper;
}

export const config = {
  runner: "local",
  host: "127.0.0.1",
  port: 4444,
  specs: ["./specs/**/*.e2e.js"],
  maxInstances: 1,
  capabilities: [
    {
      maxInstances: 1,
      "tauri:options": { application: APP },
    },
  ],
  logLevel: "warn",
  outputDir: path.join(ARTIFACTS, "wdio-logs"),
  waitforTimeout: 15000,
  connectionRetryTimeout: 120000,
  connectionRetryCount: 1,
  reporters: ["spec"],
  framework: "mocha",
  mochaOpts: { ui: "bdd", timeout: 180000 },

  onPrepare: async () => {
    if (!fs.existsSync(APP)) throw new Error(`App binary not found: ${APP}`);
    ensureDir(ARTIFACTS);
    await stopTestApp(); // left over from an interrupted run
    await refuseOtherInstances();
    removeLabCredentials("before the run");
    fs.rmSync(path.join(ARTIFACTS, "profile"), { recursive: true, force: true });
    for (const directory of [SCREENSHOTS, WORK, path.join(PROFILE, "config", "BucketManager")]) {
      ensureDir(directory);
    }
    // No once-a-day update check (it would open a native dialog mid-test).
    fs.writeFileSync(path.join(PROFILE, "config", "BucketManager", "update-check.txt"), "off");

    const log = fs.openSync(path.join(ARTIFACTS, "fake-s3.log"), "a");
    fakeServer = spawn(process.env.PYTHON ?? (windows ? "python" : "python3"), [FAKE_S3, "0"], {
      env: {
        ...process.env,
        PYTHONUNBUFFERED: "1",
        FAKE_S3_LAB: "1",
        FAKE_S3_CREDENTIALS: `${ACCESS_KEY}:${SECRET}`,
      },
      stdio: ["ignore", "pipe", log],
    });
    fakeServer.stdout.on("data", (chunk) => fs.appendFileSync(path.join(ARTIFACTS, "fake-s3.log"), chunk));
    const port = await new Promise((resolve, reject) => {
      let seen = "";
      const timer = setTimeout(() => reject(new Error(`fake_s3 did not start: ${seen}`)), 20000);
      fakeServer.stdout.on("data", (chunk) => {
        seen += chunk;
        const match = /LISTENING (\d+)/.exec(seen);
        if (match) {
          clearTimeout(timer);
          resolve(match[1]);
        }
      });
      fakeServer.on("exit", (code) => reject(new Error(`fake_s3 exited (${code}): ${seen}`)));
    });
    await seed(`http://127.0.0.1:${port}`);

    // Workers (and the app, through tauri-driver) inherit these.
    process.env.FAKE_S3_PORT = port;
    process.env.BM_TEST_PROFILE = PROFILE;
    process.env.NO_PROXY = "127.0.0.1,localhost";
  },

  // Runs after every spec, whether they passed or not.
  onComplete: async () => {
    fakeServer?.kill();
    await stopTestApp();
    removeLabCredentials("after the run");
  },

  beforeSession: async (_config, _capabilities, specs) => {
    await stopTestApp();
    await refuseOtherInstances();
    const name = path.basename(specs[0] ?? "session").replace(/\W+/g, "-");
    const log = fs.openSync(path.join(ARTIFACTS, `tauri-driver-${name}.log`), "a");
    const native = nativeDriver(name);
    const args = native ? ["--native-driver", native] : [];
    driverExpectedExit = false;
    tauriDriver = spawn(TAURI_DRIVER, args, { stdio: ["ignore", log, log] });
    tauriDriver.on("error", (error) => {
      console.error("tauri-driver error:", error);
      process.exit(1);
    });
    tauriDriver.on("exit", (code) => {
      if (!driverExpectedExit) console.error("tauri-driver exited with code", code);
    });
    await waitForUrl("http://127.0.0.1:4444/status", "tauri-driver");
  },

  afterTest: async (test, _context, { passed }) => {
    clearQueuedDialogs();
    if (passed) return;
    const name = `${test.parent} ${test.title}`.replace(/[^\w-]+/g, "_").slice(0, 120);
    try {
      await browser.saveScreenshot(path.join(SCREENSHOTS, `FAILED-${name}.png`));
    } catch (error) {
      console.error("failure screenshot:", error.message);
    }
  },

  afterSession: async () => {
    driverExpectedExit = true;
    tauriDriver?.kill();
    await stopTestApp();
  },
};

function shutdown() {
  driverExpectedExit = true;
  tauriDriver?.kill();
  fakeServer?.kill();
}
process.on("exit", shutdown);
process.on("SIGINT", () => process.exit(130));
process.on("SIGTERM", () => process.exit(143));
