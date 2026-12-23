//! End-to-end tests for the backend against `scripts/fake_s3.py`: the real
//! AWS SDK, s3.rs, the transfer runners and the Tauri commands, driven through
//! Tauri's mock runtime instead of a window.
//!
//! Run with `scripts/run-windows-backend-e2e.sh`, which starts two fake
//! servers and sets BM_E2E_ENDPOINT and BM_E2E_ENDPOINT2. Plain `cargo test`
//! skips these tests (they are `#[ignore]`d).
//!
//! Accounts and secrets live in memory and every store writes to a temporary
//! folder, so the OS credential store and the real app data are never used.
//! The tests share the fake servers and reset them, so they run one at a time.

use crate::accounts::{Account, AccountInput, AccountStore};
use crate::logging::{LogFilter, LogStore};
use crate::metrics::MetricsStore;
use crate::transfer::{TransferManager, TransferTask};
use crate::{s3, AppState, AppearanceMode, CopyItem, DateFormat};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::test::{mock_builder, mock_context, noop_assets, MockRuntime};
use tauri::{App, AppHandle, Listener, Manager, State};

const MIB: usize = 1024 * 1024;
/// The transfer engine's multipart part size.
const PART: u64 = 8 * 1024 * 1024;
/// Over the 16 MiB multipart threshold: three parts (8 + 8 + 1 MiB + 3 B).
const LARGE: usize = 17 * MIB + 3;
const WAIT: Duration = Duration::from_secs(90);

const PRIMARY: &str = "primary";
const SECONDARY: &str = "secondary";
/// Another saved account for the same storage and keys as PRIMARY.
const ALIAS: &str = "primary-alias";
const REJECTED: &str = "rejected";
const DOWN: &str = "down";

static SERIAL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn secret_for(id: &str) -> String {
    format!("e2e-secret-{id}-never-logged")
}

fn account(id: &str, access_key: &str, endpoint: &str) -> Account {
    Account {
        id: id.into(),
        name: format!("E2E {id}"),
        access_key_id: access_key.into(),
        region: "us-east-1".into(),
        endpoint: Some(endpoint.into()),
        bucket: None,
        path_style: true,
    }
}

fn endpoint(variable: &str) -> String {
    std::env::var(variable).unwrap_or_else(|_| {
        panic!("{variable} is not set; run scripts/run-windows-backend-e2e.sh")
    })
}

/// An endpoint with nothing listening on it.
fn closed_endpoint() -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    format!("http://127.0.0.1:{port}")
}

fn pattern(len: usize, seed: u8) -> Vec<u8> {
    (0..len).map(|i| ((i % 251) as u8).wrapping_add(seed)).collect()
}

async fn fake_get(endpoint: &str, path: &str) -> String {
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    let response = client
        .get(format!("{endpoint}/{path}"))
        .send()
        .await
        .unwrap_or_else(|error| panic!("fake S3 at {endpoint} is not reachable: {error}"));
    response.text().await.unwrap()
}

async fn fake_json(endpoint: &str, path: &str) -> HashMap<String, u64> {
    serde_json::from_str(&fake_get(endpoint, path).await).unwrap()
}

/// Object sizes stored in the "alpha" bucket of a fake server.
async fn objects(endpoint: &str) -> HashMap<String, u64> {
    objects_in(endpoint, "alpha").await
}

/// Object sizes stored in one bucket of a fake server.
async fn objects_in(endpoint: &str, bucket: &str) -> HashMap<String, u64> {
    fake_json(endpoint, &format!("__objects?bucket={bucket}")).await
}

/// Request counters on a fake server since the test started.
async fn stat(endpoint: &str, name: &str) -> u64 {
    fake_json(endpoint, "__stats")
        .await
        .get(name)
        .copied()
        .unwrap_or_default()
}

fn object_item(key: &str, size: u64) -> CopyItem {
    CopyItem {
        key: key.into(),
        name: key.rsplit('/').next().unwrap().into(),
        kind: "object".into(),
        size: Some(size as i64),
        e_tag: None,
    }
}

fn folder_item(key: &str) -> CopyItem {
    CopyItem {
        key: key.into(),
        name: key.trim_end_matches('/').rsplit('/').next().unwrap().into(),
        kind: "folder".into(),
        size: None,
        e_tag: None,
    }
}

struct Harness {
    app: App<MockRuntime>,
    dir: PathBuf,
    primary: String,
    secondary: String,
    events: Arc<Mutex<Vec<TransferTask>>>,
    _serial: tokio::sync::MutexGuard<'static, ()>,
}

impl Drop for Harness {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

async fn harness(name: &str) -> Harness {
    let serial = SERIAL.lock().await;
    let primary = endpoint("BM_E2E_ENDPOINT");
    let secondary = endpoint("BM_E2E_ENDPOINT2");
    for server in [&primary, &secondary] {
        fake_get(server, "__reset").await;
    }
    let dir = std::env::temp_dir().join(format!("bm-e2e-{name}-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();

    let accounts = [
        account(PRIMARY, "e2e-primary-key", &primary),
        account(SECONDARY, "e2e-secondary-key", &secondary),
        account(ALIAS, "e2e-primary-key", &primary),
        account(REJECTED, "E2E-REJECTED-KEY", &primary),
        account(DOWN, "e2e-down-key", &closed_endpoint()),
    ];
    let store = AccountStore::in_memory(
        dir.join("accounts.json"),
        accounts
            .into_iter()
            .map(|account| {
                let secret = secret_for(&account.id);
                (account, secret)
            })
            .collect(),
    );
    let state = AppState {
        store,
        transfers: Arc::new(TransferManager::at_path(dir.join("transfers.json"))),
        logs: Arc::new(LogStore::in_dir(&dir)),
        metrics: Arc::new(MetricsStore::at_path(dir.join("metrics.json"))),
        appearance: Mutex::new(AppearanceMode::System),
        menu_items: Mutex::new(None),
        date_format: Mutex::new(DateFormat::MonthFirst12h),
        date_format_items: Mutex::new(Vec::new()),
        auto_update_check: Mutex::new(false),
        auto_update_item: Mutex::new(None),
        logs_tab: Mutex::new(None),
    };
    let app = mock_builder()
        .manage(state)
        .build(mock_context(noop_assets()))
        .expect("mock app builds");
    let events = Arc::new(Mutex::new(Vec::new()));
    {
        let events = Arc::clone(&events);
        app.listen_any("transfer-updated", move |event| {
            let task: TransferTask =
                serde_json::from_str(event.payload()).expect("transfer event is a task");
            events.lock().unwrap().push(task);
        });
    }
    Harness {
        app,
        dir,
        primary,
        secondary,
        events,
        _serial: serial,
    }
}

impl Harness {
    fn handle(&self) -> AppHandle<MockRuntime> {
        self.app.handle().clone()
    }

    fn state(&self) -> State<'_, AppState> {
        self.app.state::<AppState>()
    }

    fn credentials(&self, id: &str) -> (Account, String) {
        let state = self.state();
        (state.store.get(id).unwrap(), state.store.secret(id).unwrap())
    }

    fn file(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let path = self.dir.join("local").join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, bytes).unwrap();
        path
    }

    /// Stores an object directly, as test setup.
    async fn put(&self, account_id: &str, bucket: &str, key: &str, bytes: &[u8]) {
        let (account, secret) = self.credentials(account_id);
        s3::client_for_bucket(&account, &secret, bucket)
            .await
            .put_object()
            .bucket(bucket)
            .key(key)
            .body(bytes.to_vec().into())
            .send()
            .await
            .map_err(|error| s3::s3_error(&error))
            .expect("setup PutObject");
    }

    /// Reads an object through the download command.
    async fn read(&self, account_id: &str, bucket: &str, key: &str) -> Vec<u8> {
        let destination = self
            .dir
            .join("readback")
            .join(uuid::Uuid::new_v4().to_string());
        let task = self.download(account_id, bucket, key, &destination, 0).await;
        assert_eq!(task.status, "completed", "read back {key}: {:?}", task.error);
        std::fs::read(destination).unwrap()
    }

    async fn upload(&self, account_id: &str, bucket: &str, key: &str, path: &Path) -> TransferTask {
        let task = crate::enqueue_upload(
            self.handle(),
            self.state(),
            account_id.into(),
            bucket.into(),
            key.into(),
            path.to_string_lossy().into(),
        )
        .expect("upload is queued");
        self.finished(&task.id).await
    }

    async fn download(
        &self,
        account_id: &str,
        bucket: &str,
        key: &str,
        destination: &Path,
        size: u64,
    ) -> TransferTask {
        let task = crate::enqueue_download(
            self.handle(),
            self.state(),
            account_id.into(),
            bucket.into(),
            key.into(),
            destination.to_string_lossy().into(),
            size,
        )
        .expect("download is queued");
        self.finished(&task.id).await
    }

    async fn transfer(
        &self,
        source: (&str, &str, &str),
        destination: (&str, &str, &str),
        items: Vec<CopyItem>,
        move_source: bool,
    ) -> Result<Vec<TransferTask>, String> {
        crate::start_cross_account_transfer(
            self.handle(),
            self.state(),
            source.0.into(),
            source.1.into(),
            source.2.into(),
            destination.0.into(),
            destination.1.into(),
            destination.2.into(),
            items,
            move_source,
        )
        .await
    }

    /// Runs a copy or move and waits for every task it queued.
    async fn transfer_all(
        &self,
        source: (&str, &str, &str),
        destination: (&str, &str, &str),
        items: Vec<CopyItem>,
        move_source: bool,
    ) -> Vec<TransferTask> {
        let queued = self
            .transfer(source, destination, items, move_source)
            .await
            .expect("transfer is queued");
        let mut done = Vec::new();
        for task in queued {
            done.push(self.finished(&task.id).await);
        }
        done
    }

    /// Waits for a task to match `condition`. Polls the manager: the runners
    /// update it as they go, and there is no completion signal to await.
    async fn wait_until(&self, id: &str, what: &str, condition: impl Fn(&TransferTask) -> bool) -> TransferTask {
        let started = Instant::now();
        loop {
            let task = self.state().transfers.get(id).expect("task exists");
            if condition(&task) {
                return task;
            }
            assert!(
                started.elapsed() < WAIT,
                "timed out waiting for {what}; task is {task:?}"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Waits until the task settled and its runner has exited.
    async fn finished(&self, id: &str) -> TransferTask {
        let transfers = Arc::clone(&self.state().transfers);
        self.wait_until(id, "the transfer to finish", |task| {
            matches!(task.status.as_str(), "completed" | "failed" | "cancelled" | "paused")
                && !transfers.is_running(id)
        })
        .await
    }

    /// Statuses the task reported after it first reported `status`.
    fn statuses_after(&self, id: &str, status: &str) -> Vec<String> {
        let statuses: Vec<_> = self.events_for(id).into_iter().map(|task| task.status).collect();
        let first = statuses.iter().position(|seen| seen == status).expect("status was reported");
        statuses[first..].to_vec()
    }

    fn events_for(&self, id: &str) -> Vec<TransferTask> {
        self.events
            .lock()
            .unwrap()
            .iter()
            .filter(|task| task.id == id)
            .cloned()
            .collect()
    }

    fn assert_no_temp_files(&self, folder: &Path) {
        let leftovers: Vec<_> = std::fs::read_dir(folder)
            .map(|entries| {
                entries
                    .filter_map(Result::ok)
                    .map(|entry| entry.file_name().to_string_lossy().to_string())
                    .filter(|name| name.ends_with(".bucket-manager-part"))
                    .collect()
            })
            .unwrap_or_default();
        assert!(leftovers.is_empty(), "partial files left behind: {leftovers:?}");
    }
}

fn names(page: &s3::ListPage) -> Vec<(String, String)> {
    page.entries
        .iter()
        .map(|entry| (entry.kind.clone(), entry.name.clone()))
        .collect()
}

fn pair(kind: &str, name: &str) -> (String, String) {
    (kind.to_string(), name.to_string())
}

// MARK: Buckets and connection

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn buckets_and_connection() {
    let h = harness("buckets").await;

    let buckets = crate::list_buckets(h.state(), PRIMARY.into()).await.unwrap();
    let buckets: Vec<_> = buckets.iter().map(|bucket| bucket.name.as_str()).collect();
    assert_eq!(buckets, ["alpha", "beta", "denied", "fast", "slow"]);
    assert_eq!(
        crate::test_connection(h.state(), PRIMARY.into()).await.unwrap(),
        "Connected. 5 bucket(s) visible."
    );

    // An account pinned to one bucket lists just that bucket, without asking
    // the server, and tests the connection against it.
    let saved = crate::save_account(
        h.state(),
        AccountInput {
            id: None,
            name: "Pinned".into(),
            access_key_id: "e2e-pinned-key".into(),
            secret_access_key: Some(secret_for("pinned")),
            region: "us-east-1".into(),
            endpoint: Some(format!("{}/", h.primary)),
            bucket: Some(" alpha ".into()),
            path_style: true,
        },
    )
    .unwrap();
    assert_eq!(saved.endpoint.as_deref(), Some(h.primary.as_str()), "endpoint is trimmed");
    let before = stat(&h.primary, "listBuckets").await;
    let pinned = crate::list_buckets(h.state(), saved.id.clone()).await.unwrap();
    assert_eq!(pinned.len(), 1);
    assert_eq!(pinned[0].name, "alpha");
    assert_eq!(stat(&h.primary, "listBuckets").await, before, "no ListBuckets request");
    assert_eq!(
        crate::test_connection(h.state(), saved.id.clone()).await.unwrap(),
        "Connected to bucket alpha."
    );
    crate::delete_account(h.handle(), h.state(), saved.id.clone()).unwrap();
    assert_eq!(
        crate::list_buckets(h.state(), saved.id).await.unwrap_err(),
        "Account not found."
    );

    // Create and delete reach the server.
    assert_eq!(
        crate::create_bucket(h.state(), PRIMARY.into(), " ".into()).await.unwrap_err(),
        "A bucket name is required."
    );
    crate::create_bucket(h.state(), PRIMARY.into(), "e2e-new".into()).await.unwrap();
    crate::delete_bucket(h.state(), PRIMARY.into(), "e2e-new".into()).await.unwrap();
    assert_eq!(stat(&h.primary, "put").await, 1, "CreateBucket sent");
    assert_eq!(stat(&h.primary, "delete").await, 1, "DeleteBucket sent");
}

// MARK: Listing

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn listing_with_prefixes_and_folder_markers() {
    let h = harness("listing").await;
    let list = |prefix: &str| crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), prefix.into(), None);

    let root = list("").await.unwrap();
    assert_eq!(root.prefix, "");
    assert!(root.next_token.is_none());
    let first_object = root.entries.iter().position(|entry| entry.kind == "object").unwrap();
    assert!(
        root.entries[..first_object].iter().all(|entry| entry.kind == "folder")
            && root.entries[first_object..].iter().all(|entry| entry.kind == "object"),
        "folders sort before objects: {:?}",
        names(&root)
    );
    let folders: Vec<_> = root.entries[..first_object].iter().map(|entry| entry.key.as_str()).collect();
    assert_eq!(
        folders,
        ["deniedfolder/", "emptyfolder/", "marker/", "paged/", "photos/", "slowfolder/"]
    );
    let readme = root.entries.iter().find(|entry| entry.key == "readme.txt").unwrap();
    assert_eq!((readme.name.as_str(), readme.size), ("readme.txt", Some(12)));
    assert_eq!(readme.e_tag.as_deref(), Some("\"etag1\""));
    assert_eq!(readme.storage_class.as_deref(), Some("STANDARD"));
    assert!(readme.last_modified.is_some());

    // Prefixes are normalised: a leading slash or missing trailing slash
    // lists the same folder.
    for prefix in ["photos", "/photos/", "photos/"] {
        let page = list(prefix).await.unwrap();
        assert_eq!(page.prefix, "photos/");
        assert_eq!(names(&page), [pair("folder", "2026"), pair("object", "a.jpg")]);
        assert_eq!(page.entries[0].key, "photos/2026/");
        assert_eq!(page.entries[1].key, "photos/a.jpg");
    }

    // A created folder is a zero-byte marker the folder itself hides.
    crate::create_folder(h.state(), PRIMARY.into(), "alpha".into(), "e2e-list/new".into())
        .await
        .unwrap();
    assert_eq!(objects(&h.primary).await.get("e2e-list/new/"), Some(&0));
    h.put(PRIMARY, "alpha", "e2e-list/new/B.txt", b"bb").await;
    h.put(PRIMARY, "alpha", "e2e-list/new/a.txt", b"a").await;
    let page = list("e2e-list/new").await.unwrap();
    assert_eq!(
        names(&page),
        [pair("object", "a.txt"), pair("object", "B.txt")],
        "the marker is hidden and names sort case-insensitively"
    );
    assert_eq!(page.entries[1].size, Some(2));
    let parent = list("e2e-list").await.unwrap();
    assert_eq!(names(&parent), [pair("folder", "new")], "the parent lists it as a folder");
    assert_eq!(parent.entries[0].key, "e2e-list/new/");

    assert_eq!(
        crate::list_objects(h.state(), PRIMARY.into(), " ".into(), "".into(), None)
            .await
            .unwrap_err(),
        "A bucket is required."
    );
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn recursive_listing_follows_continuation_tokens() {
    let h = harness("pagination").await;
    let (account, secret) = h.credentials(PRIMARY);
    let all = s3::list_all_objects(&account, &secret, "alpha", "paged/").await.unwrap();
    let keys: Vec<_> = all.iter().map(|entry| entry.key.as_str()).collect();
    assert_eq!(keys, ["paged/1.txt", "paged/2.txt", "paged/3.txt", "paged/4.txt", "paged/5.txt"]);
    assert_eq!(all[4].size, Some(50));
    assert_eq!(stat(&h.primary, "list").await, 3, "two items per page, three pages");

    // A recursive delete walks every page too.
    crate::delete_object(h.state(), PRIMARY.into(), "alpha".into(), "paged/".into())
        .await
        .unwrap();
    assert_eq!(stat(&h.primary, "list").await, 6);
    assert_eq!(stat(&h.primary, "delete").await, 5, "one delete per paged object");
}

// MARK: Upload and download

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn small_upload_and_download_round_trip() {
    let h = harness("small").await;
    let bytes = pattern(12_345, 7);
    let path = h.file("notes.txt", &bytes);

    let task = h.upload(PRIMARY, "alpha", "e2e-small/notes.txt", &path).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert!(!task.multipart);
    assert_eq!((task.size, task.transferred), (12_345, 12_345));
    assert_eq!(stat(&h.primary, "put").await, 1);
    assert_eq!(stat(&h.primary, "createMultipart").await, 0);
    let statuses: Vec<_> = h.events_for(&task.id).iter().map(|task| task.status.clone()).collect();
    assert_eq!(statuses.first().map(String::as_str), Some("queued"));
    assert!(statuses.iter().any(|status| status == "running"));
    assert_eq!(statuses.last().map(String::as_str), Some("completed"));

    let page = crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "e2e-small/".into(), None)
        .await
        .unwrap();
    assert_eq!(names(&page), [pair("object", "notes.txt")]);
    assert_eq!(page.entries[0].size, Some(12_345));
    let (account, secret) = h.credentials(PRIMARY);
    let details = s3::object_details(&account, &secret, "alpha", "e2e-small/notes.txt").await.unwrap();
    assert_eq!(details.content_type.as_deref(), Some("text/plain"), "type guessed from the file name");

    // Downloads create missing folders and leave no partial file behind.
    let folder = h.dir.join("downloads").join("nested");
    let destination = folder.join("notes.txt");
    let task = h.download(PRIMARY, "alpha", "e2e-small/notes.txt", &destination, 12_345).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert_eq!(task.transferred, 12_345);
    assert_eq!(std::fs::read(&destination).unwrap(), bytes);
    h.assert_no_temp_files(&folder);

    // An empty file uploads too.
    let empty = h.file("empty.bin", b"");
    let task = h.upload(PRIMARY, "alpha", "e2e-small/empty.bin", &empty).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert_eq!(objects(&h.primary).await.get("e2e-small/empty.bin"), Some(&0));
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn multipart_upload_reports_progress_and_reassembles() {
    let h = harness("multipart").await;
    let bytes = pattern(LARGE, 3);
    let path = h.file("large.bin", &bytes);

    let task = h.upload(PRIMARY, "alpha", "e2e-multipart/large.bin", &path).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert!(task.multipart);
    assert_eq!(task.upload_id, None, "a finished upload forgets its id");
    assert_eq!(stat(&h.primary, "createMultipart").await, 1);
    assert_eq!(stat(&h.primary, "uploadPart").await, 3);
    assert_eq!(stat(&h.primary, "completeMultipart").await, 1);
    assert_eq!(stat(&h.primary, "abortMultipart").await, 0);

    // Progress moves forward part by part.
    let mut progress: Vec<u64> = h.events_for(&task.id).iter().map(|task| task.transferred).collect();
    assert!(progress.windows(2).all(|pair| pair[0] <= pair[1]), "progress never goes back: {progress:?}");
    progress.dedup();
    assert_eq!(progress, [0, PART, 2 * PART, LARGE as u64]);
    assert!(
        h.events_for(&task.id).iter().any(|task| task.upload_id.is_some()),
        "the upload id is recorded while parts are sent"
    );

    // Exactly 16 MiB stays a single PUT; one byte more is multipart.
    let at_threshold = h.file("sixteen.bin", &pattern(16 * MIB, 1));
    let task = h.upload(PRIMARY, "alpha", "e2e-multipart/sixteen.bin", &at_threshold).await;
    assert_eq!((task.status.as_str(), task.multipart), ("completed", false));

    assert_eq!(h.read(PRIMARY, "alpha", "e2e-multipart/large.bin").await, bytes);
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn failed_multipart_upload_aborts_and_retries() {
    let h = harness("multipart-fail").await;
    let bytes = pattern(LARGE, 9);
    let path = h.file("retry.bin", &bytes);

    // The fake fails part 2 of every upload under fail/.
    let task = h.upload(PRIMARY, "alpha", "fail/e2e-retry.bin", &path).await;
    assert_eq!(task.status, "failed");
    let error = task.error.clone().unwrap();
    assert!(error.contains("BadDigest") && error.contains("HTTP 400"), "readable error: {error}");
    assert_eq!(task.upload_id, None, "the failed upload was aborted");
    assert_eq!(stat(&h.primary, "failPart").await, 1);
    assert_eq!(stat(&h.primary, "abortMultipart").await, 1);
    assert_eq!(stat(&h.primary, "completeMultipart").await, 0);
    assert!(!objects(&h.primary).await.contains_key("fail/e2e-retry.bin"));

    // An upload that failed on bad credentials succeeds on retry once the
    // account is fixed.
    let input = |access_key: &str, secret: Option<String>| AccountInput {
        id: Some("fixable".into()),
        name: "Fixable".into(),
        access_key_id: access_key.into(),
        secret_access_key: secret,
        region: "us-east-1".into(),
        endpoint: Some(h.primary.clone()),
        bucket: None,
        path_style: true,
    };
    crate::save_account(h.state(), input("E2E-REJECTED-KEY", Some(secret_for("fixable")))).unwrap();
    let task = h.upload("fixable", "alpha", "e2e-retry/large.bin", &path).await;
    assert_eq!(task.status, "failed");
    assert!(task.error.as_deref().unwrap().starts_with("InvalidAccessKeyId"), "{:?}", task.error);
    crate::save_account(h.state(), input("e2e-fixed-key", None)).unwrap();
    assert_eq!(h.state().store.secret("fixable").unwrap(), secret_for("fixable"), "the secret is kept");

    crate::retry_transfer(h.handle(), h.state(), task.id.clone()).await.unwrap();
    let task = h.finished(&task.id).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert_eq!(task.error, None);
    assert_eq!(task.transferred, LARGE as u64);
    assert_eq!(objects(&h.primary).await.get("e2e-retry/large.bin"), Some(&(LARGE as u64)));
    assert_eq!(h.read(PRIMARY, "alpha", "e2e-retry/large.bin").await, bytes);
}

// MARK: Cancel and pause

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn cancelled_multipart_upload_aborts_its_parts() {
    let h = harness("cancel-upload").await;
    let path = h.file("cancel.bin", &pattern(LARGE, 5));

    // The fake answers part 1 quickly and holds later parts for seconds.
    let task = crate::enqueue_upload(
        h.handle(),
        h.state(),
        PRIMARY.into(),
        "alpha".into(),
        "large-cancel/e2e.bin".into(),
        path.to_string_lossy().into(),
    )
    .unwrap();
    h.wait_until(&task.id, "the first part", |task| task.transferred >= PART).await;
    crate::cancel_transfer(h.handle(), h.state(), task.id.clone());
    assert_eq!(h.state().transfers.get(&task.id).unwrap().status, "cancelled", "shown at once");

    let task = h.finished(&task.id).await;
    assert_eq!(task.status, "cancelled");
    assert_eq!(task.upload_id, None);
    assert_eq!(stat(&h.primary, "abortMultipart").await, 1);
    assert_eq!(stat(&h.primary, "completeMultipart").await, 0);
    assert!(stat(&h.primary, "uploadPart").await < 3, "remaining parts are not sent");
    assert!(!objects(&h.primary).await.contains_key("large-cancel/e2e.bin"));
    assert!(
        h.statuses_after(&task.id, "cancelled").iter().all(|status| status == "cancelled"),
        "the part in flight does not flip the task back to running: {:?}",
        h.statuses_after(&task.id, "cancelled")
    );
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn paused_multipart_upload_resumes_from_the_start() {
    let h = harness("pause-upload").await;
    let bytes = pattern(LARGE, 11);
    let path = h.file("pause.bin", &bytes);

    let task = crate::enqueue_upload(
        h.handle(),
        h.state(),
        PRIMARY.into(),
        "alpha".into(),
        "large-cancel/e2e-pause.bin".into(),
        path.to_string_lossy().into(),
    )
    .unwrap();
    h.wait_until(&task.id, "the first part", |task| task.transferred >= PART).await;
    crate::pause_transfer(h.handle(), h.state(), task.id.clone());
    let paused = h.finished(&task.id).await;
    assert_eq!(paused.status, "paused");
    assert_eq!(paused.error, None, "a pause is not an error");
    assert_eq!(paused.upload_id, None, "parts are not kept while paused");
    assert_eq!(stat(&h.primary, "abortMultipart").await, 1);
    let while_paused = h.statuses_after(&task.id, "paused");
    assert!(
        while_paused.iter().all(|status| status == "paused"),
        "the part in flight does not flip the task back to running: {while_paused:?}"
    );

    crate::resume_transfer(h.handle(), h.state(), task.id.clone()).await.unwrap();
    let task = h.finished(&task.id).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert_eq!(stat(&h.primary, "createMultipart").await, 2);
    assert_eq!(stat(&h.primary, "completeMultipart").await, 1);
    assert_eq!(objects(&h.primary).await.get("large-cancel/e2e-pause.bin"), Some(&(LARGE as u64)));
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn cancelled_download_leaves_no_file() {
    let h = harness("cancel-download").await;
    // The fake delays GETs under slowcopy/ by half a second.
    h.put(PRIMARY, "alpha", "slowcopy/e2e.bin", &pattern(4096, 1)).await;
    let folder = h.dir.join("cancelled");
    let destination = folder.join("e2e.bin");
    let task = crate::enqueue_download(
        h.handle(),
        h.state(),
        PRIMARY.into(),
        "alpha".into(),
        "slowcopy/e2e.bin".into(),
        destination.to_string_lossy().into(),
        4096,
    )
    .unwrap();
    h.wait_until(&task.id, "the download to start", |task| task.status == "running").await;
    crate::cancel_transfer(h.handle(), h.state(), task.id.clone());
    let task = h.finished(&task.id).await;
    assert_eq!(task.status, "cancelled");
    assert!(!destination.exists(), "no file at the destination");
    h.assert_no_temp_files(&folder);
}

// MARK: Delete

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn deletes_objects_and_folders() {
    let h = harness("delete").await;
    for key in [
        "e2e-del/one.txt",
        "e2e-del/two.txt",
        "e2e-del/three.txt",
        "e2e-del/f/a.txt",
        "e2e-del/f/sub/b.txt",
        "e2e-del/f2/kept.txt",
        "e2e-del/f.txt",
        "e2e-del/m/child.txt",
    ] {
        h.put(PRIMARY, "alpha", key, b"x").await;
    }
    for folder in ["e2e-del/f/", "e2e-del/m/"] {
        crate::create_folder(h.state(), PRIMARY.into(), "alpha".into(), folder.into())
            .await
            .unwrap();
    }
    let delete = |key: &str| crate::delete_object(h.state(), PRIMARY.into(), "alpha".into(), key.into());

    delete("e2e-del/one.txt").await.unwrap();
    assert!(!objects(&h.primary).await.contains_key("e2e-del/one.txt"));

    for key in ["e2e-del/two.txt", "e2e-del/three.txt"] {
        delete(key).await.unwrap();
    }

    // A folder delete removes everything below it, marker included, and
    // nothing that only shares the prefix text.
    delete("e2e-del/f/").await.unwrap();

    // Deleting exactly a marker keeps the objects below it.
    let (account, secret) = h.credentials(PRIMARY);
    s3::delete_exact_object(&account, &secret, "alpha", "e2e-del/m/").await.unwrap();

    let mut left: Vec<_> = objects(&h.primary).await.into_keys().collect();
    left.sort();
    assert_eq!(left, ["e2e-del/f.txt", "e2e-del/f2/kept.txt", "e2e-del/m/child.txt"]);
    let page = crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "e2e-del/".into(), None)
        .await
        .unwrap();
    assert_eq!(names(&page), [pair("folder", "f2"), pair("folder", "m"), pair("object", "f.txt")]);
}

// MARK: Copy and move

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn copy_and_move_within_one_account() {
    let h = harness("same-account").await;
    let body = pattern(3000, 2);
    h.put(PRIMARY, "alpha", "e2e-cp/src.txt", &body).await;

    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-cp/"),
            (PRIMARY, "alpha", "e2e-cp/copies"),
            vec![object_item("e2e-cp/src.txt", 3000)],
            false,
        )
        .await;
    assert_eq!(done.len(), 1);
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(done[0].destination_key.as_deref(), Some("e2e-cp/copies/src.txt"));
    assert_eq!(done[0].phase.as_deref(), Some("complete"));
    assert_eq!(h.read(PRIMARY, "alpha", "e2e-cp/copies/src.txt").await, body);
    assert!(objects(&h.primary).await.contains_key("e2e-cp/src.txt"), "a copy keeps the source");
    assert!(!Path::new(&done[0].local_path).exists(), "the staging file is removed");

    // To another bucket of the same account.
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-cp/"),
            (PRIMARY, "beta", "e2e-cp-beta/"),
            vec![object_item("e2e-cp/src.txt", 3000)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(h.read(PRIMARY, "beta", "e2e-cp-beta/src.txt").await, body);
    assert_eq!(objects_in(&h.primary, "beta").await.get("e2e-cp-beta/src.txt"), Some(&3000));
    assert!(
        !objects(&h.primary).await.contains_key("e2e-cp-beta/src.txt"),
        "written to the destination bucket, not the source one"
    );

    // A move deletes the source once the destination is verified.
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-cp/"),
            (PRIMARY, "alpha", "e2e-cp/moved/"),
            vec![object_item("e2e-cp/src.txt", 3000)],
            true,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    let stored = objects(&h.primary).await;
    assert!(!stored.contains_key("e2e-cp/src.txt"), "a move removes the source");
    assert_eq!(stored.get("e2e-cp/moved/src.txt"), Some(&3000));

    // Folders copy recursively, keeping their name and nested paths.
    h.put(PRIMARY, "alpha", "e2e-cp/folder/a.txt", b"a").await;
    h.put(PRIMARY, "alpha", "e2e-cp/folder/sub/b.txt", b"bb").await;
    crate::create_folder(h.state(), PRIMARY.into(), "alpha".into(), "e2e-cp/folder/".into())
        .await
        .unwrap();
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-cp/"),
            (PRIMARY, "alpha", "e2e-cp/dup/"),
            vec![folder_item("e2e-cp/folder/")],
            false,
        )
        .await;
    let mut keys: Vec<_> = done.iter().map(|task| task.destination_key.clone().unwrap()).collect();
    keys.sort();
    assert_eq!(keys, ["e2e-cp/dup/folder/a.txt", "e2e-cp/dup/folder/sub/b.txt"]);
    assert!(done.iter().all(|task| task.status == "completed"), "{done:?}");
    assert_eq!(h.read(PRIMARY, "alpha", "e2e-cp/dup/folder/sub/b.txt").await, b"bb");
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn copy_and_move_across_accounts() {
    let h = harness("cross-account").await;
    let body = pattern(5000, 4);
    h.put(PRIMARY, "alpha", "e2e-x/file.txt", &body).await;
    h.put(PRIMARY, "alpha", "e2e-x/moving.txt", b"move me").await;
    h.put(PRIMARY, "alpha", "e2e-x/tree/one.txt", b"1").await;
    h.put(PRIMARY, "alpha", "e2e-x/tree/deep/two.txt", b"22").await;

    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-x/"),
            (SECONDARY, "alpha", "inbox/"),
            vec![object_item("e2e-x/file.txt", 5000)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(h.read(SECONDARY, "alpha", "inbox/file.txt").await, body);
    assert!(objects(&h.primary).await.contains_key("e2e-x/file.txt"));
    assert!(!objects(&h.secondary).await.contains_key("e2e-x/file.txt"));

    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-x/"),
            (SECONDARY, "alpha", "inbox/"),
            vec![object_item("e2e-x/moving.txt", 7)],
            true,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(objects(&h.secondary).await.get("inbox/moving.txt"), Some(&7));
    assert!(!objects(&h.primary).await.contains_key("e2e-x/moving.txt"));

    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-x/"),
            (SECONDARY, "alpha", ""),
            vec![folder_item("e2e-x/tree/")],
            true,
        )
        .await;
    assert!(done.iter().all(|task| task.status == "completed"), "{done:?}");
    let secondary = objects(&h.secondary).await;
    assert_eq!(secondary.get("tree/one.txt"), Some(&1));
    assert_eq!(secondary.get("tree/deep/two.txt"), Some(&2));
    let primary = objects(&h.primary).await;
    assert!(!primary.contains_key("e2e-x/tree/one.txt") && !primary.contains_key("e2e-x/tree/deep/two.txt"));

    // Large objects go up in parts on the destination.
    let large = pattern(LARGE, 6);
    h.put(PRIMARY, "alpha", "e2e-x/large.bin", &large).await;
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-x/"),
            (SECONDARY, "alpha", "inbox"),
            vec![object_item("e2e-x/large.bin", LARGE as u64)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(stat(&h.secondary, "createMultipart").await, 1);
    assert_eq!(stat(&h.secondary, "uploadPart").await, 3);
    assert_eq!(h.read(SECONDARY, "alpha", "inbox/large.bin").await, large);
}

/// The copy sizes its upload from the object as it is now, not from the
/// size the listing reported when the copy was queued.
#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn copy_uses_the_current_object_size_for_multipart() {
    let h = harness("stale-size").await;
    let large = pattern(LARGE, 8);
    h.put(PRIMARY, "alpha", "e2e-grown/large.bin", &large).await;
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-grown/"),
            (SECONDARY, "alpha", "inbox/"),
            vec![object_item("e2e-grown/large.bin", 10)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);
    assert_eq!(done[0].size, LARGE as u64);
    assert!(done[0].multipart);
    assert_eq!(
        stat(&h.secondary, "createMultipart").await,
        1,
        "an object over the threshold is uploaded in parts"
    );
    assert_eq!(objects(&h.secondary).await.get("inbox/large.bin"), Some(&(LARGE as u64)));
    let copied = crate::get_statistics(h.state())
        .into_iter()
        .find(|row| row.account_id == PRIMARY && row.operation == "CopyObject")
        .unwrap();
    assert_eq!(copied.bytes, LARGE as u64, "statistics count the bytes actually copied");
}

/// A copy retried after its multipart upload could not be aborted, now small
/// enough for a single PUT, still cleans up the recorded upload.
#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn small_copy_retry_aborts_a_recorded_multipart_upload() {
    let h = harness("stale-upload").await;
    h.put(PRIMARY, "alpha", "e2e-shrunk/file.bin", &pattern(2048, 3)).await;
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-shrunk/"),
            (SECONDARY, "alpha", "inbox/"),
            vec![object_item("e2e-shrunk/file.bin", 2048)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);

    // Record an upload as a failed earlier run whose abort failed would.
    let (account, secret) = h.credentials(SECONDARY);
    let created = s3::client_for_bucket(&account, &secret, "alpha")
        .await
        .create_multipart_upload()
        .bucket("alpha")
        .key("inbox/file.bin")
        .send()
        .await
        .expect("multipart upload starts");
    let upload_id = created.upload_id().unwrap().to_string();
    h.state().transfers.update(&h.handle(), &done[0].id, |task| {
        task.status = "failed".into();
        task.upload_id = Some(upload_id.clone());
    });

    crate::retry_transfer(h.handle(), h.state(), done[0].id.clone()).await.unwrap();
    let task = h.finished(&done[0].id).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert!(!task.multipart);
    assert_eq!(task.upload_id, None, "the recorded upload is forgotten");
    assert_eq!(stat(&h.secondary, "abortMultipart").await, 1, "and aborted on the server");
    assert_eq!(objects(&h.secondary).await.get("inbox/file.bin"), Some(&2048));
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn conflicts_are_refused_before_anything_is_queued() {
    let h = harness("conflicts").await;
    h.put(PRIMARY, "alpha", "e2e-c/a.txt", b"a").await;
    h.put(PRIMARY, "alpha", "e2e-c/other/a.txt", b"other a").await;
    h.put(SECONDARY, "alpha", "taken/a.txt", b"already here").await;
    let item = || object_item("e2e-c/a.txt", 1);

    let error = h
        .transfer((PRIMARY, "alpha", "e2e-c/"), (SECONDARY, "alpha", "taken/"), vec![item()], false)
        .await
        .unwrap_err();
    assert_eq!(error, "Destination already contains 1 object(s); choose an empty prefix.");
    assert_eq!(h.read(SECONDARY, "alpha", "taken/a.txt").await, b"already here", "nothing overwritten");

    let error = h
        .transfer(
            (PRIMARY, "alpha", "e2e-c/"),
            (SECONDARY, "alpha", "fresh/"),
            vec![item(), object_item("e2e-c/other/a.txt", 7)],
            false,
        )
        .await
        .unwrap_err();
    assert_eq!(error, "Multiple selected objects map to the same destination key.");

    for (destination, what) in [(PRIMARY, "the same account"), (ALIAS, "another account for the same storage")] {
        let error = h
            .transfer((PRIMARY, "alpha", "e2e-c/"), (destination, "alpha", "e2e-c"), vec![item()], true)
            .await
            .unwrap_err();
        assert_eq!(error, "The source and destination resolve to the same object.", "{what}");
    }

    let error = h
        .transfer((PRIMARY, "alpha", ""), (SECONDARY, " ", ""), vec![item()], false)
        .await
        .unwrap_err();
    assert_eq!(error, "Choose a destination bucket.");
    let error = h
        .transfer((PRIMARY, "alpha", ""), (SECONDARY, "alpha", ""), vec![], false)
        .await
        .unwrap_err();
    assert_eq!(error, "Select at least one item to transfer.");
    let error = h
        .transfer((PRIMARY, "alpha", ""), (SECONDARY, "alpha", ""), vec![folder_item("e2e-c/empty/")], false)
        .await
        .unwrap_err();
    assert_eq!(error, "No objects to transfer.");

    // A failed existence check is not read as "absent".
    let error = h
        .transfer((PRIMARY, "alpha", "e2e-c/"), (SECONDARY, "alpha", "head-503/"), vec![item()], false)
        .await
        .unwrap_err();
    assert!(error.contains("503"), "the check's own error is reported: {error}");

    assert!(
        !crate::list_transfers(h.state()).iter().any(|task| task.kind == "copy"),
        "no copy was queued"
    );
    assert_eq!(stat(&h.secondary, "put").await, 1, "only the setup object was written");
}

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn failed_cross_account_moves_keep_the_source() {
    let h = harness("move-failures").await;
    h.put(PRIMARY, "alpha", "e2e-mf/small.txt", b"small").await;
    let large = pattern(LARGE, 12);
    h.put(PRIMARY, "alpha", "e2e-mf/large.bin", &large).await;
    let small = || object_item("e2e-mf/small.txt", 5);
    let source = (PRIMARY, "alpha", "e2e-mf/");

    // The destination refuses the write.
    let done = h.transfer_all(source, (SECONDARY, "denied", ""), vec![small()], true).await;
    assert_eq!(done[0].status, "failed");
    assert!(done[0].error.as_deref().unwrap().contains("AccessDenied"), "{:?}", done[0].error);

    // The destination reports a different size after the upload.
    let done = h.transfer_all(source, (SECONDARY, "alpha", "verify-fail/"), vec![small()], true).await;
    assert_eq!(done[0].status, "failed");
    assert_eq!(done[0].error.as_deref(), Some("Destination verification failed: size mismatch."));

    // A part fails on the destination: the multipart upload is aborted.
    let done = h
        .transfer_all(source, (SECONDARY, "alpha", "fail/"), vec![object_item("e2e-mf/large.bin", LARGE as u64)], true)
        .await;
    assert_eq!(done[0].status, "failed");
    assert!(done[0].error.as_deref().unwrap().contains("BadDigest"), "{:?}", done[0].error);
    assert_eq!(stat(&h.secondary, "abortMultipart").await, 1);
    assert!(!objects(&h.secondary).await.contains_key("fail/large.bin"));

    // Cancelled while uploading parts.
    let queued = h
        .transfer(
            source,
            (SECONDARY, "alpha", "large-cancel/"),
            vec![object_item("e2e-mf/large.bin", LARGE as u64)],
            true,
        )
        .await
        .unwrap();
    let id = queued[0].id.clone();
    h.wait_until(&id, "the first destination part", |task| {
        task.phase.as_deref() == Some("upload") && task.transferred >= PART
    })
    .await;
    crate::cancel_transfer(h.handle(), h.state(), id.clone());
    let task = h.finished(&id).await;
    assert_eq!(task.status, "cancelled");
    assert_eq!(stat(&h.secondary, "abortMultipart").await, 2);
    assert!(!objects(&h.secondary).await.contains_key("large-cancel/large.bin"));
    assert!(!Path::new(&task.local_path).exists(), "the staging file is removed");

    let primary = objects(&h.primary).await;
    assert_eq!(primary.get("e2e-mf/small.txt"), Some(&5), "failed moves keep the source");
    assert_eq!(primary.get("e2e-mf/large.bin"), Some(&(LARGE as u64)));
    assert_eq!(stat(&h.primary, "delete").await, 0, "no source was deleted");
}

// MARK: Special characters

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn keys_with_special_characters() {
    let h = harness("special-keys").await;
    let names_in_bucket = ["a+b c.txt", "100% real.txt", "ünïcødé 日本語.txt", "space folder/x = y.txt"];
    for (index, name) in names_in_bucket.iter().enumerate() {
        let local = h.file(&format!("special-{index}.txt"), name.as_bytes());
        let task = h.upload(PRIMARY, "alpha", &format!("e2e-sp/{name}"), &local).await;
        assert_eq!(task.status, "completed", "{name}: {:?}", task.error);
    }
    let stored = objects(&h.primary).await;
    for name in names_in_bucket {
        assert_eq!(stored.get(&format!("e2e-sp/{name}")), Some(&(name.len() as u64)), "{name} stored as typed");
    }

    let page = crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "e2e-sp/".into(), None)
        .await
        .unwrap();
    let listed: Vec<_> = page.entries.iter().map(|entry| entry.name.as_str()).collect();
    assert_eq!(listed, ["space folder", "100% real.txt", "a+b c.txt", "ünïcødé 日本語.txt"]);
    assert_eq!(page.entries[0].kind, "folder");
    assert_eq!(page.entries[0].key, "e2e-sp/space folder/");
    let page = crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "e2e-sp/space folder".into(), None)
        .await
        .unwrap();
    assert_eq!(names(&page), [pair("object", "x = y.txt")]);

    for name in names_in_bucket {
        assert_eq!(h.read(PRIMARY, "alpha", &format!("e2e-sp/{name}")).await, name.as_bytes());
    }
    let local = h.dir.join("downloads").join("ünïcødé 日本語.txt");
    let task = h.download(PRIMARY, "alpha", "e2e-sp/ünïcødé 日本語.txt", &local, 25).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    assert_eq!(std::fs::read(&local).unwrap(), "ünïcødé 日本語.txt".as_bytes());

    let done = h
        .transfer_all(
            (PRIMARY, "alpha", "e2e-sp/"),
            (SECONDARY, "alpha", "dest + more/"),
            vec![
                object_item("e2e-sp/a+b c.txt", "a+b c.txt".len() as u64),
                object_item("e2e-sp/ünïcødé 日本語.txt", "ünïcødé 日本語.txt".len() as u64),
            ],
            true,
        )
        .await;
    assert!(done.iter().all(|task| task.status == "completed"), "{done:?}");
    let secondary = objects(&h.secondary).await;
    assert!(secondary.contains_key("dest + more/a+b c.txt"), "{secondary:?}");
    assert!(secondary.contains_key("dest + more/ünïcødé 日本語.txt"), "{secondary:?}");

    for name in ["100% real.txt", "space folder/x = y.txt"] {
        crate::delete_object(h.state(), PRIMARY.into(), "alpha".into(), format!("e2e-sp/{name}"))
            .await
            .unwrap();
    }
    assert!(objects(&h.primary).await.is_empty(), "moved and deleted keys are gone");
}

// MARK: Errors

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn errors_are_reported_readably() {
    let h = harness("errors").await;

    // Unknown access key.
    let error = crate::list_buckets(h.state(), REJECTED.into()).await.unwrap_err();
    assert!(error.starts_with("InvalidAccessKeyId (HTTP 403): "), "{error}");
    let error = crate::test_connection(h.state(), REJECTED.into()).await.unwrap_err();
    assert!(error.starts_with("InvalidAccessKeyId (HTTP 403)"), "{error}");
    let path = h.file("rejected.txt", b"nope");
    let task = h.upload(REJECTED, "alpha", "e2e-err/rejected.txt", &path).await;
    assert_eq!(task.status, "failed");
    assert!(task.error.as_deref().unwrap().contains("InvalidAccessKeyId"), "{:?}", task.error);

    // Missing bucket.
    let error = crate::list_objects(h.state(), PRIMARY.into(), "missing".into(), "".into(), None)
        .await
        .unwrap_err();
    assert_eq!(error, "NoSuchBucket (HTTP 404): The specified bucket does not exist");
    let task = h.upload(PRIMARY, "missing", "e2e-err/file.txt", &path).await;
    assert_eq!(task.status, "failed");
    assert!(task.error.as_deref().unwrap().starts_with("NoSuchBucket"), "{:?}", task.error);

    // Access denied.
    let error = crate::list_objects(h.state(), PRIMARY.into(), "denied".into(), "".into(), None)
        .await
        .unwrap_err();
    assert_eq!(error, "AccessDenied (HTTP 403): Access Denied");
    let error = crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "deniedfolder/".into(), None)
        .await
        .unwrap_err();
    assert_eq!(error, "AccessDenied (HTTP 403): Access Denied");

    // Server down: the cause is named, not just "dispatch failure".
    let error = crate::list_buckets(h.state(), DOWN.into()).await.unwrap_err();
    assert!(error.starts_with("dispatch failure"), "{error}");
    assert!(error.len() > "dispatch failure".len() + 10, "the cause is included: {error}");
    let error = crate::test_connection(h.state(), DOWN.into()).await.unwrap_err();
    assert!(error.starts_with("dispatch failure"), "{error}");
    let destination = h.dir.join("down").join("file.txt");
    let task = h.download(DOWN, "alpha", "readme.txt", &destination, 12).await;
    assert_eq!(task.status, "failed");
    assert!(task.error.as_deref().unwrap().starts_with("dispatch failure"), "{:?}", task.error);
    assert!(!destination.exists());

    // Local problems fail before anything is queued or marks the task failed.
    let error = crate::enqueue_upload(
        h.handle(),
        h.state(),
        PRIMARY.into(),
        "alpha".into(),
        "e2e-err/ghost.txt".into(),
        h.dir.join("does-not-exist.txt").to_string_lossy().into(),
    )
    .unwrap_err();
    assert!(!error.is_empty());
    let error = crate::enqueue_download(
        h.handle(),
        h.state(),
        "no-such-account".into(),
        "alpha".into(),
        "readme.txt".into(),
        h.dir.join("x.txt").to_string_lossy().into(),
        12,
    )
    .unwrap_err();
    assert_eq!(error, "Account not found.");
    let transfers = crate::list_transfers(h.state());
    let orphan = transfers.iter().find(|task| task.account_id == "no-such-account").unwrap();
    assert_eq!(orphan.status, "failed", "a task that cannot start is not left queued");
    assert_eq!(orphan.error.as_deref(), Some("Account not found."));
    assert!(!transfers.iter().any(|task| task.key == "e2e-err/ghost.txt"));

    // Failures are counted in the statistics.
    let statistics = crate::get_statistics(h.state());
    let row = |account: &str, operation: &str| {
        statistics
            .iter()
            .find(|row| row.account_id == account && row.operation == operation)
            .unwrap_or_else(|| panic!("no {operation} row for {account}"))
    };
    let rejected = row(REJECTED, "ListBuckets");
    assert_eq!((rejected.requests, rejected.failures), (1, 1));
    let down = row(DOWN, "TestConnection");
    assert_eq!((down.requests, down.failures), (1, 1));
    let listing_failures: u64 = statistics
        .iter()
        .filter(|row| row.account_id == PRIMARY && row.operation == "ListObjectsV2")
        .map(|row| row.failures)
        .sum();
    assert_eq!(listing_failures, 3, "missing bucket, denied bucket, denied folder");
}

// MARK: Logs and statistics

#[tokio::test]
#[ignore = "needs fake S3; run scripts/run-windows-backend-e2e.sh"]
async fn logs_and_statistics_never_hold_secrets_or_keys() {
    let h = harness("logs").await;
    let path = h.file("logged.txt", b"logged");
    let task = h.upload(PRIMARY, "alpha", "e2e-private-key-name/logged.txt", &path).await;
    assert_eq!(task.status, "completed", "{:?}", task.error);
    crate::list_objects(h.state(), PRIMARY.into(), "alpha".into(), "".into(), None)
        .await
        .unwrap();
    let _ = crate::list_buckets(h.state(), REJECTED.into()).await;
    let done = h
        .transfer_all(
            (PRIMARY, "alpha", ""),
            (SECONDARY, "alpha", "e2e-private-prefix/"),
            vec![object_item("e2e-private-key-name/logged.txt", 6)],
            false,
        )
        .await;
    assert_eq!(done[0].status, "completed", "{:?}", done[0].error);

    let records = crate::get_logs(
        h.state(),
        LogFilter {
            limit: Some(100),
            ..Default::default()
        },
    );
    let events: Vec<_> = records.iter().map(|record| record.event.as_str()).collect();
    for event in ["object.uploaded", "objects.listed", "buckets.list_failed", "objects.copy.queued", "object.copied"] {
        assert!(events.contains(&event), "{event} is logged: {events:?}");
    }

    let mut text = String::new();
    for entry in std::fs::read_dir(h.dir.join("logs")).unwrap() {
        text.push_str(&std::fs::read_to_string(entry.unwrap().path()).unwrap());
    }
    assert!(!text.is_empty());
    for id in [PRIMARY, SECONDARY, REJECTED] {
        assert!(!text.contains(&secret_for(id)), "the {id} secret is never logged");
    }
    assert!(!text.contains("e2e-private-key-name"), "object keys are left out by default");
    assert!(!text.contains("e2e-private-prefix"), "destination keys are left out by default");

    let statistics = crate::get_statistics(h.state());
    let upload = statistics
        .iter()
        .find(|row| row.account_id == PRIMARY && row.operation == "PutObject")
        .unwrap();
    assert_eq!((upload.requests, upload.failures, upload.bytes), (1, 0, 6));
    let copy = statistics
        .iter()
        .find(|row| row.account_id == PRIMARY && row.operation == "CopyObject")
        .unwrap();
    assert_eq!((copy.requests, copy.bytes), (1, 6));
    let saved = std::fs::read_to_string(h.dir.join("metrics.json")).unwrap();
    assert!(!saved.contains(&secret_for(PRIMARY)));
}
