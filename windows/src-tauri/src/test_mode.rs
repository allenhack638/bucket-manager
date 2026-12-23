//! Test-only isolation for the Windows UI end-to-end lab (`windows/e2e`).
//!
//! When `BM_TEST_PROFILE` names a directory, the app keeps everything it would
//! write under `%APPDATA%` / `%LOCALAPPDATA%` inside that directory instead,
//! and suffixes its Windows Credential Manager service name, so a test run can
//! never read or change a real user's accounts, secrets, settings or logs.
//! It also lets the lab stand in for the native file dialogs (which WebDriver
//! cannot drive) and for menu clicks. When the variable is unset or empty,
//! every function here returns exactly what the app used before.

use std::path::PathBuf;

const PROFILE_VAR: &str = "BM_TEST_PROFILE";

/// The isolated profile directory, only while the lab runs the app.
pub fn profile() -> Option<PathBuf> {
    std::env::var_os(PROFILE_VAR)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

/// `dirs::config_dir()` (`%APPDATA%`), or the profile's `config` folder.
pub fn config_dir() -> Option<PathBuf> {
    match profile() {
        Some(profile) => Some(profile.join("config")),
        None => dirs::config_dir(),
    }
}

/// `dirs::data_local_dir()` (`%LOCALAPPDATA%`), or the profile's `local` folder.
pub fn data_local_dir() -> Option<PathBuf> {
    match profile() {
        Some(profile) => Some(profile.join("local")),
        None => dirs::data_local_dir(),
    }
}

/// The Credential Manager service, namespaced per test profile.
pub fn keyring_service(base: &str) -> String {
    match profile() {
        Some(profile) => {
            let name = profile
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_default();
            format!("{base}.e2e-test.{name}")
        }
        None => base.to_string(),
    }
}

/// Paths the lab queued for the next Upload dialog (one per line in
/// `<profile>/dialog/open.txt`, consumed on read; no file means "cancelled").
/// `None` outside the lab, so the app shows the native dialog.
#[tauri::command]
pub fn test_dialog_open() -> Option<Vec<String>> {
    let file = profile()?.join("dialog").join("open.txt");
    let contents = std::fs::read_to_string(&file).unwrap_or_default();
    let _ = std::fs::remove_file(&file);
    Some(
        contents
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .map(str::to_string)
            .collect(),
    )
}

/// Where the lab's Save dialog "chooses": `<profile>/downloads/<name>`.
/// `None` outside the lab, so the app shows the native dialog.
#[tauri::command]
pub fn test_dialog_save(default_name: String) -> Option<String> {
    let directory = profile()?.join("downloads");
    let _ = std::fs::create_dir_all(&directory);
    let name = std::path::Path::new(&default_name)
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "download".into());
    Some(directory.join(name).to_string_lossy().into_owned())
}
