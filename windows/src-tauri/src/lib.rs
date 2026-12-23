mod accounts;
#[cfg(test)]
mod e2e;
mod logging;
mod metrics;
mod s3;
mod test_mode;
mod transfer;

use accounts::{Account, AccountInput, AccountStore};
use logging::{LogFields, LogFilter, LogRecord, LogStore, LoggingSettings};
use metrics::{MetricsStore, RequestMetric};
use serde::Deserialize;
use std::fs::OpenOptions;
use std::io::Write;
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tauri::menu::{
    CheckMenuItem, CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder, PredefinedMenuItem,
    SubmenuBuilder,
};
use tauri::{AppHandle, Emitter, Manager, Runtime, State, Wry};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use transfer::{TransferManager, TransferTask};

#[derive(Clone, Copy, PartialEq, Eq)]
enum AppearanceMode {
    System,
    Light,
    Dark,
}

impl AppearanceMode {
    fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::Light => "light",
            Self::Dark => "dark",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        match value {
            "system" => Some(Self::System),
            "light" => Some(Self::Light),
            "dark" => Some(Self::Dark),
            _ => None,
        }
    }
}

/// How dates such as Last Modified are shown, chosen in View > Date Format.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum DateFormat {
    MonthFirst12h,
    DayFirst24h,
    Iso,
    System,
}

impl DateFormat {
    const ALL: [Self; 4] = [Self::MonthFirst12h, Self::DayFirst24h, Self::Iso, Self::System];

    fn as_str(self) -> &'static str {
        match self {
            Self::MonthFirst12h => "monthFirst12h",
            Self::DayFirst24h => "dayFirst24h",
            Self::Iso => "iso",
            Self::System => "system",
        }
    }

    fn title(self) -> &'static str {
        match self {
            Self::MonthFirst12h => "Month First, 12-Hour (11/14/2026 2:48:13 PM)",
            Self::DayFirst24h => "Day First, 24-Hour (14/11/2026 14:48:13)",
            Self::Iso => "ISO (2026-11-14 14:48:13)",
            Self::System => "Use System Language",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|format| format.as_str() == value)
    }
}

struct AppearanceMenuItems {
    system: CheckMenuItem<Wry>,
    light: CheckMenuItem<Wry>,
    dark: CheckMenuItem<Wry>,
}

pub struct AppState {
    pub store: AccountStore,
    pub transfers: Arc<TransferManager>,
    pub logs: Arc<LogStore>,
    pub metrics: Arc<MetricsStore>,
    appearance: Mutex<AppearanceMode>,
    menu_items: Mutex<Option<AppearanceMenuItems>>,
    date_format: Mutex<DateFormat>,
    date_format_items: Mutex<Vec<(DateFormat, CheckMenuItem<Wry>)>>,
    auto_update_check: Mutex<bool>,
    auto_update_item: Mutex<Option<CheckMenuItem<Wry>>>,
    logs_tab: Mutex<Option<String>>,
}

#[tauri::command]
fn list_transfers(state: State<'_, AppState>) -> Vec<TransferTask> {
    state.transfers.list()
}

/// Starts a runner; if that fails (missing account or secret), marks the task
/// failed instead of leaving it queued with nothing running it.
fn start_transfer<R: Runtime>(app: &AppHandle<R>, state: &AppState, task: TransferTask) -> Result<(), String> {
    let id = task.id.clone();
    spawn_transfer(app, state, task).inspect_err(|error| {
        if !state.transfers.is_running(&id) {
            state.transfers.set_status(app, &id, "failed", Some(error.clone()));
        }
    })
}

fn spawn_transfer<R: Runtime>(app: &AppHandle<R>, state: &AppState, task: TransferTask) -> Result<(), String> {
    let account = state.store.get(&task.account_id)?;
    let secret = state.store.secret(&task.account_id)?;
    let manager = state.transfers.clone();
    let claim = manager.claim(&task.id).ok_or_else(|| {
        "This transfer is still stopping. Try again in a moment.".to_string()
    })?;
    let app = app.clone();
    let id = task.id.clone();
    let logs = state.logs.clone();
    let metrics = state.metrics.clone();
    if task.kind == "copy" {
        let destination_id = task
            .destination_account_id
            .clone()
            .ok_or_else(|| "Destination account missing.".to_string())?;
        let destination_account = state.store.get(&destination_id)?;
        let destination_secret = state.store.secret(&destination_id)?;
        tauri::async_runtime::spawn(async move {
            let Some(_slot) = manager.wait_for_slot(&id).await else {
                drop(claim);
                cancelled_while_waiting(&app, &id);
                return;
            };
            let _claim = claim;
            transfer::run_copy(
                app,
                manager,
                account,
                secret,
                destination_account,
                destination_secret,
                id,
                logs,
                metrics,
            )
            .await;
        });
    } else if task.kind == "upload" {
        tauri::async_runtime::spawn(async move {
            let Some(_slot) = manager.wait_for_slot(&id).await else {
                drop(claim);
                cancelled_while_waiting(&app, &id);
                return;
            };
            let _claim = claim;
            transfer::run_upload(app, manager, account, secret, id, logs, metrics).await;
        });
    } else {
        tauri::async_runtime::spawn(async move {
            let Some(_slot) = manager.wait_for_slot(&id).await else {
                drop(claim);
                cancelled_while_waiting(&app, &id);
                return;
            };
            let _claim = claim;
            transfer::run_download(app, manager, account, secret, id, logs, metrics).await;
        });
    }
    Ok(())
}

#[tauri::command]
fn enqueue_upload<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, AppState>,
    id: String,
    bucket: String,
    key: String,
    file_path: String,
) -> Result<TransferTask, String> {
    let task = state
        .transfers
        .add_upload(&app, &id, &bucket, &key, &file_path)?;
    start_transfer(&app, &state, task.clone())?;
    Ok(task)
}

#[tauri::command]
fn enqueue_download<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, AppState>,
    id: String,
    bucket: String,
    key: String,
    destination: String,
    size: u64,
) -> Result<TransferTask, String> {
    let task = state
        .transfers
        .add_download(&app, &id, &bucket, &key, &destination, size);
    start_transfer(&app, &state, task.clone())?;
    Ok(task)
}

#[tauri::command]
fn pause_transfer<R: Runtime>(app: AppHandle<R>, state: State<'_, AppState>, id: String) {
    state.transfers.pause(&app, &id);
}

#[tauri::command]
async fn resume_transfer<R: Runtime>(app: AppHandle<R>, state: State<'_, AppState>, id: String) -> Result<(), String> {
    let Some(task) = state.transfers.get(&id) else {
        return Err("Transfer not found.".to_string());
    };
    // A paused runner stops within one poll or chunk; give it a moment
    // instead of failing a quick Pause → Resume.
    for _ in 0..10 {
        if !state.transfers.is_running(&id) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    if state.transfers.is_running(&id) {
        return Err("This transfer is still stopping. Try again in a moment.".to_string());
    }
    state.transfers.resume(&app, &id);
    start_transfer(&app, &state, task)
}

#[tauri::command]
fn cancel_transfer<R: Runtime>(app: AppHandle<R>, state: State<'_, AppState>, id: String) {
    state.transfers.cancel(&app, &id);
    // A running upload aborts its own parts; a stopped one left by a crash or
    // a failed abort is cleaned up here.
    if !state.transfers.is_running(&id) {
        if let Some(task) = state.transfers.get(&id) {
            abort_recorded_upload(&app, &state, &task);
        }
    }
}

/// A task cancelled before it got a transfer slot never ran, so nothing
/// aborted the multipart upload a previous run may have recorded.
fn cancelled_while_waiting<R: Runtime>(app: &AppHandle<R>, id: &str) {
    let Some(state) = app.try_state::<AppState>() else { return };
    if !state.transfers.is_cancelled(id) {
        return;
    }
    if let Some(task) = state.transfers.get(id) {
        abort_recorded_upload(app, &state, &task);
    }
}

/// Aborts a multipart upload recorded on a task that has no runner, in the
/// background, and forgets the id once S3 confirms it is gone.
fn abort_recorded_upload<R: Runtime>(app: &AppHandle<R>, state: &AppState, task: &TransferTask) {
    let Some(upload_id) = task.upload_id.clone() else { return };
    // Copies upload to the destination account, bucket and key.
    let (account_id, bucket, key) = if task.kind == "copy" {
        (
            task.destination_account_id.clone(),
            task.destination_bucket.clone(),
            task.destination_key.clone(),
        )
    } else {
        (Some(task.account_id.clone()), Some(task.bucket.clone()), Some(task.key.clone()))
    };
    let (Some(account_id), Some(bucket), Some(key)) = (account_id, bucket, key) else { return };
    let (Ok(account), Ok(secret)) = (state.store.get(&account_id), state.store.secret(&account_id))
    else {
        return;
    };
    let manager = state.transfers.clone();
    let app = app.clone();
    let id = task.id.clone();
    tauri::async_runtime::spawn(async move {
        if s3::abort_upload(&account, &secret, &bucket, &key, &upload_id).await.is_ok() {
            // A resumed run may already have recorded a newer upload.
            manager.update(&app, &id, |task| {
                if task.upload_id.as_deref() == Some(upload_id.as_str()) {
                    task.upload_id = None;
                }
            });
        }
    });
}

#[tauri::command]
async fn retry_transfer<R: Runtime>(app: AppHandle<R>, state: State<'_, AppState>, id: String) -> Result<(), String> {
    let Some(task) = state.transfers.get(&id) else {
        return Err("Transfer not found.".to_string());
    };
    // A paused runner stops within one poll or chunk; give it a moment
    // instead of failing a quick Pause → Resume.
    for _ in 0..10 {
        if !state.transfers.is_running(&id) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    if state.transfers.is_running(&id) {
        return Err("This transfer is still stopping. Try again in a moment.".to_string());
    }
    state.transfers.retry(&app, &id);
    start_transfer(&app, &state, task)
}

#[tauri::command]
fn get_appearance(state: State<'_, AppState>) -> String {
    state
        .appearance
        .lock()
        .map(|mode| mode.as_str().to_string())
        .unwrap_or_else(|_| "system".to_string())
}

#[tauri::command]
fn get_date_format(state: State<'_, AppState>) -> String {
    state
        .date_format
        .lock()
        .map(|format| format.as_str().to_string())
        .unwrap_or_else(|_| DateFormat::MonthFirst12h.as_str().to_string())
}

#[tauri::command]
fn get_auto_update_check(state: State<'_, AppState>) -> bool {
    state.auto_update_check.lock().map(|enabled| *enabled).unwrap_or(true)
}

/// Update downloads only open from this project's own GitHub pages, over
/// HTTPS. GitHub redirects the browser to its file host from there.
fn is_trusted_download(url: &str) -> bool {
    let raw = url.to_ascii_lowercase();
    if raw.contains("/..") || raw.contains("%2e") {
        return false;
    }
    tauri::Url::parse(url)
        .map(|parsed| {
            parsed
                .as_str()
                .starts_with("https://github.com/allenhack638/bucket-manager/")
        })
        .unwrap_or(false)
}

/// GitHub's releases feed for this project. The web view cannot fetch it
/// itself (github.com sends no CORS headers), and unlike the API it is not
/// limited to 60 requests an hour per network. The URL is fixed here.
const RELEASES_FEED_URL: &str = "https://github.com/allenhack638/bucket-manager/releases.atom";
const RELEASES_FEED_MAX_BYTES: usize = 2 * 1024 * 1024;

async fn fetch_feed(url: &str) -> Result<String, String> {
    let client = reqwest::Client::builder()
        .user_agent("BucketManager")
        .timeout(std::time::Duration::from_secs(15))
        .build()
        .map_err(|error| error.to_string())?;
    let response = client.get(url).send().await.map_err(|error| error.to_string())?;
    if !response.status().is_success() {
        return Err(format!("GitHub answered with HTTP {}.", response.status().as_u16()));
    }
    let too_large = || "The releases feed is unexpectedly large.".to_string();
    if response.content_length().is_some_and(|length| length > RELEASES_FEED_MAX_BYTES as u64) {
        return Err(too_large());
    }
    // Stop reading as soon as the cap is passed, whatever the server claims.
    let mut response = response;
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|error| error.to_string())? {
        if body.len() + chunk.len() > RELEASES_FEED_MAX_BYTES {
            return Err(too_large());
        }
        body.extend_from_slice(&chunk);
    }
    String::from_utf8(body).map_err(|error| error.to_string())
}

#[tauri::command]
async fn fetch_release_feed() -> Result<String, String> {
    fetch_feed(RELEASES_FEED_URL).await
}

#[tauri::command]
fn open_update_download(app: AppHandle, url: String) -> Result<(), String> {
    use tauri_plugin_opener::OpenerExt;
    if !is_trusted_download(&url) {
        return Err("Updates can only be downloaded from GitHub.".into());
    }
    app.opener()
        .open_url(url, None::<&str>)
        .map_err(|error| error.to_string())
}

#[tauri::command]
fn list_accounts(state: State<'_, AppState>) -> Result<Vec<Account>, String> {
    Ok(state.store.list())
}

#[tauri::command]
fn save_account(state: State<'_, AppState>, input: AccountInput) -> Result<Account, String> {
    let result = state.store.save(input);
    if let Ok(account) = &result {
        // Region or credentials may have changed; rediscover bucket regions.
        s3::forget_bucket_regions(&account.id, None);
        state.logs.audit(
            "account.saved",
            "Storage account saved",
            LogFields {
                account_id: Some(account.id.clone()),
                account_name: Some(account.name.clone()),
                operation: Some("SaveAccount".into()),
                ..Default::default()
            },
            Some("success".into()),
        );
    }
    result
}

#[tauri::command]
fn delete_account<R: Runtime>(app: AppHandle<R>, state: State<'_, AppState>, id: String) -> Result<(), String> {
    // Abort partial uploads recorded for this account while its credentials
    // still exist; afterwards nothing could clean them up.
    for task in state.transfers.list() {
        let uses_account = task.account_id == id || task.destination_account_id.as_deref() == Some(id.as_str());
        if uses_account && !state.transfers.is_running(&task.id) {
            abort_recorded_upload(&app, &state, &task);
        }
    }
    let account = state.store.get(&id).ok();
    let result = state.store.delete(&id);
    if result.is_ok() {
        state.logs.audit(
            "account.deleted",
            "Storage account deleted",
            LogFields {
                account_id: Some(id.clone()),
                account_name: account.map(|account| account.name),
                operation: Some("DeleteAccount".into()),
                ..Default::default()
            },
            Some("success".into()),
        );
    }
    result
}

#[tauri::command]
async fn test_connection(state: State<'_, AppState>, id: String) -> Result<String, String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let bucket = account.bucket.clone().unwrap_or_default();
    let result = s3::test_connection(&account, &secret).await;
    record_operation(
        &state,
        &account,
        &bucket,
        "TestConnection",
        "connection.tested",
        "connection.failed",
        None,
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
async fn list_buckets(
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<s3::BucketInfo>, String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::list_buckets(&account, &secret).await;
    record_operation(
        &state,
        &account,
        "",
        "ListBuckets",
        "buckets.listed",
        "buckets.list_failed",
        None,
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
async fn create_bucket(
    state: State<'_, AppState>,
    id: String,
    bucket: String,
) -> Result<(), String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::create_bucket(&account, &secret, &bucket).await;
    record_operation(
        &state,
        &account,
        &bucket,
        "CreateBucket",
        "bucket.created",
        "bucket.create_failed",
        None,
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
async fn delete_bucket(
    state: State<'_, AppState>,
    id: String,
    bucket: String,
) -> Result<(), String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::delete_bucket(&account, &secret, &bucket).await;
    record_operation(
        &state,
        &account,
        &bucket,
        "DeleteBucket",
        "bucket.deleted",
        "bucket.delete_failed",
        None,
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
async fn list_objects(
    state: State<'_, AppState>,
    id: String,
    bucket: String,
    prefix: String,
    continuation_token: Option<String>,
) -> Result<s3::ListPage, String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::list_objects(&account, &secret, &bucket, &prefix, continuation_token).await;
    // A listing transfers no object data; its entries' sizes are not bytes moved.
    let bytes = 0;
    record_operation(
        &state,
        &account,
        &bucket,
        "ListObjectsV2",
        "objects.listed",
        "objects.list_failed",
        None,
        started,
        bytes,
        &result,
    );
    result
}

#[tauri::command]
async fn delete_object(
    state: State<'_, AppState>,
    id: String,
    bucket: String,
    key: String,
) -> Result<(), String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::delete_object(&account, &secret, &bucket, &key).await;
    record_operation(
        &state,
        &account,
        &bucket,
        "DeleteObject",
        "object.deleted",
        "object.delete_failed",
        Some(&key),
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
async fn create_folder(
    state: State<'_, AppState>,
    id: String,
    bucket: String,
    key: String,
) -> Result<(), String> {
    let account = state.store.get(&id)?;
    let secret = state.store.secret(&id)?;
    let started = Instant::now();
    let result = s3::create_folder(&account, &secret, &bucket, &key).await;
    record_operation(
        &state,
        &account,
        &bucket,
        "PutObject",
        "folder.created",
        "folder.create_failed",
        Some(&key),
        started,
        0,
        &result,
    );
    result
}

#[tauri::command]
fn get_logs(state: State<'_, AppState>, filter: LogFilter) -> Vec<LogRecord> {
    state.logs.recent(filter)
}

#[tauri::command]
fn get_logging_settings(state: State<'_, AppState>) -> LoggingSettings {
    state.logs.settings()
}

#[tauri::command]
fn save_logging_settings(
    state: State<'_, AppState>,
    settings: LoggingSettings,
) -> Result<(), String> {
    state.logs.update_settings(settings)
}

#[tauri::command]
fn export_logs(
    state: State<'_, AppState>,
    destination: String,
    filter: LogFilter,
) -> Result<usize, String> {
    state.logs.export(&destination, filter)
}

#[tauri::command]
fn reveal_logs(state: State<'_, AppState>) -> Result<(), String> {
    state.logs.reveal()
}

#[tauri::command]
fn get_statistics(state: State<'_, AppState>) -> Vec<RequestMetric> {
    state.metrics.snapshot()
}

#[tauri::command]
fn clear_statistics(state: State<'_, AppState>) {
    state.metrics.clear();
    state.logs.audit(
        "metrics.cleared",
        "Request statistics cleared",
        LogFields {
            operation: Some("ClearStatistics".into()),
            ..Default::default()
        },
        Some("success".into()),
    );
}

#[tauri::command]
fn take_logs_tab(state: State<'_, AppState>) -> Option<String> {
    state.logs_tab.lock().ok().and_then(|mut tab| tab.take())
}

fn open_logs_window_impl(app: &AppHandle, state: &AppState, tab: &str) -> Result<(), String> {
    if let Ok(mut pending) = state.logs_tab.lock() {
        *pending = Some(tab.to_string());
    }
    if let Some(window) = app.get_webview_window("logs") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
        let _ = window.emit("logs-tab", tab);
        return Ok(());
    }
    // Created on demand: a hidden window kept from startup polled logs in the
    // background, kept the app alive after the main window closed, and could
    // never be reopened once closed. The new window reads the pending tab.
    let mut builder =
        tauri::WebviewWindowBuilder::new(app, "logs", tauri::WebviewUrl::App("index.html".into()))
            .title("Logs & Statistics")
            .inner_size(1080.0, 680.0)
            .min_inner_size(820.0, 480.0)
            .center();
    if let Some((folder, args)) = test_mode::webview_overrides() {
        builder = builder.data_directory(folder).additional_browser_args(&args);
    }
    builder
        .build()
        .map(|_| ())
        .map_err(|error| error.to_string())
}

fn record_operation(
    state: &AppState,
    account: &Account,
    bucket: &str,
    operation: &str,
    event_success: &str,
    event_failure: &str,
    key: Option<&str>,
    started: Instant,
    bytes: u64,
    result: &Result<impl Sized, String>,
) {
    let elapsed = started.elapsed().as_millis() as u64;
    let success = result.is_ok();
    state.metrics.record(
        &account.id,
        &account.name,
        bucket,
        operation,
        elapsed,
        bytes,
        success,
    );
    let error = result.as_ref().err().cloned();
    let message = if success {
        format!("{operation} completed")
    } else {
        format!("{operation} failed")
    };
    state.logs.audit(
        if success {
            event_success
        } else {
            event_failure
        },
        &message,
        LogFields {
            account_id: Some(account.id.clone()),
            account_name: Some(account.name.clone()),
            operation: Some(operation.to_string()),
            bucket: (!bucket.is_empty()).then(|| bucket.to_string()),
            key: key.map(str::to_string),
            metadata: error.map(|error| serde_json::json!({ "error": error })),
        },
        Some(if success { "success" } else { "failure" }.to_string()),
    );
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CopyItem {
    key: String,
    name: String,
    kind: String,
    size: Option<i64>,
    e_tag: Option<String>,
}

fn same_storage(left: &Account, right: &Account) -> bool {
    left.region == right.region
        && left.access_key_id == right.access_key_id
        && left
            .endpoint
            .as_deref()
            .map(|value| value.trim_end_matches('/').to_lowercase())
            == right
                .endpoint
                .as_deref()
                .map(|value| value.trim_end_matches('/').to_lowercase())
}

#[tauri::command]
async fn start_cross_account_transfer<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, AppState>,
    source_account_id: String,
    source_bucket: String,
    source_prefix: String,
    destination_account_id: String,
    destination_bucket: String,
    destination_prefix: String,
    items: Vec<CopyItem>,
    move_source: bool,
) -> Result<Vec<TransferTask>, String> {
    let source_account = state.store.get(&source_account_id)?;
    let source_secret = state.store.secret(&source_account_id)?;
    let destination_account = state.store.get(&destination_account_id)?;
    let destination_secret = state.store.secret(&destination_account_id)?;
    if destination_bucket.trim().is_empty() {
        return Err("Choose a destination bucket.".into());
    }
    if items.is_empty() {
        return Err("Select at least one item to transfer.".into());
    }
    let prefix = if destination_prefix.trim().is_empty() {
        String::new()
    } else {
        let trimmed = destination_prefix.trim_start_matches('/');
        if trimmed.ends_with('/') {
            trimmed.to_string()
        } else {
            format!("{trimmed}/")
        }
    };
    let mut entries: Vec<(String, String, u64, Option<String>)> = Vec::new();
    for item in items {
        if item.kind == "folder" {
            let objects =
                s3::list_all_objects(&source_account, &source_secret, &source_bucket, &item.key)
                    .await?;
            for object in objects {
                let relative = object.key.strip_prefix(&item.key).unwrap_or(&object.key);
                if relative.is_empty() {
                    continue;
                }
                let destination_key = format!("{prefix}{}/{relative}", item.name);
                entries.push((
                    object.key.clone(),
                    destination_key,
                    object.size.unwrap_or_default().max(0) as u64,
                    object.e_tag.clone(),
                ));
            }
        } else {
            entries.push((
                item.key,
                format!("{prefix}{}", item.name),
                item.size.unwrap_or_default().max(0) as u64,
                item.e_tag,
            ));
        }
    }
    if entries.is_empty() {
        return Err("No objects to transfer.".into());
    }
    let mut destination_keys = std::collections::HashSet::new();
    for (source_key, destination_key, _, _) in &entries {
        if !destination_keys.insert(destination_key.clone()) {
            return Err("Multiple selected objects map to the same destination key.".into());
        }
        if (source_account.id == destination_account.id
            || same_storage(&source_account, &destination_account))
            && source_bucket == destination_bucket
            && source_key == destination_key
        {
            return Err("The source and destination resolve to the same object.".into());
        }
    }
    let mut conflicts = Vec::new();
    for (_, destination_key, _, _) in &entries {
        if s3::object_exists(
            &destination_account,
            &destination_secret,
            &destination_bucket,
            destination_key,
        )
        .await?
        {
            conflicts.push(destination_key.clone());
        }
    }
    if !conflicts.is_empty() {
        return Err(format!(
            "Destination already contains {} object(s); choose an empty prefix.",
            conflicts.len()
        ));
    }

    let mut queued = Vec::new();
    for (source_key, destination_key, size, e_tag) in &entries {
        let task = state.transfers.add_copy(
            &app,
            &source_account.id,
            &source_bucket,
            source_key,
            *size,
            e_tag.clone(),
            &destination_account.id,
            &destination_bucket,
            destination_key,
            move_source,
        );
        start_transfer(&app, &state, task.clone())?;
        queued.push(task);
    }
    state.logs.audit(
        if move_source {
            "objects.move.queued"
        } else {
            "objects.copy.queued"
        },
        "Cross-account transfer queued",
        LogFields {
            account_id: Some(source_account.id.clone()),
            account_name: Some(source_account.name.clone()),
            operation: Some(
                if move_source {
                    "MoveObject"
                } else {
                    "CopyObject"
                }
                .into(),
            ),
            bucket: Some(source_bucket.clone()),
            key: (!source_prefix.is_empty()).then_some(source_prefix),
            metadata: Some(serde_json::json!({
                "count": entries.len(),
                "destinationAccount": destination_account.name,
                "destinationAccountID": destination_account.id,
                "destinationBucket": destination_bucket,
                "destinationPrefix": prefix,
            })),
        },
        Some("success".into()),
    );
    Ok(queued)
}

fn appearance_path() -> Option<std::path::PathBuf> {
    test_mode::config_dir().map(|directory| directory.join("BucketManager").join("appearance.txt"))
}

fn load_appearance() -> AppearanceMode {
    appearance_path()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|value| AppearanceMode::parse(value.trim()))
        .unwrap_or(AppearanceMode::System)
}

fn save_appearance(mode: AppearanceMode) -> Result<(), String> {
    let path = appearance_path().ok_or_else(|| "Could not locate AppData.".to_string())?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    std::fs::write(path, mode.as_str()).map_err(|error| error.to_string())
}

fn apply_appearance(app: &AppHandle, state: &AppState, value: &str) -> Result<(), String> {
    let mode =
        AppearanceMode::parse(value).ok_or_else(|| format!("Unknown appearance mode: {value}"))?;
    *state
        .appearance
        .lock()
        .map_err(|_| "Appearance state is locked.".to_string())? = mode;
    save_appearance(mode)?;

    if let Some(items) = state
        .menu_items
        .lock()
        .map_err(|_| "Appearance menu is locked.".to_string())?
        .as_ref()
    {
        items
            .system
            .set_checked(mode == AppearanceMode::System)
            .map_err(|error| error.to_string())?;
        items
            .light
            .set_checked(mode == AppearanceMode::Light)
            .map_err(|error| error.to_string())?;
        items
            .dark
            .set_checked(mode == AppearanceMode::Dark)
            .map_err(|error| error.to_string())?;
    }

    app.emit("appearance-changed", mode.as_str())
        .map_err(|error| error.to_string())
}

fn date_format_path() -> Option<std::path::PathBuf> {
    test_mode::config_dir().map(|directory| directory.join("BucketManager").join("date-format.txt"))
}

fn load_date_format() -> DateFormat {
    date_format_path()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|value| DateFormat::parse(value.trim()))
        .unwrap_or(DateFormat::MonthFirst12h)
}

fn apply_date_format(app: &AppHandle, state: &AppState, value: &str) -> Result<(), String> {
    let format = DateFormat::parse(value).ok_or_else(|| format!("Unknown date format: {value}"))?;
    *state
        .date_format
        .lock()
        .map_err(|_| "Date format state is locked.".to_string())? = format;

    // Update the menu and the page first, so a failed save only means the
    // choice is not remembered next time.
    for (item_format, item) in state
        .date_format_items
        .lock()
        .map_err(|_| "Date format menu is locked.".to_string())?
        .iter()
    {
        item.set_checked(*item_format == format)
            .map_err(|error| error.to_string())?;
    }

    app.emit("date-format-changed", format.as_str())
        .map_err(|error| error.to_string())?;

    let path = date_format_path().ok_or_else(|| "Could not locate AppData.".to_string())?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    std::fs::write(path, format.as_str()).map_err(|error| error.to_string())
}

fn auto_update_path() -> Option<std::path::PathBuf> {
    test_mode::config_dir().map(|directory| directory.join("BucketManager").join("update-check.txt"))
}

fn load_auto_update_check() -> bool {
    auto_update_path()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .map(|value| value.trim() != "off")
        .unwrap_or(true)
}

fn toggle_auto_update_check(state: &AppState) -> Result<(), String> {
    let enabled = {
        let mut current = state
            .auto_update_check
            .lock()
            .map_err(|_| "Update setting is locked.".to_string())?;
        *current = !*current;
        *current
    };
    if let Some(item) = state
        .auto_update_item
        .lock()
        .map_err(|_| "Update menu is locked.".to_string())?
        .as_ref()
    {
        item.set_checked(enabled).map_err(|error| error.to_string())?;
    }
    let path = auto_update_path().ok_or_else(|| "Could not locate AppData.".to_string())?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    std::fs::write(path, if enabled { "on" } else { "off" }).map_err(|error| error.to_string())
}

fn startup_log(message: &str) {
    let directory = test_mode::data_local_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("BucketManager");
    let _ = std::fs::create_dir_all(&directory);
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .open(directory.join("startup.log"))
    {
        let _ = writeln!(
            file,
            "{:?} {message}",
            SystemTime::now().duration_since(UNIX_EPOCH)
        );
    }
}

fn handle_menu_event(app: &AppHandle, id: &str) {
    if let Some(mode) = id.strip_prefix("appearance:") {
        if let Some(state) = app.try_state::<AppState>() {
            if let Err(error) = apply_appearance(app, &state, mode) {
                startup_log(&format!("appearance change failed: {error}"));
            }
        }
    } else if let Some(format) = id.strip_prefix("date-format:") {
        if let Some(state) = app.try_state::<AppState>() {
            if let Err(error) = apply_date_format(app, &state, format) {
                startup_log(&format!("date format change failed: {error}"));
            }
        }
    } else if id == "help:check-updates" {
        let _ = app.emit("check-for-updates", ());
    } else if id == "help:auto-update" {
        if let Some(state) = app.try_state::<AppState>() {
            if let Err(error) = toggle_auto_update_check(&state) {
                startup_log(&format!("update setting change failed: {error}"));
            }
        }
    } else if let Some(tab) = id.strip_prefix("window:") {
        // Tauri documents that creating a window inside an event
        // handler can deadlock on Windows; do it on another thread.
        let app = app.clone();
        let tab = tab.to_string();
        static OPENING: std::sync::Mutex<()> = std::sync::Mutex::new(());
        std::thread::spawn(move || {
            // Two quick clicks must not race to create the window.
            let _opening = OPENING.lock();
            if let Some(state) = app.try_state::<AppState>() {
                if let Err(error) = open_logs_window_impl(&app, &state, &tab) {
                    startup_log(&format!("open logs window failed: {error}"));
                }
            }
        });
    }
}

/// Runs a menu command for the UI lab, which cannot click native menus.
/// Refused unless the app was started in test mode (see `test_mode`).
#[tauri::command]
fn test_menu_action(app: AppHandle, id: String) -> Result<(), String> {
    if test_mode::profile().is_none() {
        return Err("Menu actions can only be scripted in test mode.".into());
    }
    handle_menu_event(&app, &id);
    Ok(())
}

pub fn run() {
    std::panic::set_hook(Box::new(|panic| {
        startup_log(&format!("panic: {panic}"));
    }));
    startup_log("run start");

    let store = AccountStore::load().unwrap_or_else(|error| {
        startup_log(&format!("could not load accounts: {error}"));
        AccountStore::empty()
    });
    startup_log("account store loaded");

    let appearance = load_appearance();
    let date_format = load_date_format();
    let auto_update_check = load_auto_update_check();
    let transfers = Arc::new(TransferManager::load());
    let logs = Arc::new(LogStore::new());
    let metrics = Arc::new(MetricsStore::new());
    logs.audit(
        "app.started",
        "Bucket Manager started",
        LogFields {
            operation: Some("Startup".into()),
            ..Default::default()
        },
        Some("success".into()),
    );
    let mut context = tauri::generate_context!();
    test_mode::apply_to_config(context.config_mut());
    let result = tauri::Builder::default()
        // Must be the first plugin: a second launch focuses this window and
        // exits before it can touch transfers.json or in-flight temp files.
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window("main") {
                let _ = window.unminimize();
                let _ = window.show();
                let _ = window.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(AppState {
            store,
            transfers,
            logs,
            metrics,
            appearance: Mutex::new(appearance),
            menu_items: Mutex::new(None),
            date_format: Mutex::new(date_format),
            date_format_items: Mutex::new(Vec::new()),
            auto_update_check: Mutex::new(auto_update_check),
            auto_update_item: Mutex::new(None),
            logs_tab: Mutex::new(None),
        })
        .setup(move |app| {
            startup_log("setup");
            // After the single-instance check: only the instance that stays records it.
            test_mode::record_pid();

            let state = app.state::<AppState>();
            state.transfers.remove_stale_temps();
            // Nothing runs yet, and every transfer restarts from zero, so
            // multipart uploads recorded by an earlier session can go.
            for task in state.transfers.list() {
                abort_recorded_upload(app.handle(), &state, &task);
            }
            let system = CheckMenuItemBuilder::with_id("appearance:system", "System")
                .checked(appearance == AppearanceMode::System)
                .build(app)?;
            let light = CheckMenuItemBuilder::with_id("appearance:light", "Light")
                .checked(appearance == AppearanceMode::Light)
                .build(app)?;
            let dark = CheckMenuItemBuilder::with_id("appearance:dark", "Dark")
                .checked(appearance == AppearanceMode::Dark)
                .build(app)?;
            let appearance_menu = SubmenuBuilder::new(app, "Appearance")
                .items(&[&system, &light, &dark])
                .build()?;
            let mut date_format_items = Vec::new();
            for format in DateFormat::ALL {
                let item = CheckMenuItemBuilder::with_id(
                    format!("date-format:{}", format.as_str()),
                    format.title(),
                )
                .checked(format == date_format)
                .build(app)?;
                date_format_items.push((format, item));
            }
            let mut date_format_menu = SubmenuBuilder::new(app, "Date Format");
            for (_, item) in &date_format_items {
                date_format_menu = date_format_menu.item(item);
            }
            let date_format_menu = date_format_menu.build()?;
            let undo = PredefinedMenuItem::undo(app, None)?;
            let redo = PredefinedMenuItem::redo(app, None)?;
            let separator = PredefinedMenuItem::separator(app)?;
            let cut = PredefinedMenuItem::cut(app, None)?;
            let copy = PredefinedMenuItem::copy(app, None)?;
            let paste = PredefinedMenuItem::paste(app, None)?;
            let select_all = PredefinedMenuItem::select_all(app, None)?;
            let edit_menu = SubmenuBuilder::new(app, "Edit")
                .items(&[&undo, &redo, &separator, &cut, &copy, &paste, &select_all])
                .build()?;
            let view_menu = SubmenuBuilder::new(app, "View")
                .items(&[&appearance_menu, &date_format_menu])
                .build()?;
            let logs_item = MenuItemBuilder::with_id("window:logs", "Logs & Statistics…")
                .accelerator("Ctrl+Alt+L")
                .build(app)?;
            let settings_item = MenuItemBuilder::with_id("window:settings", "Settings…")
                .accelerator("Ctrl+Alt+S")
                .build(app)?;
            let window_menu = SubmenuBuilder::new(app, "Window")
                .items(&[&logs_item, &settings_item])
                .build()?;
            let check_updates = MenuItemBuilder::with_id("help:check-updates", "Check for Updates…")
                .build(app)?;
            let auto_update = CheckMenuItemBuilder::with_id(
                "help:auto-update",
                "Check for Updates Automatically",
            )
            .checked(auto_update_check)
            .build(app)?;
            let help_menu = SubmenuBuilder::new(app, "Help")
                .items(&[&check_updates, &auto_update])
                .build()?;
            let menu = MenuBuilder::new(app)
                .items(&[&edit_menu, &view_menu, &window_menu, &help_menu])
                .build()?;
            app.set_menu(menu)?;
            *state
                .menu_items
                .lock()
                .map_err(|_| "Appearance menu is locked.".to_string())? =
                Some(AppearanceMenuItems {
                    system,
                    light,
                    dark,
                });
            *state
                .date_format_items
                .lock()
                .map_err(|_| "Date format menu is locked.".to_string())? = date_format_items;
            *state
                .auto_update_item
                .lock()
                .map_err(|_| "Update menu is locked.".to_string())? = Some(auto_update);

            match app.get_webview_window("main") {
                Some(window) => {
                    let scale = window.scale_factor().unwrap_or(1.0);
                    let before = window.inner_size();
                    let _ = window.set_size(tauri::Size::Physical(tauri::PhysicalSize::new(
                        (1120.0 * scale).round() as u32,
                        (650.0 * scale).round() as u32,
                    )));
                    let after = window.inner_size();
                    startup_log(&format!(
                        "main window exists; scale={scale}; inner {before:?} -> {after:?}"
                    ));
                    let _ = window.show();
                    let _ = window.set_focus();
                }
                None => {
                    startup_log("main window missing; creating it");
                    tauri::WebviewWindowBuilder::new(app, "main", tauri::WebviewUrl::default())
                        .title("Bucket Manager")
                        .inner_size(1120.0, 650.0)
                        .min_inner_size(900.0, 560.0)
                        .build()?;
                }
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            if window.label() != "main" {
                return;
            }
            match event {
                // Warn before quitting with transfers in progress. Their state
                // is saved, but running work restarts from zero next time.
                tauri::WindowEvent::CloseRequested { api, .. } => {
                    let running = window
                        .try_state::<AppState>()
                        .map(|state| state.transfers.list().iter().filter(|task| task.status == "running").count())
                        .unwrap_or(0);
                    if running > 0 {
                        api.prevent_close();
                        let window = window.clone();
                        window
                            .dialog()
                            .message(format!(
                                "{running} transfer(s) are still running. Quit anyway? They will be stopped and can be resumed next time."
                            ))
                            .title("Quit Bucket Manager?")
                            .parent(&window)
                            .kind(MessageDialogKind::Warning)
                            .buttons(MessageDialogButtons::OkCancelCustom("Quit".into(), "Cancel".into()))
                            .show(move |quit| {
                                if quit {
                                    let _ = window.destroy();
                                }
                            });
                    }
                }
                // Closing the main window quits the app, Logs window included.
                tauri::WindowEvent::Destroyed => window.app_handle().exit(0),
                _ => {}
            }
        })
        .on_menu_event(|app, event| handle_menu_event(app, event.id().as_ref()))
        .invoke_handler(tauri::generate_handler![
            list_transfers,
            enqueue_upload,
            enqueue_download,
            pause_transfer,
            resume_transfer,
            cancel_transfer,
            retry_transfer,
            get_appearance,
            get_date_format,
            get_auto_update_check,
            open_update_download,
            fetch_release_feed,
            get_logs,
            get_logging_settings,
            save_logging_settings,
            export_logs,
            reveal_logs,
            get_statistics,
            clear_statistics,
            take_logs_tab,
            list_accounts,
            save_account,
            delete_account,
            test_connection,
            list_buckets,
            create_bucket,
            delete_bucket,
            list_objects,
            delete_object,
            create_folder,
            start_cross_account_transfer,
            test_menu_action,
            test_mode::test_dialog_open,
            test_mode::test_dialog_save,
            test_mode::test_dialog_confirm
        ])
        .run(context);

    match result {
        Ok(()) => startup_log("run returned Ok"),
        Err(error) => {
            startup_log(&format!("run returned error: {error}"));
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod date_format_tests {
    use super::DateFormat;

    #[test]
    fn every_date_format_round_trips_through_its_stored_name() {
        for format in DateFormat::ALL {
            assert_eq!(DateFormat::parse(format.as_str()), Some(format));
        }
        assert_eq!(DateFormat::parse("bogus"), None);
    }
}

#[cfg(test)]
mod update_tests {
    use super::is_trusted_download;

    /// Hits GitHub; run with `cargo test release_feed -- --ignored`.
    #[tokio::test]
    #[ignore]
    async fn release_feed_downloads_over_tls() {
        let xml = super::fetch_feed(super::RELEASES_FEED_URL).await.expect("feed");
        assert!(xml.contains("<feed") && xml.contains("/releases/tag/"));
    }

    #[test]
    fn update_downloads_only_open_from_github_over_https() {
        assert!(is_trusted_download(
            "https://github.com/allenhack638/bucket-manager/releases/download/v1/setup.exe"
        ));
        assert!(!is_trusted_download("https://github.com/someone/else/releases/download/x.exe"));
        assert!(!is_trusted_download(
            "https://raw.githubusercontent.com/allenhack638/bucket-manager/x"
        ));
        assert!(!is_trusted_download(
            "https://github.com/allenhack638/bucket-manager/../../evil/x"
        ));
        assert!(!is_trusted_download(
            "https://user@github.com/allenhack638/bucket-manager/x"
        ));
        assert!(!is_trusted_download("http://github.com/o/r"));
        assert!(!is_trusted_download("https://github.com.evil.example/x"));
        assert!(!is_trusted_download("file:///C:/Windows/System32/calc.exe"));
        assert!(!is_trusted_download("not a url"));
    }
}
