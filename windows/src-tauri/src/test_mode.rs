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

/// Writes this process's id to `<profile>/app.pid`, so the lab can stop
/// exactly its own instance and never a real one.
pub fn record_pid() {
    if let Some(profile) = profile() {
        let _ = std::fs::create_dir_all(&profile);
        let _ = std::fs::write(profile.join("app.pid"), std::process::id().to_string());
    }
}

/// wry's own default, which any override must keep.
const WRY_DEFAULT_ARGS: &str = "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection";

/// The WebView2 user data folder and browser arguments for every window in
/// the lab. msedgedriver asks for a DevTools port through the
/// `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS` / `WEBVIEW2_USER_DATA_FOLDER`
/// variables, but the runtime ignores them when the app passes its own
/// options (Tauri always does), so the app applies them itself. All windows
/// must share one folder and argument list to share one WebView2 browser.
pub fn webview_overrides() -> Option<(PathBuf, String)> {
    let profile = profile()?;
    let folder = std::env::var_os("WEBVIEW2_USER_DATA_FOLDER")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| profile.join("webview2"));
    let extra = std::env::var("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS").unwrap_or_default();
    Some((folder, merge_browser_args(WRY_DEFAULT_ARGS, &extra)))
}

/// Applies `webview_overrides` to the windows declared in tauri.conf.json.
pub fn apply_to_config(config: &mut tauri::Config) {
    let Some((folder, args)) = webview_overrides() else {
        return;
    };
    for window in &mut config.app.windows {
        window.data_directory = Some(folder.clone());
        window.additional_browser_args = Some(args.clone());
    }
}

/// Joins two argument lists, folding every `--disable-features=` into one
/// switch (Chromium only honours the last one).
fn merge_browser_args(base: &str, extra: &str) -> String {
    let mut features: Vec<&str> = Vec::new();
    let mut others: Vec<&str> = Vec::new();
    for token in base.split_whitespace().chain(extra.split_whitespace()) {
        match token.strip_prefix("--disable-features=") {
            Some(list) => features.extend(list.split(',').filter(|item| !item.is_empty())),
            None if !others.contains(&token) => others.push(token),
            None => {}
        }
    }
    features.dedup();
    let mut result = Vec::new();
    if !features.is_empty() {
        result.push(format!("--disable-features={}", features.join(",")));
    }
    result.extend(others.into_iter().map(str::to_string));
    result.join(" ")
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

/// The lab's answer to the next OK/Cancel question: the first line of
/// `<profile>/dialog/confirm.txt` ("ok" or anything else for Cancel), consumed
/// on read; no queued answer means Cancel. Each question is appended to
/// `confirm-log.txt` so the lab can check its wording. `None` outside the lab,
/// so the app shows the native dialog.
#[tauri::command]
pub fn test_dialog_confirm(message: String) -> Option<bool> {
    use std::io::Write;
    let directory = profile()?.join("dialog");
    let _ = std::fs::create_dir_all(&directory);
    let queue = directory.join("confirm.txt");
    let contents = std::fs::read_to_string(&queue).unwrap_or_default();
    let mut lines = contents.lines();
    let answer = lines.next().map(str::trim).unwrap_or_default() == "ok";
    let rest: Vec<&str> = lines.collect();
    if rest.is_empty() {
        let _ = std::fs::remove_file(&queue);
    } else {
        let _ = std::fs::write(&queue, rest.join("\n"));
    }
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(directory.join("confirm-log.txt"))
    {
        let _ = writeln!(log, "{}", message.replace('\n', "\\n"));
    }
    Some(answer)
}

#[cfg(test)]
mod tests {
    use super::merge_browser_args;

    #[test]
    fn merges_disabled_features_into_one_switch() {
        assert_eq!(
            merge_browser_args(
                "--disable-features=msWebOOUI,msPdfOOUI",
                "--remote-debugging-port=0 --disable-features=Prewarm --no-first-run"
            ),
            "--disable-features=msWebOOUI,msPdfOOUI,Prewarm --remote-debugging-port=0 --no-first-run"
        );
        assert_eq!(merge_browser_args("--disable-features=a", ""), "--disable-features=a");
    }
}
