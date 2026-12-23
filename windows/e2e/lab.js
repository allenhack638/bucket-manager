// Shared settings for the Windows UI lab. The launcher (wdio.conf.js) starts
// fake_s3.py in lab mode and passes its port to the workers in FAKE_S3_PORT.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const E2E_DIR = path.dirname(fileURLToPath(import.meta.url));
export const ARTIFACTS = path.join(E2E_DIR, "artifacts");
export const SCREENSHOTS = path.join(ARTIFACTS, "screenshots");
export const WORK = path.join(ARTIFACTS, "work");
// The app keeps accounts, settings, logs and transfers here (BM_TEST_PROFILE)
// and namespaces its Credential Manager entries by the folder name.
export const PROFILE = path.join(ARTIFACTS, "profile", "bm-e2e-lab");
export const DOWNLOADS = path.join(PROFILE, "downloads");

export const ACCESS_KEY = "LABKEY";
export const SECRET = "lab-secret-0123";
export const ACCOUNT = "Lab Storage";

export function endpoint() {
  const port = process.env.FAKE_S3_PORT;
  if (!port) throw new Error("FAKE_S3_PORT is not set; run the suite through wdio.conf.js");
  return `http://127.0.0.1:${port}`;
}

const LAYOUT = {
  "readme.txt": "hello lab\n",
  "notes.txt": "lab notes\n",
  "docs/guide.txt": "the guide\n",
  "docs/deep/inner.txt": "inner file\n",
  "photos/cat.jpg": "not really a jpeg\n",
};

/**
 * Objects that exist before the first spec runs. "lab" is for specs that
 * change things; "lab-browse" holds the same layout and is only ever read,
 * so the browsing and selection specs do not depend on spec order.
 */
export const SEED = Object.fromEntries(
  ["lab", "lab-browse"].flatMap((bucket) =>
    Object.entries(LAYOUT).map(([key, body]) => [`${bucket}/${key}`, body]),
  ),
);

/** fake_s3's request counters (list, getObject, put, delete, …). */
export async function serverStats() {
  const response = await fetch(`${endpoint()}/__stats`);
  return response.json();
}

export async function seed(base) {
  for (const [full, body] of Object.entries(SEED)) {
    const [bucket, ...rest] = full.split("/");
    const url = `${base}/__lab/seed?bucket=${encodeURIComponent(bucket)}&key=${encodeURIComponent(rest.join("/"))}`;
    const response = await fetch(url, { method: "PUT", body });
    if (!response.ok) throw new Error(`seeding ${full} failed: ${response.status}`);
  }
}

/** { "bucket/key": size } for everything the fake server stores. */
export async function serverObjects() {
  const response = await fetch(`${endpoint()}/__lab/objects`);
  return response.json();
}

/** Closes the fake server's listener and connections for `seconds`. */
export async function serverOutage(seconds) {
  await fetch(`${endpoint()}/__lab/outage?seconds=${seconds}`);
}

export function ensureDir(directory) {
  fs.mkdirSync(directory, { recursive: true });
  return directory;
}
