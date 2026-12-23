# Changelog

## [Unreleased]

## Windows preview 0.2.3 — 2026-12-24

- Clicking Cancel when asked to delete files, remove an account or clear statistics now cancels; before, the action went ahead anyway. A quick double-click no longer asks twice.
- Closing the filter shows every file again, and a copy or move of a file that grew after it was queued now uses the right upload method (no more failures above 5 GB).
- Cancelled or paused transfers no longer flash back to "running", retrying a failed large copy cleans up its old partial upload, and statistics show the size actually copied.

## 1.1.5 — 2026-12-13

- Copy then Paste into the same folder makes a numbered copy ("name (2).ext") instead of an error.
- Cut then Paste into the same folder leaves the files where they are, with no error.
- Error messages (such as a refused Copy to…) no longer disappear when a just-finished transfer refreshes the folder.

## 1.1.4 — 2026-12-13

- Open (Enter, the toolbar and the context menu) opens every ticked file, asking first when more than 10 are ticked.
- Copy to…, Move to… and Paste ask whether to Keep Both (a numbered name such as “report (2).pdf”), Replace or Skip when files already exist at the destination; same-account Copy to… and Move to… no longer overwrite existing files silently.
- The Logs and Statistics account filters list accounts that share a name separately (numbered), so each one can be filtered on its own.

## 1.1.3 — 2026-12-12

- macOS releases are signed with a stable certificate, so updates no longer ask for the login Keychain password for each saved account. The first signed update asks one last time; click Always Allow.
- The account menu opens below its button with every account visible, instead of being pushed off the top of the screen when an account near the end is selected.
- Accounts that share a name are listed separately in the account menu and in Copy to… / Move to…, so copies and moves go to the account you chose.

## 1.1.2 — 2026-12-12

- Clicking or double-clicking a file no longer selects it; only the checkbox selects. A double-click opens the file or folder.

## Windows preview 0.2.2 — 2026-12-12

- Clicking or double-clicking a file no longer selects it; only the checkbox selects. A double-click opens the file or folder.

## 1.1.1 — 2026-11-15

- Check for Updates falls back to GitHub's releases feed when GitHub limits API requests (common on office networks and VPNs), instead of failing with "GitHub is limiting requests".

## Windows preview 0.2.1 — 2026-11-15

- Check for Updates falls back to GitHub's releases feed when GitHub limits API requests (common on office networks and VPNs), instead of failing with "GitHub is limiting requests".

## 1.1.0 — 2026-11-15

- Quarantine downloaded objects so Gatekeeper checks them before they can open.
- Remove the pre-rebrand data import and unused SmithyStreams and futures-util dependencies.
- Label the admin passcode Keychain item and document how to reset a forgotten passcode.
- Copy Share Link creates a presigned download link for an object, valid for 1 hour, 1 day, or 7 days (Files menu and object context menu).
- Share links sign the endpoint's port, so links work on self-hosted servers such as MinIO on :9000.
- The Versions tab lists an object's history as a table; restore any previous version, permanently delete a version, or remove a delete marker to undelete the object.
- Disabled link-style buttons now draw gray text and icons instead of looking clickable.
- Files → Show Deleted Objects (⇧⌘.) lists objects hidden by a delete marker as dimmed rows, and Undelete brings them back by removing the marker.
- Rename, Move, and Paste handle `+` in object keys correctly on AWS and never overwrite an existing object; right-click and version actions always act on the row you chose.
- Downloads never overwrite each other or replace a local folder: colliding names get a numbered suffix, and a leftover partial download is never reused.
- The Tasks list keeps its selection while transfers run, queueing large folders no longer freezes the app, finished transfers only refresh the folder they changed, and browsing never waits behind bulk deletes or uploads.
- Row checkboxes now select rows for every action; Restore Version keeps the storage class and encryption key and explains why versions over 5 GB or still in Glacier can't be restored; Undelete removes stacked delete markers.
- Choose how dates are shown: month-first 12-hour, day-first 24-hour, ISO, or the system's own format (Mac: Options; Windows: View → Date Format).
- Clicking a row checkbox adds or removes just that row instead of clearing the selection, and empty sizes read "0 bytes" instead of "Zero KB".
- The status bar counts "items" rather than "files" (folders included), Download and Delete stay greyed out until something they can act on is selected, and empty folders inside very large folders show "0 bytes" instead of "—".
- Check for Updates (Mac: Bucket Manager menu; Windows: Help menu) shows when a newer release is on GitHub, with its notes and a Download button; an optional once-a-day check announces each new version once (Mac: Options; Windows: Help → Check for Updates Automatically).
- The Add/Edit Account sheet looks and works the same from the sidebar and from Storage Accounts, sizes itself so every field (including Addressing and SSL) is visible, and key fields no longer show spelling, completion or password AutoFill popups over the secret.
- Edit Account no longer saves and closes when you click from one field to another; only Return or Save changes saves.

## Windows preview 0.2.0 — 2026-11-15

- Moving a folder no longer deletes files before they are copied; Pause works for downloads, same-named downloads no longer corrupt each other, transfer history survives crashes, and a second launch focuses the running app.
- Object names are cleaned before they reach the Save dialog, so a name shaped like a network path can no longer make Windows contact another server.
- Failed or interrupted multipart uploads are always cleaned up instead of leaving billed parts behind, and files larger than 78 GiB now upload.
- The Logs window can be reopened after closing it, closing the main window quits the app (asking first if transfers are running), errors show the S3 code and message instead of "service error", and AWS buckets in another region open correctly.
- The Tasks list no longer reorders under the cursor, finished uploads only refresh the folder they changed and keep the selection, F5 and Ctrl+R refresh instead of resetting the app, and at most four transfers run at once.
- Remove an account from the Edit account dialog, and delete an empty bucket from the sidebar (type its name to confirm).
- Downloads carry the Mark-of-the-Web so SmartScreen checks them, account settings are saved crash-safely, the unused diagnostic logging controls are removed, and Session statistics no longer mix in all-time totals.
- A click outside the account or Copy/Move dialog no longer closes it and discards what was typed, and Esc closes it.
- Choose how dates are shown: month-first 12-hour, day-first 24-hour, ISO, or the system's own format (Mac: Options; Windows: View → Date Format).
- Check for Updates (Mac: Bucket Manager menu; Windows: Help menu) shows when a newer release is on GitHub, with its notes and a Download button; an optional once-a-day check announces each new version once (Mac: Options; Windows: Help → Check for Updates Automatically).

## Windows preview 0.1.4 — 2026-10-24

- Add queued cross-account copy and move.
- Add **Window → Logs & Statistics…** and **Window → Settings…** with audit logs, request metrics, logging retention settings, export, and reveal-log actions.

## Windows preview 0.1.3 — 2026-10-24

- Add a persistent Windows transfer queue with live progress events, pause/resume/cancel/retry, and task persistence across relaunch.
- Add multipart uploads above 16 MiB with 8 MiB parts, per-part progress, completion, and scoped abort on failure/cancel.
- Add streamed downloads with byte progress and atomic temporary-file replacement.
- Add the Tasks inspector table and active transfer controls to the Windows UI.
- Verified a 21 MiB multipart upload/download against fake S3 and real MEGA S4 (`test-bucket` and `test-bucket-2`) with byte-identical SHA-256 hashes.
- Verified pause/cancel/resume and queue persistence across relaunch against fake S3.

## Windows preview 0.1.2 — 2026-10-24

- Add a persisted Windows-native **View → Appearance** menu with System, Light, and Dark modes matching the macOS app.
- Apply appearance changes immediately, persist the selection in `%APPDATA%\BucketManager\appearance.txt`, and initialize the UI from the saved mode.
- Keep the Windows content layout and proportions from 0.1.1.

## Windows preview 0.1.1 — 2026-10-24

- Match the macOS browser layout and spacing in the Windows app.
- Use the same 321 px sidebar, 24 px path bar, 24 px table header, 18 px rows, 30 px action bar, 28 px inspector tabs, and 40 px transfer footer.
- Add account, breadcrumb, empty-state, table, action-bar, inspector-tab, and transfer-footer styling from the macOS reference.
- Scale the window to the macOS logical size on high-DPI displays.
- Add create-bucket support and verify account creation, Credential Manager storage, bucket listing, and object browsing on Windows.

## Windows preview 0.1.0 — 2026-10-24

- Add a Windows Tauri 2 application in `windows/` with a React UI and Rust S3 backend.
- Support multiple accounts, Windows Credential Manager secrets, custom endpoints, regions, bucket-scoped credentials, and path-style addressing.
- Add bucket and folder browsing, paginated listings, upload, download, create folder, and recursive folder delete.
- Add Windows CI and a `windows-v*` release workflow for NSIS and MSI installers.
- Document that multipart transfers, the transfer queue, cross-account copy/move, inspector tabs, logs/statistics, and drag and drop remain future parity work.

## 1.0.0 — 2026-10-24

- Fix empty-state panels and custom-drawn chrome rendering with dark colors when the app appearance differs from the system appearance.
- Add queued cross-account copy and move with a destination account/bucket picker.
- Expand selected folders recursively and preserve relative paths.
- Preserve content type and user metadata through the relay path.
- Verify the destination size before deleting a move source; keep the source on verification, transport, cancellation, or source-mutation failures.
- Refuse self-moves, duplicate destination keys, and existing destination objects with a best-effort preflight check.
- Add cross-account clipboard paste with the same conflict and self-move protections.
- Scope multipart aborts to the copy's own destination upload and reclaim paused copy uploads during orphan cleanup.
- Persist copy metadata across relaunch and register copy staging files for orphan cleanup.
- Add a second fake S3 endpoint and exhaustive cross-account E2E coverage for copy, move, folders, clipboard, failures, cancellation, multipart aborts, and credential redaction.
- Extend real-provider acceptance with two-bucket copy/move and a 20 MiB cross-account multipart copy.
- Remove disabled bucket-administration menu placeholders and track them in `docs/BACKLOG.md`.
- Document cross-account behavior, safety rules, limitations, and test coverage.

## 0.2.1 — 2026-10-23

- Add light and dark README screenshots for the browser, Logs & Statistics, and edit-account sheet.
- Correct macOS Gatekeeper instructions for current macOS: use Privacy & Security → Open Anyway or remove quarantine for this app.
- Make the release SHA-256 file portable by recording only the DMG filename.
- Publish the open-source release workflow and source-build distribution guidance.

## 0.2.0 — 2026-10-23

- **Crash-orphan cleanup**: startup removes stale download temp files and queue-state temp files, and aborts multipart state that has no matching transfer task.

- Add multipart uploads above 16 MiB with 8 MiB parts, four concurrent parts, pause/resume, retry from completed parts, abort-on-cancel, and changed-file invalidation.
- Persist multipart part state in an owner-only JSON file and resume after re-adding the same file/key.
- Persist the transfer queue across relaunch; restore paused/failed tasks, validate source size and modification time, and resolve account credentials only when resuming.
- Harden queue persistence with atomic 0600 writes, partial-record recovery with a corrupt backup, automatic debounced saves, refreshed credentials on every start, and reentrant-pump/concurrency guards.
- Download into a temporary 0600 file, verify the received length, and atomically replace the destination only on success; partial downloads resume with Range/ETag validation and cancellation removes only the temporary file.
- Report and persist multipart progress per completed part instead of waiting for a whole batch.
- Harden after independent review: pump no longer strands queued tasks after synchronous start failures, throttle slots are handed off without over-admission, cancellation is recognized after SDK errors, credentials are dropped on stopped/failed transfers, multipart source fingerprints are rechecked before batches and completion, queue-state recovery is audited, and failed log exports are reported instead of audited as success.
- Move buckets into a flat sidebar list with an account picker.
- Keep folder and object navigation exclusively in the right pane.
- Add draggable column dividers.
- Normalize icon sizes and align the app icon with the macOS icon grid.
- Add CI, Dependabot, and a unified local verification script.
- Remove compiler and concurrency warnings from the app target.
- Bound the S3 listing cache and reduce formatter allocations.
- Parallelize bulk delete/copy while respecting the global request throttle.
- Limit destructive keyboard shortcuts to the object table.
- Implement the object filter/search control with ⌘F and filtered empty states.
- Restore the full keyboard shortcut set for the custom in-window menu bar.
- Accept files and folders dropped from Finder as uploads.
- Render image previews instead of showing an image placeholder.
- Download and delete selected folders recursively, preserving nested paths and invalidating caches.
- Validate S3-compatible endpoints; require HTTPS for remote hosts.
- Enable Hardened Runtime for all packaged builds and exclude debug harnesses/diagnostic env overrides from release builds via conditional compilation.
- Remove the obsolete account-tree model, unused theme tokens, and unused UI helpers.
- Add a real S3-protocol acceptance harness with automatic test data cleanup.
- Send small uploads with an explicit Content-Length for stricter S3-compatible servers.
- Fix custom endpoint and path-style controls staying hidden when editing S3-compatible accounts.
- Add regression coverage for account edit, endpoint changes, type switching, update, and removal.
- Support bucket-scoped credentials by letting accounts specify one bucket and skip ListBuckets.
- Test Connection checks the configured bucket directly for bucket-scoped accounts.
- Add structured JSONL diagnostic and audit logging with levels, categories, filtering, live tail, redacted export, and owner-only retention.
- Add always-on audit events for accounts, buckets, objects, transfers, folders, settings, and app lifecycle.
- Add per-account/bucket/operation request counters with session and all-time statistics.
- Add a Logs & Statistics window with logging settings; diagnostic logging defaults off.
- Instrument every S3 request with duration, bytes, outcome, and redacted error context without logging credentials, authorization headers, or signatures.
- Add a Keychain-backed admin passcode gate for logs/statistics, the Event Log inspector, export, clearing, and logging settings; destructive actions require a fresh prompt.
- Add passcode creation and change flows, five-minute authorization sessions, and audited unlock failures.
- Do not cache failed object-tag loads; ACL, version, and preview data remain deliberately uncached.
