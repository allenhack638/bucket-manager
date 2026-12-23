// WebdriverIO drives the built app through tauri-driver, which forwards to
// Microsoft Edge WebDriver (msedgedriver) for the app's WebView2.
// https://v2.tauri.app/develop/tests/webdriver/
//
// Environment:
//   BM_APP        app binary (default: the release build from `tauri build --no-bundle`)
//   TAURI_DRIVER  tauri-driver binary (default: ~/.cargo/bin/tauri-driver)
//   MSEDGEDRIVER  msedgedriver.exe matching the WebView2 runtime (default: from PATH)
//   PYTHON        interpreter for scripts/fake_s3.py
//   E2E_LAUNCH    "driver" (default): tauri-driver has msedgedriver start the app.
//                 "attach": the lab starts the app with a WebView2 DevTools port
//                 and msedgedriver attaches to it (still through tauri-driver).
//                 On current windows-latest images msedgedriver cannot start a
//                 WebView2 app itself ("DevToolsActivePort file doesn't exist",
//                 the same failure as tauri-apps/webdriver-example's own CI).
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

const LAUNCH = process.env.E2E_LAUNCH ?? "driver";
const DEVTOOLS_PORT = 9222;

let fakeServer;
let tauriDriver;
let app;
let driverExpectedExit = false;

function killApp() {
  if (windows) {
    spawnSync("taskkill", ["/F", "/T", "/IM", path.basename(APP)], { stdio: "ignore" });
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
    fs.rmSync(path.join(ARTIFACTS, "profile"), { recursive: true, force: true });
    for (const directory of [ARTIFACTS, SCREENSHOTS, WORK, path.join(PROFILE, "config", "BucketManager")]) {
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

  onComplete: () => {
    fakeServer?.kill();
  },

  beforeSession: async (_config, capabilities, specs) => {
    killApp();
    const name = path.basename(specs[0] ?? "session").replace(/\W+/g, "-");
    if (LAUNCH === "attach") {
      const appLog = fs.openSync(path.join(ARTIFACTS, `app-${name}.log`), "a");
      app = spawn(APP, [], {
        env: { ...process.env, WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS: `--remote-debugging-port=${DEVTOOLS_PORT}` },
        stdio: ["ignore", appLog, appLog],
      });
      await waitForUrl(`http://127.0.0.1:${DEVTOOLS_PORT}/json/version`, "the app's WebView2 DevTools port", 60000);
      delete capabilities["tauri:options"];
      capabilities.browserName = "webview2";
      capabilities["ms:edgeChromium"] = true;
      capabilities["ms:edgeOptions"] = { debuggerAddress: `127.0.0.1:${DEVTOOLS_PORT}` };
    }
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
    if (passed) return;
    const name = `${test.parent} ${test.title}`.replace(/[^\w-]+/g, "_").slice(0, 120);
    try {
      await browser.saveScreenshot(path.join(SCREENSHOTS, `FAILED-${name}.png`));
    } catch (error) {
      console.error("failure screenshot:", error.message);
    }
  },

  afterSession: () => {
    driverExpectedExit = true;
    tauriDriver?.kill();
    app?.kill();
    killApp();
  },
};

function shutdown() {
  driverExpectedExit = true;
  tauriDriver?.kill();
  app?.kill();
  fakeServer?.kill();
}
process.on("exit", shutdown);
process.on("SIGINT", () => process.exit(130));
process.on("SIGTERM", () => process.exit(143));
