import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type FormEvent,
  type ReactNode,
} from "react";
import { getVersion } from "@tauri-apps/api/app";
import { listen } from "@tauri-apps/api/event";
import { ask, message, open, save } from "@tauri-apps/plugin-dialog";
import appIcon from "./assets/app-icon.png";
import { api } from "./api";
import { confirmAction } from "./confirm";
import { safeFileName } from "./fileName";
import { AUTO_CHECK_INTERVAL_MS, fetchUpdate } from "./updates";
import { applyAppearance, initAppearance, type Appearance } from "./theme";
import type { Account, AccountInput, Bucket, ListPage, ObjectEntry, TransferTask } from "./types";

type SortKey = "name" | "size" | "modified" | "storage";

const TABS = [
  ["tasks", "Tasks"],
  ["permissions", "Permissions"],
  ["headers", "Headers"],
  ["tags", "Tags"],
  ["properties", "Properties"],
  ["preview", "Preview"],
  ["versions", "Versions"],
  ["events", "Event Log"],
] as const;

function joinKey(prefix: string, name: string) {
  return `${prefix}${name}`;
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

function formatSize(bytes: number | null) {
  if (bytes === null) return "—";
  if (bytes === 0) return "0 bytes";
  if (bytes < 1024) return `${bytes} bytes`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${value.toFixed(value >= 10 ? 0 : 1)} ${units[unit]}`;
}

/// Chosen in View > Date Format; stored by the backend.
type DateFormat = "monthFirst12h" | "dayFirst24h" | "iso" | "system";

let dateFormat: DateFormat = "monthFirst12h";

function pad(value: number) {
  return String(value).padStart(2, "0");
}

function formatDate(value: string | null) {
  if (!value) return "—";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  const time = `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
  switch (dateFormat) {
    case "dayFirst24h":
      return `${pad(date.getDate())}/${pad(date.getMonth() + 1)}/${date.getFullYear()} ${time}`;
    case "iso":
      return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${time}`;
    case "system":
      return new Intl.DateTimeFormat(undefined, { dateStyle: "short", timeStyle: "medium" }).format(date);
    default:
      return new Intl.DateTimeFormat("en-US", {
        month: "numeric",
        day: "numeric",
        year: "numeric",
        hour: "numeric",
        minute: "2-digit",
        second: "2-digit",
        hour12: true,
      }).format(date);
  }
}

const LAST_UPDATE_CHECK_KEY = "bucketManager.lastUpdateCheck";
const NOTIFIED_UPDATE_KEY = "bucketManager.notifiedUpdateVersion";
let checkingForUpdates = false;
/** A manual request made while an automatic check is still running. */
let manualCheckPending = false;

/** An in-app sheet (Add Account, Copy to…) is open. */
function sheetOpen() {
  return document.querySelector(".sheet-backdrop") !== null;
}

/** Help > Check for Updates…, and the once-a-day automatic check, which
 * announces each new version only once and never interrupts an open sheet. */
async function checkForUpdates(requestedManually: boolean) {
  if (checkingForUpdates) {
    if (requestedManually) manualCheckPending = true;
    return;
  }
  checkingForUpdates = true;
  let manual = requestedManually;
  try {
    const installed = await getVersion();
    let update;
    try {
      update = await fetchUpdate(installed, api.fetchReleaseFeed);
    } finally {
      manual = manual || manualCheckPending;
      manualCheckPending = false;
    }
    if (!manual && sheetOpen()) return;
    // Only a successful check counts, so being offline at launch does not
    // put the next check off for a day.
    localStorage.setItem(LAST_UPDATE_CHECK_KEY, String(Date.now()));
    if (!update) {
      if (manual) {
        await message(`Bucket Manager ${installed} is the latest version.`, { title: "You're up to date", kind: "info" });
      }
      return;
    }
    if (!manual && localStorage.getItem(NOTIFIED_UPDATE_KEY) === update.version) return;
    localStorage.setItem(NOTIFIED_UPDATE_KEY, update.version);
    const notes = update.notes ? `\n\n${update.notes}` : "";
    const download = await ask(
      `You have ${installed}. Download the new version and run its installer to update.${notes}`,
      { title: `Bucket Manager ${update.version} is available`, kind: "info", okLabel: "Download", cancelLabel: "Later" },
    );
    if (download) await api.openUpdateDownload(update.downloadUrl);
  } catch (error) {
    if (manual) await message(errorMessage(error), { title: "Couldn't check for updates", kind: "error" });
  } finally {
    checkingForUpdates = false;
  }
}

/** Esc closes a sheet, as on the Mac, unless it is busy saving. */
function useEscapeToClose(onClose: () => void, busy: boolean) {
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !event.isComposing && !busy) {
        event.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose, busy]);
}

function isDateFormat(value: unknown): value is DateFormat {
  return value === "monthFirst12h" || value === "dayFirst24h" || value === "iso" || value === "system";
}

function objectType(entry: ObjectEntry) {
  if (entry.kind === "folder") return "Folder";
  const extension = entry.name.split(".").pop()?.toLowerCase() ?? "";
  const types: Record<string, string> = {
    png: "PNG File",
    jpg: "JPEG File",
    jpeg: "JPEG File",
    gif: "GIF File",
    webp: "WebP File",
    svg: "SVG File",
    pdf: "PDF Document",
    txt: "Text File",
    json: "JSON File",
    csv: "CSV File",
    zip: "ZIP Archive",
    mp4: "MP4 Video",
    mov: "QuickTime Movie",
    mp3: "MP3 Audio",
  };
  return types[extension] ?? (extension ? `${extension.toUpperCase()} File` : "File");
}

function Icon({ name }: { name: string }) {
  const paths: Record<string, ReactNode> = {
    bucket: (
      <>
        <path d="M4 7h16l-1.5 12h-13z" />
        <path d="M7 4h10M8 11h8" />
      </>
    ),
    folder: <path d="M3.5 6.5h6l2 2h9v9.5a2 2 0 0 1-2 2h-15a2 2 0 0 1-2-2V8.5a2 2 0 0 1 2-2Z" />,
    file: (
      <>
        <path d="M6 3.5h7l5 5v12H6z" />
        <path d="M13 3.5v5h5" />
      </>
    ),
    plus: <path d="M12 5v14M5 12h14" />,
    refresh: (
      <>
        <path d="M20 11a8 8 0 1 0-2.3 5.7" />
        <path d="M20 5v6h-6" />
      </>
    ),
    upload: (
      <>
        <path d="M12 16V4m0 0L7 9m5-5 5 5" />
        <path d="M4 15v5h16v-5" />
      </>
    ),
    download: (
      <>
        <path d="M12 4v12m0 0 5-5m-5 5-5-5" />
        <path d="M4 19h16" />
      </>
    ),
    open: <path d="M5 19 19 5M8 5h11v11" />,
    trash: <path d="M4 7h16M9 7V4h6v3M7 7l1 13h8l1-13M10 11v5M14 11v5" />,
    folderPlus: (
      <>
        <path d="M3.5 6.5h6l2 2h9v9.5a2 2 0 0 1-2 2h-15a2 2 0 0 1-2-2V8.5a2 2 0 0 1 2-2Z" />
        <path d="M15 13v5m-2.5-2.5h5" />
      </>
    ),
    star: <path d="m12 3 2.8 5.7 6.2.9-4.5 4.4 1.1 6.2L12 17.3l-5.6 2.9 1.1-6.2L3 9.6l6.2-.9z" />,
    pencil: <path d="m4 20 4.2-1 10.6-10.6a2 2 0 0 0-2.8-2.8L5.4 16.2z" />,
    filter: <path d="M4 6h16M7 12h10M10 18h4" />,
    chevronUp: <path d="m6 15 6-6 6 6" />,
    chevronDown: <path d="m6 9 6 6 6-6" />,
    play: <path d="m8 5 10 7-10 7z" />,
    stop: <rect x="6" y="6" width="12" height="12" rx="1" />,
    cancel: <path d="M6 6l12 12M18 6 6 18" />,
    copy: (
      <>
        <rect x="8" y="8" width="11" height="11" rx="1" />
        <path d="M16 8V5H5v11h3" />
      </>
    ),
    move: (
      <>
        <path d="M4 7h11m0 0-3-3m3 3-3 3" />
        <path d="M20 17H9m0 0 3-3m-3 3 3 3" />
      </>
    ),
  };
  return (
    <svg viewBox="0 0 24 24" aria-hidden="true">
      {paths[name] ?? paths.file}
    </svg>
  );
}

function AccountDialog({
  account,
  onClose,
  onSaved,
  onRemove,
}: {
  account?: Account;
  onClose: () => void;
  onSaved: (account: Account) => void;
  onRemove?: (account: Account) => void;
}) {
  const [form, setForm] = useState<AccountInput>({
    id: account?.id,
    name: account?.name ?? "",
    accessKeyId: account?.accessKeyId ?? "",
    secretAccessKey: "",
    region: account?.region ?? "us-east-1",
    endpoint: account?.endpoint ?? "",
    bucket: account?.bucket ?? "",
    pathStyle: account?.pathStyle ?? false,
  });
  const [saving, setSaving] = useState(false);
  const [testing, setTesting] = useState(false);
  const [status, setStatus] = useState("");
  const [error, setError] = useState("");

  const update = <K extends keyof AccountInput>(key: K, value: AccountInput[K]) =>
    setForm((current) => ({ ...current, [key]: value }));

  const payload = (): AccountInput => ({
    ...form,
    name: form.name.trim(),
    accessKeyId: form.accessKeyId.trim(),
    region: form.region.trim(),
    endpoint: form.endpoint?.trim() || undefined,
    bucket: form.bucket?.trim() || undefined,
    secretAccessKey: form.secretAccessKey?.trim() || undefined,
  });

  const save = async (testAfter: boolean) => {
    setError("");
    setStatus("");
    if (!form.name.trim() || !form.accessKeyId.trim() || !form.region.trim()) {
      setError("Display name, access key ID, and region are required.");
      return;
    }
    if (!account && !form.secretAccessKey?.trim()) {
      setError("Secret access key is required for a new account.");
      return;
    }
    setSaving(true);
    try {
      const saved = await api.saveAccount(payload());
      if (testAfter) {
        setTesting(true);
        setStatus(await api.testConnection(saved.id));
      }
      onSaved(saved);
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setTesting(false);
      setSaving(false);
    }
  };

  const submit = (event: FormEvent) => {
    event.preventDefault();
    void save(false);
  };

  useEscapeToClose(onClose, saving);

  // A click outside the sheet does not close it: that silently threw away
  // whatever had been typed. Cancel or Esc closes it.
  return (
    <div className="sheet-backdrop" role="presentation">
      <form className="account-sheet" onSubmit={submit}>
        <div className="sheet-title">
          <img className="sheet-logo" src={appIcon} alt="" />
          <div>
            <h2>{account ? "Edit Account" : "Add New Account"}</h2>
            <p>Enter the account details and click Save changes.</p>
          </div>
        </div>

        <div className="sheet-fields">
          <div className="sheet-field">
            <label htmlFor="display-name">Display name:</label>
            <div>
              <input
                id="display-name"
                autoFocus
                value={form.name}
                onChange={(event) => update("name", event.target.value)}
                placeholder="S3-Compatible Storage"
              />
              <small>Assign any name to your account.</small>
            </div>
          </div>

          <div className="sheet-field">
            <label htmlFor="access-key">Access Key ID:</label>
            <div>
              <input
                id="access-key"
                value={form.accessKeyId}
                onChange={(event) => update("accessKeyId", event.target.value)}
                placeholder="EXAMPLE000000000000"
                autoComplete="off"
              />
              <small>Required to sign the requests you send to Amazon S3.</small>
            </div>
          </div>

          <div className="sheet-field">
            <label htmlFor="secret-key">Secret Access Key:</label>
            <div>
              <input
                id="secret-key"
                type="password"
                value={form.secretAccessKey}
                onChange={(event) => update("secretAccessKey", event.target.value)}
                placeholder={account ? "Leave blank to keep existing" : ""}
                autoComplete="new-password"
              />
              <small>
                {account
                  ? "Leave blank to keep the current secret in Windows Credential Manager."
                  : "Stored in Windows Credential Manager; no secret is written to accounts.json."}
              </small>
            </div>
          </div>

          <div className="sheet-field">
            <label htmlFor="region">Region:</label>
            <div>
              <input
                id="region"
                value={form.region}
                onChange={(event) => update("region", event.target.value)}
                placeholder="us-east-1"
              />
              <small>For example us-east-1. Must match the bucket’s region.</small>
            </div>
          </div>

          <div className="sheet-field">
            <label htmlFor="endpoint">Custom endpoint:</label>
            <div>
              <input
                id="endpoint"
                value={form.endpoint}
                onChange={(event) => update("endpoint", event.target.value)}
                placeholder="https://s3.example.com"
              />
              <small>
                For MinIO, Wasabi, Cloudflare R2, Backblaze B2 and other S3-compatible services.
                HTTPS is required for remote hosts.
              </small>
            </div>
          </div>

          <div className="sheet-field">
            <label htmlFor="bucket-name">Bucket (optional):</label>
            <div>
              <input
                id="bucket-name"
                value={form.bucket}
                onChange={(event) => update("bucket", event.target.value)}
                placeholder="bucket-name (optional)"
              />
              <small>Required for bucket-scoped keys that cannot list all buckets.</small>
            </div>
          </div>

          <div className="sheet-field sheet-checkbox-field">
            <label>Addressing:</label>
            <div>
              <label className="check-line">
                <input
                  type="checkbox"
                  checked={form.pathStyle}
                  onChange={(event) => update("pathStyle", event.target.checked)}
                />
                Use path-style addressing
              </label>
              <label className="check-line">
                <input type="checkbox" checked readOnly />
                Use secure transfer (SSL/TLS)
              </label>
              <small>Secrets are stored in Windows Credential Manager; no secret is written to accounts.json.</small>
            </div>
          </div>
        </div>

        {error && <div className="sheet-error">{error}</div>}
        {status && <div className="sheet-status">{status}</div>}

        <div className="sheet-actions">
          <button
            className="link-button"
            type="button"
            disabled={saving || testing || !account}
            onClick={() => void save(true)}
          >
            {testing ? "Testing…" : "Test connection"}
          </button>
          {account && onRemove && (
            <button
              className="link-button danger"
              type="button"
              disabled={saving || testing}
              onClick={() => onRemove(account)}
            >
              Remove account
            </button>
          )}
          <span className="sheet-actions-right">
            <button className="button secondary" type="button" onClick={onClose} disabled={saving}>
              Cancel
            </button>
            <button className="button primary" type="submit" disabled={saving}>
              {saving ? "Saving…" : account ? "Save changes" : "Add account"}
            </button>
          </span>
        </div>
      </form>
    </div>
  );
}

function CrossAccountDialog({
  sourceAccount,
  sourceBucket,
  sourcePrefix,
  selected,
  accounts,
  mode,
  onClose,
  onQueued,
}: {
  sourceAccount: Account;
  sourceBucket: string;
  sourcePrefix: string;
  selected: ObjectEntry[];
  accounts: Account[];
  mode: "copy" | "move";
  onClose: () => void;
  onQueued: (tasks: TransferTask[]) => void;
}) {
  const possibilities = accounts.filter((account) => account.id !== sourceAccount.id);
  const [destinationAccountId, setDestinationAccountId] = useState(
    possibilities[0]?.id ?? sourceAccount.id,
  );
  const [buckets, setBuckets] = useState<Bucket[]>([]);
  const [destinationBucket, setDestinationBucket] = useState("");
  const [destinationPrefix, setDestinationPrefix] = useState("");
  const [loadingBuckets, setLoadingBuckets] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const destinationAccount = accounts.find((account) => account.id === destinationAccountId);

  useEffect(() => {
    if (!destinationAccountId) return;
    let cancelled = false;
    setLoadingBuckets(true);
    setBuckets([]);
    setDestinationBucket("");
    api
      .listBuckets(destinationAccountId)
      .then((next) => {
        if (cancelled) return;
        setBuckets(next);
        setDestinationBucket(
          destinationAccount?.bucket &&
            next.some((bucket) => bucket.name === destinationAccount.bucket)
            ? destinationAccount.bucket
            : (next[0]?.name ?? ""),
        );
      })
      .catch((nextError) => {
        if (!cancelled) setError(errorMessage(nextError));
      })
      .finally(() => {
        if (!cancelled) setLoadingBuckets(false);
      });
    return () => {
      cancelled = true;
    };
  }, [destinationAccountId]);

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!destinationAccountId || !destinationBucket) {
      setError("Choose a destination account and bucket.");
      return;
    }
    setBusy(true);
    setError("");
    try {
      const queued = await api.startCrossAccountTransfer({
        sourceAccountId: sourceAccount.id,
        sourceBucket,
        sourcePrefix,
        destinationAccountId,
        destinationBucket,
        destinationPrefix,
        items: selected.map((entry) => ({
          key: entry.key,
          name: entry.name,
          kind: entry.kind,
          size: entry.size,
          eTag: entry.eTag,
        })),
        moveSource: mode === "move",
      });
      onQueued(queued);
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  useEscapeToClose(onClose, busy);

  return (
    <div className="sheet-backdrop" role="presentation">
      <form
        className="account-sheet cross-sheet"
        onSubmit={(event) => void submit(event)}
      >
        <div className="sheet-title">
          <div className="sheet-cloud">
            <Icon name={mode === "move" ? "move" : "copy"} />
          </div>
          <div>
            <h2>{mode === "move" ? "Move to Account" : "Copy to Account"}</h2>
            <p>
              {selected.length} item{selected.length === 1 ? "" : "s"} from{" "}
              {sourceAccount.name}/{sourceBucket}
            </p>
          </div>
        </div>

        <div className="sheet-fields">
          <div className="sheet-field">
            <label htmlFor="destination-account">Destination account:</label>
            <select
              id="destination-account"
              value={destinationAccountId}
              onChange={(event) => setDestinationAccountId(event.target.value)}
              disabled={busy}
            >
              {accounts.map((account) => (
                <option key={account.id} value={account.id}>
                  {account.name}
                  {account.id === sourceAccount.id ? " (same account)" : ""}
                </option>
              ))}
            </select>
          </div>
          <div className="sheet-field">
            <label htmlFor="destination-bucket">Destination bucket:</label>
            <select
              id="destination-bucket"
              value={destinationBucket}
              onChange={(event) => setDestinationBucket(event.target.value)}
              disabled={busy || loadingBuckets || buckets.length === 0}
            >
              {loadingBuckets && <option value="">Loading buckets…</option>}
              {!loadingBuckets && buckets.length === 0 && <option value="">No buckets available</option>}
              {buckets.map((item) => (
                <option key={item.name} value={item.name}>
                  {item.name}
                </option>
              ))}
            </select>
          </div>
          <div className="sheet-field">
            <label htmlFor="destination-prefix">Destination folder:</label>
            <div>
              <input
                id="destination-prefix"
                value={destinationPrefix}
                onChange={(event) => setDestinationPrefix(event.target.value)}
                placeholder="Optional prefix, for example incoming/"
                disabled={busy}
              />
              <small>Leave empty to place objects at the bucket root.</small>
            </div>
          </div>
        </div>

        {error && <div className="sheet-error" role="alert">{error}</div>}
        <div className="cross-summary">
          <span>
            {mode === "move" ? "Move" : "Copy"} {selected.length} item
            {selected.length === 1 ? "" : "s"}
          </span>
          <span>Conflicts are checked before anything is queued.</span>
        </div>
        <div className="sheet-actions">
          <button className="button secondary" type="button" onClick={onClose} disabled={busy}>
            Cancel
          </button>
          <div className="sheet-actions-right">
            <button className="button primary" type="submit" disabled={busy || !destinationBucket}>
              {busy ? "Preparing…" : `${mode === "move" ? "Move" : "Copy"} ${selected.length} item${selected.length === 1 ? "" : "s"}`}
            </button>
          </div>
        </div>
      </form>
    </div>
  );
}

export default function App() {
  const [accounts, setAccounts] = useState<Account[]>([]);
  const [accountId, setAccountId] = useState("");
  const [buckets, setBuckets] = useState<Bucket[]>([]);
  const [bucket, setBucket] = useState("");
  const [prefix, setPrefix] = useState("");
  const [page, setPage] = useState<ListPage | null>(null);
  const [selectedKeys, setSelectedKeys] = useState<Set<string>>(new Set());
  const [filter, setFilter] = useState("");
  const [showFilter, setShowFilter] = useState(false);
  const [sortKey, setSortKey] = useState<SortKey>("name");
  const [sortAscending, setSortAscending] = useState(true);
  const [tab, setTab] = useState<string>("tasks");
  const [loadingAccounts, setLoadingAccounts] = useState(true);
  const [loadingBuckets, setLoadingBuckets] = useState(false);
  const [loadingObjects, setLoadingObjects] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [refreshTick, setRefreshTick] = useState(0);
  const refreshTimer = useRef<number | undefined>(undefined);
  // Set before a confirmation is asked and held until the action ends: `busy`
  // is only set after the answer, so a quick second click could otherwise
  // queue a second question (and a second run of the action).
  const removingAccount = useRef(false);
  const deletingEntries = useRef(false);
  // The transfer listener is registered once; it reads the current view here.
  const viewRef = useRef({ accountId: "", bucket: "", prefix: "" });
  const transferChangesView = (task: TransferTask) => {
    const view = viewRef.current;
    if (!view.bucket) return false;
    const uploadedHere = task.kind === "upload" && task.accountId === view.accountId
      && task.bucket === view.bucket && task.key.startsWith(view.prefix);
    const copiedHere = task.kind === "copy" && task.destinationAccountId === view.accountId
      && task.destinationBucket === view.bucket && (task.destinationKey ?? "").startsWith(view.prefix);
    const movedFromHere = task.kind === "copy" && task.moveSource && task.accountId === view.accountId
      && task.bucket === view.bucket && task.key.startsWith(view.prefix);
    return uploadedHere || copiedHere || movedFromHere;
  };
  const [dialog, setDialog] = useState<{ account?: Account } | null>(null);
  const [transferDialog, setTransferDialog] = useState<"copy" | "move" | null>(null);
  const [transfers, setTransfers] = useState<TransferTask[]>([]);

  const activeAccount = useMemo(
    () => accounts.find((account) => account.id === accountId),
    [accounts, accountId],
  );

  const loadAccounts = useCallback(async () => {
    try {
      const next = await api.listAccounts();
      setAccounts(next);
      setAccountId((current) =>
        next.some((account) => account.id === current) ? current : (next[0]?.id ?? ""),
      );
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setLoadingAccounts(false);
    }
  }, []);

  useEffect(() => {
    void loadAccounts();
  }, [loadAccounts]);

  const [, setDateFormatVersion] = useState(0);

  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | undefined;
    const use = (value: unknown) => {
      if (!isDateFormat(value)) return;
      dateFormat = value;
      setDateFormatVersion((version) => version + 1);
    };
    api.getDateFormat().then(use, () => undefined);
    void listen<string>("date-format-changed", (event) => use(event.payload)).then((stop) => {
      if (active) unlisten = stop;
      else stop();
    });
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | undefined;
    void listen("check-for-updates", () => void checkForUpdates(true)).then((stop) => {
      if (active) unlisten = stop;
      else stop();
    });
    const timer = window.setTimeout(() => {
      const last = Number(localStorage.getItem(LAST_UPDATE_CHECK_KEY) ?? 0);
      if (Date.now() - last < AUTO_CHECK_INTERVAL_MS) return;
      // Like the Mac app: not on first run, while Add Account is up.
      Promise.all([api.getAutoUpdateCheck(), api.listAccounts()]).then(
        ([enabled, saved]) => {
          if (enabled && saved.length > 0 && !sheetOpen()) void checkForUpdates(false);
        },
        () => undefined,
      );
    }, 3000);
    return () => {
      active = false;
      unlisten?.();
      window.clearTimeout(timer);
    };
  }, []);

  useEffect(() => {
    void initAppearance();
    let active = true;
    let unlisten: (() => void) | undefined;
    void listen<Appearance>("appearance-changed", (event) => {
      applyAppearance(event.payload);
    }).then((stop) => {
      if (active) unlisten = stop;
      else stop();
    });
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | undefined;
    // Update rows in place: re-sorting on every progress event moved the
    // Pause and Cancel buttons under the pointer.
    const upsert = (task: TransferTask) =>
      setTransfers((current) => {
        const index = current.findIndex((item) => item.id === task.id);
        if (index >= 0) {
          const next = current.slice();
          next[index] = task;
          return next;
        }
        return [task, ...current];
      });
    void api.listTransfers().then((tasks) => {
      if (active) setTransfers(tasks);
    });
    void listen<TransferTask>("transfer-updated", (event) => {
      upsert(event.payload);
      if (event.payload.status === "completed" && transferChangesView(event.payload)) {
        // A burst of finished uploads refreshes once.
        if (refreshTimer.current) window.clearTimeout(refreshTimer.current);
        refreshTimer.current = window.setTimeout(() => {
          refreshTimer.current = undefined;
          setRefreshTick((value) => value + 1);
        }, 400);
      }
    }).then((stop) => {
      if (active) unlisten = stop;
      else stop();
    });
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  useEffect(() => {
    let cancelled = false;
    setBuckets([]);
    setBucket("");
    setPrefix("");
    setPage(null);
    setSelectedKeys(new Set());
    if (!accountId) return;

    setLoadingBuckets(true);
    api
      .listBuckets(accountId)
      .then((nextBuckets) => {
        if (cancelled) return;
        setBuckets(nextBuckets);
        const preferred = activeAccount?.bucket;
        const preferredExists = preferred && nextBuckets.some((item) => item.name === preferred);
        setBucket(preferredExists ? preferred : (nextBuckets[0]?.name ?? ""));
      })
      .catch((nextError) => {
        if (!cancelled) setError(errorMessage(nextError));
      })
      .finally(() => {
        if (!cancelled) setLoadingBuckets(false);
      });

    return () => {
      cancelled = true;
    };
  }, [accountId, activeAccount?.bucket]);

  useEffect(() => {
    let cancelled = false;
    if (!accountId || !bucket) {
      setPage(null);
      return;
    }

    setLoadingObjects(true);
    setError("");
    api
      .listObjects(accountId, bucket, prefix)
      .then((nextPage) => {
        if (cancelled) return;
        setPage(nextPage);
        // Keep the rows that still exist (a refresh must not empty an open
        // Copy/Move dialog); navigation clears the selection itself.
        const present = new Set(nextPage.entries.map((entry) => entry.key));
        setSelectedKeys((current) => new Set([...current].filter((key) => present.has(key))));
      })
      .catch((nextError) => {
        if (!cancelled) setError(errorMessage(nextError));
      })
      .finally(() => {
        if (!cancelled) setLoadingObjects(false);
      });

    return () => {
      cancelled = true;
    };
  }, [accountId, bucket, prefix, refreshTick]);

  useEffect(() => {
    viewRef.current = { accountId: accountId ?? "", bucket, prefix };
  }, [accountId, bucket, prefix]);

  // F5 / Ctrl+R refresh buckets and the listing; the webview's own reload
  // would reset the whole app.
  const refreshBucketsRef = useRef<() => void>(() => {});
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      const reloadKey = event.key === "F5" || ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "r");
      if (!reloadKey) return;
      event.preventDefault();
      refreshBucketsRef.current();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const entries = useMemo(() => {
    const source = page?.entries ?? [];
    const filtered = filter.trim()
      ? source.filter((entry) => entry.name.toLowerCase().includes(filter.trim().toLowerCase()))
      : source;
    return [...filtered].sort((left, right) => {
      if (left.kind !== right.kind) return left.kind === "folder" ? -1 : 1;
      let result = 0;
      if (sortKey === "name") result = left.name.localeCompare(right.name);
      if (sortKey === "size") result = (left.size ?? 0) - (right.size ?? 0);
      if (sortKey === "modified") result = (left.lastModified ?? "").localeCompare(right.lastModified ?? "");
      if (sortKey === "storage") result = (left.storageClass ?? "").localeCompare(right.storageClass ?? "");
      return sortAscending ? result : -result;
    });
  }, [page?.entries, filter, sortKey, sortAscending]);

  const selectedEntries = useMemo(
    () => entries.filter((entry) => selectedKeys.has(entry.key)),
    [entries, selectedKeys],
  );
  const selectedEntry = selectedEntries[selectedEntries.length - 1] ?? null;
  const visibleTotalSize = entries.reduce((sum, entry) => sum + (entry.size ?? 0), 0);
  const transferCounts = {
    running: transfers.filter((task) => task.status === "running").length,
    queued: transfers.filter((task) => task.status === "queued").length,
    paused: transfers.filter((task) => task.status === "paused").length,
    failed: transfers.filter((task) => task.status === "failed").length,
    completed: transfers.filter((task) => task.status === "completed").length,
    cancelled: transfers.filter((task) => task.status === "cancelled").length,
  };
  const transferBytes = transfers.reduce((sum, task) => sum + task.transferred, 0);
  const transferTotal = transfers.reduce((sum, task) => sum + task.size, 0);

  const breadcrumb = useMemo(() => {
    const parts = prefix.split("/").filter(Boolean);
    const result: { name: string; prefix: string }[] = [];
    let current = "";
    for (const part of parts) {
      current += `${part}/`;
      result.push({ name: part, prefix: current });
    }
    return result;
  }, [prefix]);

  const toggleSelected = (key: string) => {
    setSelectedKeys((current) => {
      const next = new Set(current);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  };

  const refresh = () => {
    setRefreshTick((value) => value + 1);
    setSelectedKeys(new Set());
  };

  const refreshBuckets = async () => {
    if (!accountId) return;
    setLoadingBuckets(true);
    try {
      const nextBuckets = await api.listBuckets(accountId);
      setBuckets(nextBuckets);
      if (!nextBuckets.some((item) => item.name === bucket)) {
        // The open bucket is gone: start the next one fresh, so a selection
        // from the old bucket can never be acted on in the new one.
        setPrefix("");
        setSelectedKeys(new Set());
        setPage(null);
        setBucket(nextBuckets[0]?.name ?? "");
      }
      setRefreshTick((value) => value + 1);
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setLoadingBuckets(false);
    }
  };

  const createBucket = async () => {
    if (!accountId || busy) return;
    const name = window.prompt("New bucket", "bucket-name");
    const cleaned = name?.trim();
    if (!cleaned) return;
    setBusy(true);
    setError("");
    try {
      await api.createBucket(accountId, cleaned);
      await refreshBuckets();
      // A new bucket opens at its root, not at the previous bucket's folder.
      setPrefix("");
      setSelectedKeys(new Set());
      setBucket(cleaned);
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  const removeAccount = async (target: Account) => {
    const message = `Remove the account "${target.name}" from Bucket Manager?\n\n`
      + "Its saved credentials are deleted from this PC. Buckets and objects in storage are not affected.";
    if (removingAccount.current) return;
    removingAccount.current = true;
    try {
      if (!(await confirmAction(message, "Remove account", "Remove"))) return;
      // Close the dialog first so an error shows in the main window, not under it.
      setDialog(null);
      try {
        await api.deleteAccount(target.id);
        if (accountId === target.id) setAccountId("");
        await loadAccounts();
      } catch (nextError) {
        setError(errorMessage(nextError));
      }
    } finally {
      removingAccount.current = false;
    }
  };

  const deleteBucket = async () => {
    if (!accountId || !bucket || busy) return;
    const target = bucket;
    const typed = window.prompt(
      `Delete the bucket "${target}"? S3 only deletes empty buckets, and this cannot be undone.\n\n`
        + "Type the bucket name to confirm.",
    );
    if (typed === null) return;
    if (typed.trim() !== target) {
      setError("The bucket name did not match; nothing was deleted.");
      return;
    }
    setBusy(true);
    setError("");
    try {
      await api.deleteBucket(accountId, target);
      // Leave the deleted bucket before re-listing, so nothing lists it.
      setBucket("");
      setPage(null);
      setPrefix("");
      setSelectedKeys(new Set());
      await refreshBuckets();
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  refreshBucketsRef.current = () => void refreshBuckets();

  const uploadFiles = async () => {
    if (!accountId || !bucket || busy) return;
    let picked: string | string[] | null;
    try {
      picked = (await api.testDialogOpen()) ?? (await open({ multiple: true, title: "Upload files" }));
    } catch (nextError) {
      setError(`File dialog failed: ${errorMessage(nextError)}`);
      return;
    }
    const paths = Array.isArray(picked) ? picked : picked ? [picked] : [];
    if (!paths.length) return;

    setBusy(true);
    setError("");
    try {
      for (const path of paths) {
        const name = path.split(/[\\/]/).pop();
        if (!name) continue;
        await api.enqueueUpload(accountId, bucket, joinKey(prefix, name), path);
      }
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  const downloadEntries = async (targets: ObjectEntry[]) => {
    if (!accountId || !bucket || busy) return;
    const files = targets.filter((entry) => entry.kind === "object");
    if (!files.length) return;
    setBusy(true);
    setError("");
    try {
      for (const entry of files) {
        let destination: string | null;
        try {
          destination =
            (await api.testDialogSave(safeFileName(entry.name)))
            ?? (await save({ title: "Download object", defaultPath: safeFileName(entry.name) }));
        } catch (nextError) {
          setError(`Save dialog failed: ${errorMessage(nextError)}`);
          break;
        }
        if (!destination) break;
        await api.enqueueDownload(accountId, bucket, entry.key, destination, entry.size ?? 0);
      }
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  const deleteEntries = async (targets: ObjectEntry[]) => {
    if (!accountId || !bucket || busy || !targets.length || deletingEntries.current) return;
    deletingEntries.current = true;
    try {
      const question = `Delete ${targets.length} item${targets.length === 1 ? "" : "s"}? This cannot be undone.`;
      if (!(await confirmAction(question, "Delete", "Delete"))) return;

      setBusy(true);
      setError("");
      try {
        for (const entry of targets) {
          await api.deleteObject(accountId, bucket, entry.key);
        }
        refresh();
      } catch (nextError) {
        setError(errorMessage(nextError));
      } finally {
        setBusy(false);
      }
    } finally {
      deletingEntries.current = false;
    }
  };

  const pauseTransfer = async (id: string) => {
    try {
      await api.pauseTransfer(id);
    } catch (nextError) {
      setError(errorMessage(nextError));
    }
  };

  const resumeTransfer = async (id: string) => {
    try {
      await api.resumeTransfer(id);
    } catch (nextError) {
      setError(errorMessage(nextError));
    }
  };

  const cancelTransfer = async (id: string) => {
    try {
      await api.cancelTransfer(id);
    } catch (nextError) {
      setError(errorMessage(nextError));
    }
  };

  const retryTransfer = async (id: string) => {
    try {
      await api.retryTransfer(id);
    } catch (nextError) {
      setError(errorMessage(nextError));
    }
  };

  const startAll = async () => {
    for (const task of transfers.filter((item) => item.status === "paused")) {
      await resumeTransfer(task.id);
    }
  };

  const stopAll = async () => {
    for (const task of transfers.filter((item) => item.status === "running" || item.status === "queued")) {
      await pauseTransfer(task.id);
    }
  };

  const cancelAll = async () => {
    for (const task of transfers.filter((item) =>
      ["running", "queued", "paused"].includes(item.status),
    )) {
      await cancelTransfer(task.id);
    }
  };

  const createFolder = async () => {
    if (!accountId || !bucket || busy) return;
    const name = window.prompt("New Folder", "New folder");
    const cleaned = name?.trim().replace(/^\/+|\/+$/g, "");
    if (!cleaned) return;

    setBusy(true);
    setError("");
    try {
      await api.createFolder(accountId, bucket, `${joinKey(prefix, cleaned)}/`);
      refresh();
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setBusy(false);
    }
  };

  const openEntry = (entry: ObjectEntry) => {
    if (entry.kind === "folder") {
      setPrefix(entry.key.endsWith("/") ? entry.key : `${entry.key}/`);
      setSelectedKeys(new Set());
    } else {
      void downloadEntries([entry]);
    }
  };

  const loadMore = async () => {
    if (!accountId || !bucket || !page?.nextToken || loadingObjects) return;
    setLoadingObjects(true);
    try {
      const token = page.nextToken;
      const nextPage = await api.listObjects(accountId, bucket, prefix, token);
      // Append only to the listing this request continued: after navigation
      // or a refresh, the token no longer matches and the page is dropped.
      setPage((current) =>
        current && current.bucket === nextPage.bucket && current.prefix === nextPage.prefix
          && current.nextToken === token
          ? { ...current, entries: [...current.entries, ...nextPage.entries], nextToken: nextPage.nextToken }
          : current,
      );
    } catch (nextError) {
      setError(errorMessage(nextError));
    } finally {
      setLoadingObjects(false);
    }
  };

  const sortBy = (key: SortKey) => {
    if (sortKey === key) setSortAscending((value) => !value);
    else {
      setSortKey(key);
      setSortAscending(true);
    }
  };

  if (loadingAccounts) {
    return <div className="boot">Loading accounts…</div>;
  }

  const accountOptions = [
    ...accounts.map((account) => ({ value: account.id, label: account.name })),
    { value: "__add__", label: "Add account…" },
    ...(activeAccount ? [{ value: "__edit__", label: "Edit account…" }] : []),
  ];

  return (
    <div className="app-shell">
      <aside className="sidebar">
        <div className="account-toolbar">
          <select
            className="account-select"
            value={accountId}
            aria-label="Active account"
            onChange={(event) => {
              const value = event.target.value;
              if (value === "__add__") {
                setDialog({});
                return;
              }
              if (value === "__edit__") {
                if (activeAccount) setDialog({ account: activeAccount });
                return;
              }
              setAccountId(value);
            }}
          >
            {accountOptions.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </select>
          <button
            className="sidebar-action with-label"
            type="button"
            onClick={() => void createBucket()}
            disabled={!accountId || busy}
            title="Create a bucket in the active account"
          >
            <Icon name="plus" />
            <span>New bucket</span>
          </button>
          <button
            className="sidebar-action"
            type="button"
            onClick={() => void deleteBucket()}
            disabled={!accountId || !bucket || busy || Boolean(activeAccount?.bucket)}
            title="Delete the selected bucket (it must be empty)"
            aria-label="Delete bucket"
          >
            <Icon name="trash" />
          </button>
          <button
            className="sidebar-action"
            type="button"
            onClick={() => void refreshBuckets()}
            disabled={!accountId || loadingBuckets}
            title="Refresh buckets list (F5)"
            aria-label="Refresh buckets list"
          >
            <Icon name="refresh" />
          </button>
        </div>

        <div className="bucket-list">
          {loadingBuckets ? (
            <div className="sidebar-empty">Loading buckets…</div>
          ) : buckets.length === 0 ? (
            <div className="sidebar-empty-state">
              <Icon name="bucket" />
              <strong>{accountId ? "No buckets" : "No storage accounts yet"}</strong>
              <p>
                {accountId
                  ? "Create a bucket in this account to get started."
                  : "Add an S3 account to start browsing buckets."}
              </p>
              <button
                className="button primary"
                type="button"
                onClick={() => (accountId ? void createBucket() : setDialog({}))}
              >
                {accountId ? "New bucket" : "Add new account"}
              </button>
            </div>
          ) : (
            buckets.map((item) => (
              <button
                type="button"
                key={item.name}
                className={`bucket-row ${item.name === bucket ? "selected" : ""}`}
                onClick={() => {
                  setBucket(item.name);
                  setPrefix("");
                  setSelectedKeys(new Set());
                }}
              >
                <Icon name="folder" />
                <span>{item.name}</span>
              </button>
            ))
          )}
        </div>
      </aside>

      <main className="main">
        <div className="path-bar">
          <div className="breadcrumbs">
            <button type="button" onClick={() => setPrefix("")} disabled={!bucket}>
              /
            </button>
            {bucket && (
              <button type="button" onClick={() => setPrefix("")}>
                {bucket}/
              </button>
            )}
            {breadcrumb.map((item) => (
              <button type="button" key={item.prefix} onClick={() => setPrefix(item.prefix)}>
                {item.name}/
              </button>
            ))}
          </div>
          <div className="path-tools">
            {showFilter && (
              <input
                className="filter-field"
                autoFocus
                value={filter}
                onChange={(event) => setFilter(event.target.value)}
                placeholder="Filter objects"
              />
            )}
            <button className="icon-button" type="button" title="Bookmark this location" aria-label="Bookmark this location">
              <Icon name="star" />
            </button>
            <button className="icon-button" type="button" title="Rename selected object" aria-label="Rename selected object">
              <Icon name="pencil" />
            </button>
            <button
              className={`icon-button ${showFilter ? "active" : ""}`}
              type="button"
              title="Filter objects"
              aria-label="Filter objects"
              onClick={() => {
                // A closed filter must not keep hiding rows out of sight.
                if (showFilter) setFilter("");
                setShowFilter(!showFilter);
              }}
            >
              <Icon name="filter" />
            </button>
            <button className="icon-button" type="button" title="Refresh" aria-label="Refresh" onClick={refresh}>
              <Icon name="refresh" />
            </button>
          </div>
        </div>

        {error && (
          <div className="error-banner">
            <span>{error}</span>
            <button type="button" onClick={() => setError("")}>
              Dismiss
            </button>
          </div>
        )}

        {!accountId ? (
          <div className="browser-empty">
            <Icon name="bucket" />
            <h2>No storage accounts yet</h2>
            <p>Add an S3 account to start browsing buckets.</p>
            <button className="button primary" type="button" onClick={() => setDialog({})}>
              Add new account
            </button>
          </div>
        ) : !bucket ? (
          <div className="browser-empty">
            <Icon name="bucket" />
            <h2>No buckets</h2>
            <p>Create a bucket in this account to get started.</p>
            <button className="button primary" type="button" onClick={() => void createBucket()}>
              New bucket
            </button>
          </div>
        ) : (
          <>
            <div className="file-header">
              <div className="cell check-cell">
                <input
                  type="checkbox"
                  aria-label="Select all"
                  checked={entries.length > 0 && selectedKeys.size === entries.length}
                  onChange={(event) =>
                    setSelectedKeys(event.target.checked ? new Set(entries.map((entry) => entry.key)) : new Set())
                  }
                />
              </div>
              <button className="header-cell name-cell" type="button" onClick={() => sortBy("name")}>
                Name {sortKey === "name" && <Icon name={sortAscending ? "chevronUp" : "chevronDown"} />}
              </button>
              <button className="header-cell size-cell" type="button" onClick={() => sortBy("size")}>
                Size {sortKey === "size" && <Icon name={sortAscending ? "chevronUp" : "chevronDown"} />}
              </button>
              <div className="header-cell type-cell">Type</div>
              <button className="header-cell modified-cell" type="button" onClick={() => sortBy("modified")}>
                Last Modified {sortKey === "modified" && <Icon name={sortAscending ? "chevronUp" : "chevronDown"} />}
              </button>
              <button className="header-cell storage-cell" type="button" onClick={() => sortBy("storage")}>
                Storage Class {sortKey === "storage" && <Icon name={sortAscending ? "chevronUp" : "chevronDown"} />}
              </button>
            </div>

            <div className="file-scroll">
              {loadingObjects && !page ? (
                <div className="table-message">Loading objects…</div>
              ) : entries.length === 0 ? (
                <div className="table-message">{filter ? "No matching objects." : "This folder is empty."}</div>
              ) : (
                entries.map((entry) => {
                  const selected = selectedKeys.has(entry.key);
                  return (
                    <div
                      className={`file-row ${selected ? "selected" : ""}`}
                      key={`${entry.kind}:${entry.key}`}
                      role="row"
                      tabIndex={0}
                      // Only the checkbox (or Space) selects; a click on the
                      // row leaves the selection alone, a double-click opens.
                      onDoubleClick={() => openEntry(entry)}
                      onKeyDown={(event) => {
                        if (event.key === "Enter") openEntry(entry);
                        if (event.key === " ") {
                          event.preventDefault();
                          toggleSelected(entry.key);
                        }
                      }}
                    >
                      <div className="cell check-cell">
                        <input
                          type="checkbox"
                          aria-label={`Select ${entry.name}`}
                          checked={selected}
                          onClick={(event) => event.stopPropagation()}
                          onDoubleClick={(event) => event.stopPropagation()}
                          onChange={() => toggleSelected(entry.key)}
                        />
                      </div>
                      <div className="cell name-cell">
                        <span className={`row-icon ${entry.kind}`}>
                          <Icon name={entry.kind === "folder" ? "folder" : "file"} />
                        </span>
                        <span className="row-name">{entry.name}</span>
                      </div>
                      <div className="cell size-cell">{formatSize(entry.size)}</div>
                      <div className="cell type-cell">{objectType(entry)}</div>
                      <div className="cell modified-cell">{formatDate(entry.lastModified)}</div>
                      <div className="cell storage-cell">
                        {entry.storageClass || (entry.kind === "folder" ? "—" : "STANDARD")}
                      </div>
                    </div>
                  );
                })
              )}
            </div>

            <div className="browser-status">
              <span className={error ? "warning" : ""}>{error ? "Error" : loadingObjects ? "Loading…" : "Ready"}</span>
              {page?.nextToken && (
                <button className="link-button" type="button" onClick={() => void loadMore()} disabled={loadingObjects}>
                  Load more…
                </button>
              )}
              <span className="count-label">
                {entries.length} {entries.length === 1 ? "item" : "items"} ({formatSize(visibleTotalSize)})
                {selectedEntries.length > 0 && `, ${selectedEntries.length} selected`}
              </span>
            </div>

            <div className="action-bar">
              <button className="action-button upload" type="button" onClick={() => void uploadFiles()} disabled={busy}>
                <Icon name="upload" />
                Upload
              </button>
              <button
                className="action-button download"
                type="button"
                onClick={() => void downloadEntries(selectedEntries)}
                disabled={!selectedEntries.some((entry) => entry.kind === "object") || busy}
              >
                <Icon name="download" />
                Download
              </button>
              <button
                className="action-button copy"
                type="button"
                onClick={() => setTransferDialog("copy")}
                disabled={!selectedEntries.length || !activeAccount || busy}
              >
                <Icon name="copy" />
                Copy to…
              </button>
              <button
                className="action-button move"
                type="button"
                onClick={() => setTransferDialog("move")}
                disabled={!selectedEntries.length || !activeAccount || busy}
              >
                <Icon name="move" />
                Move to…
              </button>
              <button
                className="action-button open"
                type="button"
                onClick={() => selectedEntry && openEntry(selectedEntry)}
                disabled={!selectedEntry || busy}
              >
                <Icon name="open" />
                Open
              </button>
              <button
                className="action-button delete"
                type="button"
                onClick={() => void deleteEntries(selectedEntries)}
                disabled={!selectedEntries.length || busy}
              >
                <Icon name="trash" />
                Delete
              </button>
              <button className="action-button folder" type="button" onClick={() => void createFolder()} disabled={busy}>
                <Icon name="folderPlus" />
                New Folder
              </button>
              <button className="action-button refresh" type="button" onClick={refresh} disabled={busy}>
                <Icon name="refresh" />
                Refresh
              </button>
            </div>

            <div className="tab-bar">
              {TABS.map(([id, label]) => (
                <button
                  key={id}
                  type="button"
                  className={`tab ${tab === id ? "selected" : ""}`}
                  onClick={() => setTab(id)}
                >
                  {label}
                  {id === "tasks" && ` (${transfers.length})`}
                </button>
              ))}
            </div>

            <div className="inspector">
              {tab === "tasks" &&
                (transfers.length === 0 ? (
                  <div className="inspector-empty">No transfers in this session.</div>
                ) : (
                  <div className="transfer-table">
                    <div className="transfer-head">
                      <span>Task</span>
                      <span>Size</span>
                      <span>%</span>
                      <span>Progress</span>
                      <span>Status</span>
                      <span />
                    </div>
                    {transfers.map((task) => {
                      const percent = task.size > 0 ? Math.min(100, Math.round((task.transferred / task.size) * 100)) : 0;
                      const active = ["queued", "running", "paused"].includes(task.status);
                      return (
                        <div className="transfer-row" key={task.id}>
                          <span
                            className="transfer-name"
                            title={
                              task.kind === "copy"
                                ? `${task.bucket}/${task.key} → ${task.destinationBucket}/${task.destinationKey}`
                                : `${task.localPath} → ${task.bucket}/${task.key}`
                            }
                          >
                            <Icon name={task.kind === "copy" ? "copy" : task.kind === "upload" ? "upload" : "download"} />
                            {task.kind === "copy"
                              ? `${task.moveSource ? "Move" : "Copy"} ${task.key.split("/").pop()}`
                              : `${task.kind === "upload" ? "Upload" : "Download"} ${task.key.split("/").pop()}`}
                            <small>
                              {task.kind === "copy"
                                ? `${task.phase ?? "queued"}${task.multipart ? " · multipart" : ""}`
                                : task.multipart
                                  ? "multipart"
                                  : "single"}
                            </small>
                          </span>
                          <span>{formatSize(task.size)}</span>
                          <span>{percent}%</span>
                          <span className="transfer-progress-track">
                            <span style={{ width: `${percent}%` }} />
                          </span>
                          <span className={`transfer-status ${task.status}`} title={task.error ?? ""}>
                            {task.status}
                          </span>
                          <span className="transfer-row-actions">
                            {task.status === "running" || task.status === "queued" ? (
                              <button type="button" onClick={() => void pauseTransfer(task.id)}>Pause</button>
                            ) : task.status === "paused" ? (
                              <button type="button" onClick={() => void resumeTransfer(task.id)}>Resume</button>
                            ) : null}
                            {active && (
                              <button type="button" onClick={() => void cancelTransfer(task.id)}>Cancel</button>
                            )}
                            {(task.status === "failed" || task.status === "cancelled") && (
                              <button type="button" onClick={() => void retryTransfer(task.id)}>Retry</button>
                            )}
                          </span>
                        </div>
                      );
                    })}
                  </div>
                ))}
              {tab === "permissions" && (
                <div className="inspector-empty">Select an object to view its permissions.</div>
              )}
              {tab === "headers" && (
                <div className="inspector-details">
                  {selectedEntry
                    ? [
                        ["Key", selectedEntry.key],
                        ["Size", formatSize(selectedEntry.size)],
                        ["Type", objectType(selectedEntry)],
                        ["Last Modified", formatDate(selectedEntry.lastModified)],
                        ["ETag", selectedEntry.eTag ?? "—"],
                        ["Storage Class", selectedEntry.storageClass ?? "—"],
                      ].map(([key, value]) => (
                        <div className="detail-row" key={key}>
                          <span>{key}</span>
                          <code>{value}</code>
                        </div>
                      ))
                    : "Select an object to inspect its headers."}
                </div>
              )}
              {(tab === "tags" || tab === "versions") && (
                <div className="inspector-empty">
                  {tab === "tags" ? "No tags loaded for this object." : "No versions loaded for this object."}
                </div>
              )}
              {tab === "properties" && (
                <div className="inspector-details">
                  {selectedEntry
                    ? [
                        ["Name", selectedEntry.name],
                        ["Kind", selectedEntry.kind === "folder" ? "Folder" : "Object"],
                        ["Storage Class", selectedEntry.storageClass ?? "—"],
                        ["Bucket", bucket],
                      ].map(([key, value]) => (
                        <div className="detail-row" key={key}>
                          <span>{key}</span>
                          <code>{value}</code>
                        </div>
                      ))
                    : "Select an object to inspect its properties."}
                </div>
              )}
              {tab === "preview" && <div className="inspector-empty">Preview is not available in this preview build.</div>}
              {tab === "events" && <div className="inspector-empty">No events for this object.</div>}
            </div>
          </>
        )}
      </main>

      <footer className="transfer-footer">
        <div className="transfer-counts">
          <button type="button" className="transfer-filter">Running ({transferCounts.running})</button>
          <button type="button" className="transfer-filter">Queued ({transferCounts.queued})</button>
          <button type="button" className="transfer-filter">Stopped ({transferCounts.paused})</button>
          <button type="button" className="transfer-filter">Failed ({transferCounts.failed})</button>
        </div>
        <span className="transfer-summary">
          All ({transfers.length}) · {formatSize(transferBytes)} / {formatSize(transferTotal)}
          {transferCounts.completed > 0 ? ` · ${transferCounts.completed} complete` : ""}
        </span>
        <div className="transfer-actions">
          <button type="button" onClick={() => void startAll()} disabled={transferCounts.paused === 0}>
            <Icon name="play" /> Start All
          </button>
          <button
            type="button"
            onClick={() => void stopAll()}
            disabled={transferCounts.running + transferCounts.queued === 0}
          >
            <Icon name="stop" /> Stop All
          </button>
          <button
            type="button"
            onClick={() => void cancelAll()}
            disabled={transferCounts.running + transferCounts.queued + transferCounts.paused === 0}
          >
            <Icon name="cancel" /> Cancel All
          </button>
        </div>
      </footer>

      {dialog && (
        <AccountDialog
          account={dialog.account}
          onClose={() => setDialog(null)}
          onSaved={(saved) => {
            setDialog(null);
            void loadAccounts().then(() => setAccountId(saved.id));
          }}
          onRemove={(removed) => void removeAccount(removed)}
        />
      )}
      {transferDialog && activeAccount && bucket && (
        <CrossAccountDialog
          sourceAccount={activeAccount}
          sourceBucket={bucket}
          sourcePrefix={prefix}
          selected={selectedEntries}
          accounts={accounts}
          mode={transferDialog}
          onClose={() => setTransferDialog(null)}
          onQueued={(tasks) => {
            setTransferDialog(null);
            setSelectedKeys(new Set());
            setTransfers((current) => {
              const next = current.filter((task) => !tasks.some((queued) => queued.id === task.id));
              return [...next, ...tasks].sort((left, right) => right.createdAt - left.createdAt);
            });
            setTab("tasks");
          }}
        />
      )}
    </div>
  );
}
