#if DEBUG
import AppKit

/// Headless interaction checks for the dialog controllers. These call the same
/// action methods the buttons call, so validation, save, and cancel behavior are
/// exercised without a screen-recording or accessibility permission.
@MainActor
enum UITest {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .aqua)

        var passed = 0
        var failed = 0
        func check(_ condition: Bool, _ name: String) {
            if condition {
                passed += 1
                print("UITEST PASS  \(name)")
            } else {
                failed += 1
                print("UITEST FAIL  \(name)")
            }
        }

        // The account sheet is the same size whichever window opens it, and
        // every field for the chosen type is visible without scrolling.
        let sizing = AddAccountWindowController(account: nil, secret: nil, onSave: { _, _ in }, onCancel: {})
        var sheetSizes: [NSSize] = []
        for parentSize in [NSSize(width: 1120, height: 650), NSSize(width: 760, height: 460)] {
            let parent = NSWindow(contentRect: NSRect(origin: .zero, size: parentSize), styleMask: [.titled], backing: .buffered, defer: false)
            sizing.present(in: parent)
            sheetSizes.append(sizing.window?.contentLayoutRect.size ?? .zero)
            sizing.testCancel()
        }
        check(sheetSizes.count == 2 && sheetSizes[0] == sheetSizes[1]
                  && abs(sheetSizes[0].width - AddAccountWindowController.contentSize.width) <= 20,
              "the account sheet is the same size whatever window opens it")
        check(sizing.testFormFitsWithoutScrolling, "every Amazon S3 account field is visible without scrolling")
        // Not tied to a short parent window, so only the screen limits it.
        let growing = AddAccountWindowController(account: nil, secret: nil, onSave: { _, _ in }, onCancel: {})
        growing.testSelectKind(.amazonS3)
        let amazonHeight = growing.window?.contentLayoutRect.height ?? 0
        growing.testSelectKind(.compatible)
        // On a short screen (such as CI's) the sheet stops at the screen limit
        // and the form scrolls instead.
        let screenLimit = (NSScreen.main?.visibleFrame.height ?? 900) - 80
        let compatibleHeight = growing.window?.contentLayoutRect.height ?? 0
        check(compatibleHeight > amazonHeight
                  && (growing.testFormFitsWithoutScrolling || abs(compatibleHeight - screenLimit) <= 1),
              "switching to S3-compatible grows the sheet so endpoint, bucket, addressing and SSL all show")
        growing.testSelectKind(.amazonS3)
        check(growing.window?.contentLayoutRect.height == amazonHeight, "switching back to Amazon S3 shrinks the sheet again")
        // A short window low on the screen caps the sheet so Save stays visible.
        let lowParent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        let capped = AddAccountWindowController(account: nil, secret: nil, onSave: { _, _ in }, onCancel: {})
        capped.present(in: lowParent)
        capped.testSelectKind(.compatible)
        let screenBottom = (lowParent.screen ?? NSScreen.main)?.visibleFrame.minY ?? 0
        check((capped.window?.frame.minY ?? -1) >= screenBottom - 1,
              "the account sheet never runs past the bottom of the screen")
        capped.testCancel()
        check(sizing.testLiteralFieldsHaveNoTextHelpers, "key, region and endpoint fields have no completion or AutoFill helpers")
        let literalEditor = NSTextView()
        literalEditor.isContinuousSpellCheckingEnabled = true
        literalEditor.isAutomaticSpellingCorrectionEnabled = true
        literalEditor.isAutomaticTextCompletionEnabled = true
        AddAccountWindowController.makeLiteral(literalEditor)
        check(!literalEditor.isContinuousSpellCheckingEnabled && !literalEditor.isAutomaticSpellingCorrectionEnabled
                  && !literalEditor.isAutomaticTextCompletionEnabled && !literalEditor.isAutomaticTextReplacementEnabled
                  && literalEditor.inlinePredictionType == .no,
              "editing a key turns off spelling, autocorrect, completion and prediction popups")

        var saved: (Account, String?)?
        var cancelled = false
        let add = AddAccountWindowController(
            account: nil,
            secret: nil,
            onSave: { account, secret in saved = (account, secret) },
            onCancel: { cancelled = true }
        )

        add.testFill(name: "", access: "", secret: "", region: "us-east-1", endpoint: "", kind: .amazonS3)
        add.testSave()
        check(saved == nil && !add.testErrorText.isEmpty, "required fields block save")

        let testSecret = UUID().uuidString
        add.testFill(name: "Test Account", access: "AKIA" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)), secret: testSecret, region: "us-east-1", endpoint: "", kind: .amazonS3)
        add.testSave()
        check(saved?.0.displayName == "Test Account", "valid save emits account")
        check(saved?.1 == testSecret, "valid save emits secret")
        check(add.testErrorText.isEmpty, "successful save clears the error")

        saved = nil
        let compatible = AddAccountWindowController(
            account: nil,
            secret: nil,
            onSave: { account, secret in saved = (account, secret) },
            onCancel: {}
        )
        compatible.testFill(name: "Compatible", access: "KEY", secret: UUID().uuidString, region: "us-east-1", endpoint: "", kind: .compatible)
        compatible.testSave()
        check(saved == nil && !compatible.testErrorText.isEmpty, "compatible account requires an endpoint")

        compatible.testFill(
            name: "Compatible", access: "KEY", secret: UUID().uuidString, region: "us-east-1",
            endpoint: "https://s3.example.com", kind: .compatible, bucket: "example-bucket"
        )
        compatible.testSave()
        check(saved?.0.endpoint == "https://s3.example.com", "compatible endpoint is saved")
        check(saved?.0.bucket == "example-bucket", "bucket-scoped account saves its bucket")

        let existing = Account(
            displayName: "Existing",
            accessKeyID: "KEY",
            kind: .compatible,
            region: "us-east-1",
            endpoint: "https://old.example.com"
        )
        var edited: (Account, String?)?
        let accountStore = AccountStore(
            inMemoryAccounts: [existing],
            secrets: [existing.id: UUID().uuidString]
        )
        var renamed = existing
        renamed.displayName = "Renamed Account"
        try? accountStore.update(renamed, secret: nil)
        check(accountStore.account(id: existing.id)?.displayName == "Renamed Account",
              "account metadata update is persisted")
        accountStore.remove(renamed)
        check(accountStore.accounts.isEmpty, "account removal deletes the account")

        let editSheet = AddAccountWindowController(
            account: existing,
            secret: UUID().uuidString,
            onSave: { account, secret in edited = (account, secret) },
            onCancel: {}
        )
        check(editSheet.testEndpointControlsVisible,
              "editing a compatible account exposes endpoint controls")
        check(editSheet.testBucketControlVisible,
              "editing a compatible account exposes the bucket field")
        editSheet.testFill(
            name: "Existing", access: "KEY", secret: "", region: "us-east-1",
            endpoint: "https://new.example.com", kind: .compatible, bucket: "new-bucket"
        )
        editSheet.testSave()
        check(edited?.0.endpoint == "https://new.example.com",
              "editing an account saves the changed endpoint")
        check(edited?.0.bucket == "new-bucket", "editing an account saves the bucket")
        check(edited?.1 == nil, "blank secret keeps the existing Keychain secret")

        let scopedAccount = Account(
            displayName: "Bucket Scoped", accessKeyID: "KEY", kind: .compatible,
            endpoint: "https://s3.example.com", bucket: "only-bucket"
        )
        let scopedStore = AccountStore(inMemoryAccounts: [scopedAccount])
        let scopedModel = BrowserModel(accounts: scopedStore)
        scopedModel.selectAccount(scopedAccount)
        check(scopedModel.buckets.map(\.name) == ["only-bucket"],
              "bucket-scoped account skips ListBuckets")
        check(!scopedModel.isLoadingBuckets,
              "bucket-scoped account does not wait for ListBuckets")

        let typeSheet = AddAccountWindowController(
            account: existing, secret: UUID().uuidString,
            onSave: { _, _ in }, onCancel: {}
        )
        typeSheet.testFill(
            name: "Existing", access: "KEY", secret: "", region: "us-east-1",
            endpoint: "", kind: .amazonS3
        )
        check(!typeSheet.testEndpointControlsVisible,
              "Amazon S3 mode hides custom endpoint controls")
        typeSheet.testFill(
            name: "Existing", access: "KEY", secret: "", region: "us-east-1",
            endpoint: "https://new.example.com", kind: .compatible
        )
        check(typeSheet.testEndpointControlsVisible,
              "switching back to compatible restores endpoint controls")

        let cancelSheet = AddAccountWindowController(
            account: nil,
            secret: nil,
            onSave: { _, _ in failed += 1; print("UITEST FAIL  cancel triggered save") },
            onCancel: { cancelled = true }
        )
        cancelSheet.testCancel()
        check(cancelled, "cancel emits cancel callback")

        var destination: String?
        let crumbs = BreadcrumbView(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        crumbs.onNavigate = { destination = $0 }
        crumbs.setPath(bucket: "my-bucket", prefix: "originals/2026/")
        crumbs.layout()
        func press(_ label: String) -> Bool {
            guard let button = crumbs.subviews.compactMap({ $0 as? NSButton })
                .first(where: { ($0.accessibilityLabel() ?? $0.title) == label }) else { return false }
            button.performClick(nil)
            return true
        }
        check(press("Open folder originals"), "breadcrumb exposes parent segments")
        check(destination == "originals/", "breadcrumb navigates to the parent prefix")
        destination = nil
        check(press("Open bucket my-bucket"), "breadcrumb exposes the bucket segment")
        check(destination == "", "breadcrumb navigates to the bucket root")
        destination = nil
        check(press("Current folder 2026"), "breadcrumb exposes the current segment")
        check(destination == nil, "current breadcrumb segment does not navigate")

        let marker = S3Item.listed(key: "new-folder/", size: 0, lastModified: nil, storageClass: "STANDARD", eTag: "x")
        check(marker.kind == .folder, "trailing-slash markers are folders")
        check(marker.displayName == "new-folder", "folder markers hide the trailing slash")
        check(S3Key.safeLocalName("..") == "_", "download names cannot escape the directory")
        check(S3Key.safeLocalName("a/b") == "a_b", "download names cannot contain separators")
        check(S3Key.safeRelativePath("photos/2026/a.jpg") == "photos/2026/a.jpg",
              "recursive downloads preserve safe nested paths")
        check(S3Key.safeRelativePath("../../etc/passwd") == "_/_/etc/passwd",
              "recursive downloads cannot escape the destination")
        check((try? EndpointValidator.normalized("s3.example.com", useSSL: true)) == "https://s3.example.com",
              "bare endpoints are upgraded to HTTPS")
        check((try? EndpointValidator.normalized("http://127.0.0.1:9000", useSSL: false)) != nil,
              "plain HTTP is allowed for loopback endpoints")
        check((try? EndpointValidator.normalized("http://s3.example.com", useSSL: false)) == nil,
              "plain HTTP is rejected for remote endpoints")
        check((try? EndpointValidator.normalized("https://user:pass@example.com", useSSL: true)) == nil,
              "endpoint userinfo is rejected")
        check((try? EndpointValidator.normalized("ftp://example.com", useSSL: true)) == nil,
              "non-HTTP endpoint schemes are rejected")
        check((try? EndpointValidator.normalized("https://example.com/path?q=1", useSSL: true)) == nil,
              "endpoint query strings are rejected")

        check(S3Key.parentPrefix(of: "folder/sub/item.txt") == "folder/sub/",
              "object keys resolve to their parent prefix")
        check(S3Key.parentPrefix(of: "folder/sub/") == "folder/",
              "folder keys resolve to their parent prefix")
        let accessDenied = NSError(
            domain: "Test",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "AccessDenied"]
        )
        check(S3ErrorPresenter.message(for: accessDenied).contains("Access denied"),
              "S3 errors map to a user-facing message")

        var secretReads = 0
        let cacheAccount = Account(displayName: "Cache", accessKeyID: "K", kind: .amazonS3)
        let cacheStore = AccountStore(
            inMemoryAccounts: [cacheAccount],
            secretLoader: { _ in
                secretReads += 1
                return "cache-secret"
            }
        )
        _ = try? cacheStore.secret(for: cacheAccount)
        _ = try? cacheStore.secret(for: cacheAccount)
        check(secretReads == 1, "secret loader runs once per account per launch")

        let demoStore = AccountStore(inMemoryAccounts: [])
        let demoModel = BrowserModel(accounts: demoStore)
        demoModel.loadDemoData()
        if let demoItem = demoModel.items.first(where: { $0.kind == .object }) {
            demoModel.setSelection([demoItem.key])
            check(!demoModel.inspectorLoaded("properties", for: demoItem), "inspector metadata starts unloaded")
            demoModel.loadDemoDetails()
            check(demoModel.inspectorLoaded("properties", for: demoItem), "properties cache is keyed to the selected object")
            check(demoModel.inspectorLoaded("tags", for: demoItem), "tags cache is keyed to the selected object")

            let panel = VersionsPanel(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
            panel.update(demoModel.versions)
            check(!panel.restoreButton.isEnabled && !panel.deleteButton.isEnabled,
                  "version actions are disabled until a version is selected")
            let rows: [(Int, Bool, String)] = demoModel.versions.enumerated().map { index, version in
                (index, !version.isLatest && !version.isDeleteMarker, VersionsPanel.stateTitle(version))
            }
            for (row, canRestore, title) in rows {
                panel.select(row: row)
                check(panel.restoreButton.isEnabled == canRestore && panel.deleteButton.isEnabled,
                      "\(title) version: restore \(canRestore ? "enabled" : "disabled"), delete enabled")
            }
            var restored: ObjectVersion?
            panel.onRestore = { restored = $0 }
            if let previous = demoModel.versions.firstIndex(where: { !$0.isLatest && !$0.isDeleteMarker }) {
                panel.select(row: previous)
                panel.restoreButton.onClick?()
                check(restored?.id == demoModel.versions[previous].id, "restore passes the selected version")
            }
            panel.update(demoModel.versions)
            check(panel.selectedVersion?.id == restored?.id, "refreshing the history keeps the selection")
        }

        demoModel.applyShowDeleted(true)
        let deletedRow = demoModel.items.first(where: \.isDeleted)
        check(deletedRow != nil && demoModel.statusText.contains("1 deleted"),
              "show deleted adds dimmed rows and counts them in the status bar")
        if let deletedRow {
            demoModel.setSelection([deletedRow.key])
            demoModel.copySelectionToClipboard(cut: false)
            check(!demoModel.hasClipboard, "deleted rows are never copied to the clipboard")
            check(demoModel.sizeText(for: deletedRow) == "—", "deleted rows show no size")
        }
        demoModel.applyShowDeleted(false)
        check(!demoModel.items.contains(where: \.isDeleted), "hiding deleted objects removes their rows")
        demoModel.setSelection([])

        check(demoModel.buckets.count == 16, "account buckets are exposed for the sidebar")
        check(demoModel.buckets.contains { $0.name == "my-photos" },
              "the sidebar bucket list contains account buckets")
        demoModel.setFilter("IMG_7072")
        check(demoModel.visibleItems.count == 1, "filtering narrows the object list")
        check(demoModel.statusText.contains("of"), "filtered status reports the visible and total counts")
        demoModel.setSelection(Set(demoModel.visibleItems.map(\.key)))
        demoModel.setFilter("IMG_7071")
        check(demoModel.selection.isEmpty, "filtering clears selections that are no longer visible")
        demoModel.setFilter("")
        check(demoModel.visibleItems.count == demoModel.items.count,
              "clearing the filter restores every object")

        let locationOne = Account(displayName: "One", accessKeyID: "A", kind: .amazonS3)
        let locationTwo = Account(displayName: "Two", accessKeyID: "B", kind: .amazonS3)
        let locationStore = AccountStore(inMemoryAccounts: [locationOne, locationTwo])
        let locationModel = BrowserModel(accounts: locationStore)
        locationModel.openLocation(accountID: locationTwo.id, bucket: "bucket-two", prefix: "folder/sub/")
        check(locationModel.selectedAccount?.id == locationTwo.id, "folder selection switches to the folder's account")
        check(locationModel.selectedBucket == "bucket-two", "folder selection switches to the folder's bucket")
        check(locationModel.prefix == "folder/sub/", "folder selection sets the full prefix")
        check(locationModel.items.isEmpty, "folder selection clears the previous listing")

        let switchAccount = Account(displayName: "Switch", accessKeyID: "KEY", kind: .amazonS3)
        let switchStore = AccountStore(inMemoryAccounts: [switchAccount])
        let switchModel = BrowserModel(accounts: switchStore)
        switchModel.selectBucket("new-bucket")
        check(switchModel.selectedBucket == "new-bucket", "bucket selection changes immediately")
        check(switchModel.prefix.isEmpty, "bucket selection resets the prefix immediately")
        check(switchModel.items.isEmpty, "bucket selection clears the previous listing immediately")

        // Manage Accounts -> Edit, driven with real click and key events:
        // moving between fields and typing must never save or close the
        // sheet; only Return saves and only Cancel discards.
        do {
            let original = Account(displayName: "Probe", accessKeyID: "KEY", kind: .compatible, endpoint: "https://s3.example.com")
            let flowStore = AccountStore(inMemoryAccounts: [original], secrets: [original.id: "secret"])
            let flowModel = BrowserModel(accounts: flowStore)
            let flow = MainWindowController(accounts: flowStore, model: flowModel)
            let main = flow.window!
            func spin(_ seconds: Double = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
            flow.presentStorageAccounts()
            spin()
            (main.attachedSheet?.windowController as? StorageAccountsWindowController)?.testEdit(row: 0)
            spin()
            let editorWindow = main.attachedSheet
            let editor = editorWindow?.windowController as? AddAccountWindowController
            check(editorWindow?.title == "Edit Account", "Manage Accounts > Edit opens the account sheet on the main window")
            if let editor, let ew = editorWindow {
                func click(_ field: NSTextField) {
                    let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
                    let now = ProcessInfo.processInfo.systemUptime
                    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now, windowNumber: ew.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now, windowNumber: ew.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
                    NSApp.postEvent(up, atStart: false)
                    ew.sendEvent(down)
                    spin(0.15)
                }
                func key(_ characters: String, code: UInt16) {
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: ew.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                        NSApp.sendEvent(event)
                    }
                    spin(0.15)
                }
                for index in [0, 1, 2, 3, 0] {
                    click(editor.testField(index))
                    key("x", code: 7)
                }
                check(main.attachedSheet === ew && flowStore.accounts[0].displayName == "Probe",
                      "clicking between fields and typing in Edit Account never saves or closes it")
                click(editor.testField(0))
                key("\r", code: 36)
                check(main.attachedSheet?.title == "Storage Accounts"
                          && flowStore.accounts[0].displayName.hasPrefix("Probe")
                          && flowStore.accounts[0].displayName != "Probe",
                      "Return saves the edited account and returns to Storage Accounts")
            }
            // Esc discards an edit.
            let savedName = flowStore.accounts[0].displayName
            (main.attachedSheet?.windowController as? StorageAccountsWindowController)?.testEdit(row: 0)
            spin()
            if let escWindow = main.attachedSheet, escWindow.title == "Edit Account",
               let escEditor = escWindow.windowController as? AddAccountWindowController {
                escWindow.makeFirstResponder(escEditor.testField(0))
                for (characters, code) in [("z", UInt16(6)), ("\u{1b}", UInt16(53))] {
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: escWindow.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                        NSApp.sendEvent(event)
                    }
                    spin(0.15)
                }
                spin()
                check(main.attachedSheet?.title == "Storage Accounts" && flowStore.accounts[0].displayName == savedName,
                      "Esc closes Edit Account without saving and returns to Storage Accounts")
            } else {
                check(false, "Esc closes Edit Account without saving and returns to Storage Accounts")
            }
            (main.attachedSheet?.windowController as? StorageAccountsWindowController)?.closeSheet()
            spin()

            // Add from the sidebar: typing and clicking around never adds an
            // account until Add is confirmed.
            flow.presentAddAccount()
            spin()
            if let addWindow = main.attachedSheet, let addEditor = addWindow.windowController as? AddAccountWindowController {
                // Every required field filled, so any stray save would succeed.
                addEditor.testFill(name: "New", access: "K", secret: "S", region: "us-east-1", endpoint: "", kind: .amazonS3)
                for index in [0, 1, 3, 2, 0] {
                    let field = addEditor.testField(index)
                    let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
                    let now = ProcessInfo.processInfo.systemUptime
                    NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now, windowNumber: addWindow.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!, atStart: false)
                    addWindow.sendEvent(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now, windowNumber: addWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
                    spin(0.15)
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        NSApp.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: addWindow.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!)
                    }
                    spin(0.15)
                }
                check(main.attachedSheet === addWindow && flowStore.accounts.count == 1,
                      "clicking between fields and typing in Add Account never adds an account")
                addEditor.testCancel()
                spin()
                check(main.attachedSheet == nil && flowStore.accounts.count == 1, "Cancel in Add Account adds nothing")
            } else {
                check(false, "clicking between fields and typing in Add Account never adds an account")
            }
        }

        let chromeStore = AccountStore(inMemoryAccounts: [])
        let chrome = MainWindowController(
            accounts: chromeStore,
            model: BrowserModel(accounts: chromeStore)
        )
        check(chrome.window?.standardWindowButton(.closeButton)?.isHidden == false,
              "native close traffic light is visible")
        check(chrome.window?.standardWindowButton(.miniaturizeButton)?.isHidden == false,
              "native minimize traffic light is visible")
        check(chrome.window?.standardWindowButton(.zoomButton)?.isHidden == false,
              "native zoom traffic light is visible")
        check((chrome.window?.standardWindowButton(.closeButton)?.frame.minX ?? 999) < 60,
              "native traffic lights are on the left")
        check(chrome.window?.styleMask.contains(.fullSizeContentView) == true,
              "full-size content keeps the custom chrome")
        check(Theme.Metrics.trafficLightInset >= 78, "titlebar reserves space for traffic lights")
        check(Theme.Icon.toolbar.size == 16 && Theme.Icon.toolbar.weight == .regular,
              "toolbar icon token follows the standard 16 pt size")
        check(Theme.Icon.action.size == 14, "action icon token follows the standard 14 pt size")
        check(Theme.Icon.row.size == 16 && Theme.Icon.status.size == 12,
              "table and status icon tokens follow their standard sizes")
        check(Theme.Icon.emptyState.size == 32 && Theme.Metrics.brandIconSize == 38,
              "empty-state and account-brand icons use their standard sizes")
        check(Theme.Icon.sortIndicator.weight == .semibold,
              "sort indicator weight is formalized")

        let metricKey = FolderStatsKey(accountID: UUID(), bucket: "bucket", prefix: "metrics/")
        let loading = FolderStatsSnapshot(key: metricKey, record: nil, state: .loading)
        check(loading.sizeText == "…", "folder size shows a loading ellipsis")
        let record = FolderStatsRecord(
            accountID: metricKey.accountID, bucket: metricKey.bucket, prefix: metricKey.prefix,
            size: 1024, objectCount: 3, newestObjectDate: Date(), computedAt: Date(), partial: false
        )
        let ready = FolderStatsSnapshot(key: metricKey, record: record, state: .ready)
        check(!ready.sizeText.isEmpty, "ready folder size is rendered")
        let partial = FolderStatsSnapshot(
            key: metricKey,
            record: FolderStatsRecord(
                accountID: metricKey.accountID, bucket: metricKey.bucket, prefix: metricKey.prefix,
                size: 1024, objectCount: 3, newestObjectDate: nil, computedAt: Date(), partial: true
            ),
            state: .partial
        )
        check(partial.sizeText.hasPrefix("≥"), "partial folder size is marked")
        let failedSnapshot = FolderStatsSnapshot(key: metricKey, record: nil, state: .failed("Access denied"))
        check(failedSnapshot.sizeText == "—", "failed folder size is a dash")

        let store = AccountStore(inMemoryAccounts: [
            Account(displayName: "One", accessKeyID: "A", kind: .amazonS3),
            Account(displayName: "Two", accessKeyID: "B", kind: .compatible, endpoint: "https://example.com")
        ])
        let model = BrowserModel(accounts: store)
        let storage = StorageAccountsWindowController(accounts: store, model: model)
        storage.reload()
        check(storage.testRowCount() == 2, "storage manager shows every account")
        var requested: [Account?] = []
        storage.onEditAccount = { requested.append($0) }
        storage.testAdd()
        storage.testEdit(row: 1)
        check(requested.count == 2 && requested[0] == nil && requested[1]?.displayName == "Two",
              "Storage Accounts hands Add and Edit to the shared account sheet")
        storage.select(accountID: store.accounts[0].id)
        check(storage.testSelectedRow == 0, "Storage Accounts reselects the account just added or edited")
            var customButtonPressed = false
            let customButton = FlatButton("Test action", style: .action)
            customButton.onClick = { customButtonPressed = true }
            check(customButton.accessibilityRole() == .button,
                  "custom action button exposes the button role")
            check(customButton.accessibilityPerformPress() && customButtonPressed,
                  "custom action button performs its action through accessibility")

            let header = ColumnHeaderView(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
            let headerWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 24),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            headerWindow.contentView = header
            header.columns = [
                HeaderColumn(id: "name", title: "Name", width: 200, alignment: .left),
                HeaderColumn(id: "size", title: "Size", width: 100, alignment: .right)
            ]
            var sortedColumn: String?
            header.onSort = { sortedColumn = $0 }
            var resizedColumn: String?
            var resizedWidth: CGFloat = 0
            header.onResize = { id, width in
                resizedColumn = id
                resizedWidth = width
            }
            func mouse(_ type: NSEvent.EventType, x: CGFloat, window: NSWindow) -> NSEvent? {
                NSEvent.mouseEvent(
                    with: type,
                    location: NSPoint(x: x, y: 12),
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: 1
                )
            }
            if let down = mouse(.leftMouseDown, x: 200, window: headerWindow),
               let drag = mouse(.leftMouseDragged, x: 240, window: headerWindow),
               let up = mouse(.leftMouseUp, x: 240, window: headerWindow) {
                header.mouseDown(with: down)
                header.mouseDragged(with: drag)
                header.mouseUp(with: up)
            }
            check(resizedColumn == "name" && abs(resizedWidth - 240) < 1,
                  "column dividers resize their table column")
            check(sortedColumn == nil, "dragging a divider does not trigger sorting")
            check(header.columns.first?.width == 240,
                  "the header and table column widths stay synchronized")
            let headerChildren = header.accessibilityChildren() ?? []
            check(headerChildren.count == 2,
                  "each table column exposes a sort accessibility element")
            if let sizeElement = headerChildren.last as? NSAccessibilityElement {
                check(sizeElement.accessibilityLabel() == "Sort by Size",
                      "sort accessibility element names its column")
                check(sizeElement.accessibilityPerformPress() && sortedColumn == "size",
                      "sort accessibility element performs the sort action")
            }
            let tabButton = FlatButton("Event Log", style: .tab)
            check(tabButton.accessibilityRole() == .radioButton,
                  "inspector tabs expose the radio-button role")

            let menuButton = FlatButton("Tools", style: .menu)
            var menuOpened = false
            menuButton.onClick = { menuOpened = true }
            check(menuButton.accessibilityPerformPress() && menuOpened,
                  "menu buttons can be opened through accessibility")

            let tabStrip = TabStripView(frame: .zero)
            check(tabStrip.accessibilityRole() == .tabGroup,
                  "inspector tab strip exposes the tab-group role")

            let passcodePassword = UUID().uuidString
            if let passcode = try? PasscodeHasher.make(password: passcodePassword),
               let secondPasscode = try? PasscodeHasher.make(password: passcodePassword, iterations: 10) {
                check(passcode.salt.count == 16 && passcode.hash.count == 32,
                      "admin passcode uses a salted 256-bit verifier")
                check(PasscodeHasher.verify(passcodePassword, against: passcode),
                      "admin passcode verifier accepts the correct passphrase")
                check(!PasscodeHasher.verify(UUID().uuidString, against: passcode),
                      "admin passcode verifier rejects a wrong passphrase")
                check(passcode.hash != secondPasscode.hash,
                      "admin passcode verifiers are salted per creation")
            } else {
                check(false, "admin passcode salt generation succeeds")
            }
            let quarantineProbe = FileManager.default.temporaryDirectory
                .appendingPathComponent("s3c-quarantine-\(UUID().uuidString).terminal")
            FileManager.default.createFile(atPath: quarantineProbe.path, contents: Data())
            S3Service.markQuarantined(quarantineProbe)
            let quarantine = try? quarantineProbe.resourceValues(forKeys: [.quarantinePropertiesKey])
            check(quarantine?.quarantineProperties?[kLSQuarantineAgentNameKey as String] as? String == "Bucket Manager",
                  "downloaded objects are quarantined before they can be opened")
            try? FileManager.default.removeItem(at: quarantineProbe)

            AdminAuthSession.shared.lock()
            check(!AdminAuthSession.shared.isUnlocked, "admin authorization starts locked")
            AdminAuthSession.shared.unlock()
            check(AdminAuthSession.shared.isUnlocked, "admin authorization unlocks the session")
            AdminAuthSession.shared.lock()

            let logDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("s3c-log-test-\(UUID().uuidString)", isDirectory: true)
            // One fixed name, cleared before and after, so runs do not leave
            // a settings file each; scripts/test.sh deletes the file.
            let defaultsName = "BucketManagerLoggingTests"
            let testDefaults = UserDefaults(suiteName: defaultsName) ?? .standard
            testDefaults.removePersistentDomain(forName: defaultsName)
            let logStore = LogStore(directoryURL: logDirectory, defaults: testDefaults)
            let initialSettings = logStore.currentSettings()
            check(!initialSettings.diagnosticsEnabled, "diagnostic logging defaults off")
            check(initialSettings.auditEnabled, "audit logging defaults on")

            logStore.log(.info, category: .app, event: "test.disabled", message: "hidden")
            logStore.audit(event: "test.audit", message: "visible audit")
            logStore.flush()
            let defaultRecords = logStore.recent()
            check(defaultRecords.contains { $0.event == "test.audit" },
                  "audit records are written while diagnostics are off")
            check(!defaultRecords.contains { $0.event == "test.disabled" },
                  "diagnostic records are suppressed by default")

            var enabled = initialSettings
            enabled.diagnosticsEnabled = true
            enabled.minimumLevel = .debug
            enabled.includeObjectKeys = false
            logStore.updateSettings(enabled)
            logStore.log(
                .debug,
                category: .s3Request,
                event: "test.request",
                message: "request",
                accountID: UUID(),
                accountName: "Test",
                bucket: "bucket",
                key: "private/key.txt",
                operation: "ListObjectsV2",
                outcome: "success",
                metadata: [
                    "Authorization": "super-secret-value",
                    "x-amz-security-token": "super-secret-value"
                ]
            )
            logStore.flush()
            let diagnosticRecords = logStore.recent()
            check(diagnosticRecords.contains { $0.event == "test.request" },
                  "enabled diagnostics write structured records")
            check(diagnosticRecords.first { $0.event == "test.request" }?.key == nil,
                  "object keys are redacted when disabled")
            check(diagnosticRecords.first { $0.event == "test.request" }?.metadata["Authorization"] == "<redacted>",
                  "authorization metadata is redacted")
            let diagnosticFiles = (try? FileManager.default.contentsOfDirectory(
                at: logDirectory, includingPropertiesForKeys: nil
            )) ?? []
            let diagnosticFile = diagnosticFiles.first { $0.lastPathComponent.hasPrefix("diagnostic-") }
            let diagnosticText = diagnosticFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            check(!diagnosticText.contains("super-secret-value"),
                  "redacted secrets never reach disk")
            let permissions = diagnosticFile.flatMap {
                (try? FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? NSNumber)?
                    .intValue
            } ?? 0
            check(permissions == 0o600, "diagnostic log files are owner-only")

            var rotationSettings = logStore.currentSettings()
            rotationSettings.diagnosticsEnabled = true
            rotationSettings.minimumLevel = .trace
            rotationSettings.maxFileBytes = 200
            rotationSettings.diagnosticRetentionDays = 1
            let oldLog = logDirectory.appendingPathComponent("diagnostic-2000-01-01.jsonl")
            try? Data("{}\n".utf8).write(to: oldLog)
            logStore.updateSettings(rotationSettings)
            logStore.flush()
            check(!FileManager.default.fileExists(atPath: oldLog.path),
                  "retention removes expired diagnostic files")
            for index in 0..<10 {
                logStore.log(
                    .info, category: .app, event: "rotation.\(index)",
                    message: String(repeating: "x", count: 300)
                )
            }
            logStore.flush()
            let rotatedFiles = (try? FileManager.default.contentsOfDirectory(
                at: logDirectory, includingPropertiesForKeys: nil
            )) ?? []
            check(rotatedFiles.contains { $0.lastPathComponent.hasSuffix(".jsonl.1") },
                  "size rotation keeps a backup log file")

            enabled.minimumLevel = .error
            logStore.updateSettings(enabled)
            logStore.log(.warning, category: .app, event: "test.warning", message: "filtered")
            logStore.flush()
            check(!logStore.recent().contains { $0.event == "test.warning" },
                  "minimum log level filters lower-severity records")

            let metricsURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("s3c-metrics-test-\(UUID().uuidString).json")
            let metrics = RequestMetricsStore(fileURL: metricsURL)
            let metricsAccount = Account(
                displayName: "Metrics Test",
                accessKeyID: "KEY",
                kind: .compatible,
                endpoint: "https://example.com"
            )
            metrics.record(
                account: metricsAccount, bucket: "alpha", operation: "ListObjectsV2",
                outcome: "success", durationMs: 12, bytes: 100
            )
            metrics.record(
                account: metricsAccount, bucket: "alpha", operation: "GetObject",
                outcome: "failure", durationMs: 30
            )
            let metricSnapshot = metrics.snapshot()
            check(metricSnapshot.contains { $0.operation == "ListObjectsV2" && $0.count == 1 && $0.bytes == 100 },
                  "request metrics aggregate per operation")
            check(metricSnapshot.contains { $0.operation == "GetObject" && $0.failures == 1 },
                  "request metrics count failures")
            metrics.flush()
            let metricsPermissions = (try? FileManager.default.attributesOfItem(
                atPath: metricsURL.path
            )[.posixPermissions] as? NSNumber)?.intValue ?? 0
            check(metricsPermissions == 0o600, "request metrics file is owner-only")
            let reopenedMetrics = RequestMetricsStore(fileURL: metricsURL)
            let reloadedMetrics = reopenedMetrics.snapshot()
            check(reloadedMetrics.contains { $0.operation == "ListObjectsV2" && $0.count == 1 },
                  "request metrics persist across store reload")
            check(reloadedMetrics.allSatisfy { $0.sessionCount == 0 },
                  "request metric session counts reset on reload")
            reopenedMetrics.clear()
            check(reopenedMetrics.snapshot().isEmpty, "request metrics can be cleared")
            reopenedMetrics.record(
                account: metricsAccount, bucket: "alpha", operation: "ListObjectsV2",
                outcome: "success", durationMs: 8, bytes: 50
            )
            let logsWindow = LogsWindowController(logStore: logStore, metricsStore: reopenedMetrics)
            logsWindow.reloadForTesting()
            check(logsWindow.testVisibleLogCount > 0,
                  "logs window loads persisted audit records")
            check(logsWindow.testMetricRowCount > 0,
                  "logs window loads request statistics")
            logsWindow.testSetSearch("no-such-record-\(UUID().uuidString)")
            check(logsWindow.testVisibleLogCount == 0,
                  "logs search filters records")
            logsWindow.testSetSearch("test.audit")
            check(logsWindow.testVisibleLogCount > 0,
                  "logs search finds matching records")
            logsWindow.window?.close()

            try? FileManager.default.removeItem(at: logDirectory)
            try? FileManager.default.removeItem(at: metricsURL)
            testDefaults.removePersistentDomain(forName: defaultsName)

        let queueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bm-queue-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        let queueSource = queueDir.appendingPathComponent("source.bin")
        try? Data(repeating: 0x41, count: 100).write(to: queueSource)
        let sourceModified = (try? FileManager.default.attributesOfItem(atPath: queueSource.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970
        let queueAccount = Account(
            displayName: "Queue Test",
            accessKeyID: "QUEUEKEY",
            kind: .compatible,
            endpoint: "https://queue.example.test"
        )
        let queueStoreURL = queueDir.appendingPathComponent("transfer-queue.json")
        let queueStore = TransferQueueStore(fileURL: queueStoreURL)
        let validUpload = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "source.bin", localPath: queueSource.path,
            size: 100, bytesDone: 20, status: .paused, error: nil,
            fileModified: sourceModified
        )
        let runningUpload = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "running.bin", localPath: queueSource.path,
            size: 100, bytesDone: 40, status: .running, error: nil
        )
        let queuedDownload = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .download,
            bucket: "alpha", key: "download.bin", localPath: queueDir.appendingPathComponent("download.bin").path,
            size: 200, bytesDone: 0, status: .queued, error: nil
        )
        let missingUpload = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "missing.bin", localPath: queueDir.appendingPathComponent("missing.bin").path,
            size: 50, bytesDone: 10, status: .failed, error: "old failure"
        )
        let pausedMissing = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "paused-missing.bin", localPath: queueDir.appendingPathComponent("paused-missing.bin").path,
            size: 50, bytesDone: 10, status: .paused, error: nil
        )
        let changedSize = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "changed-size.bin", localPath: queueSource.path,
            size: 101, bytesDone: 5, status: .paused, error: nil,
            fileModified: sourceModified
        )
        let sameSizeChanged = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "same-size-changed.bin", localPath: queueSource.path,
            size: 100, bytesDone: 5, status: .paused, error: nil,
            fileModified: sourceModified.map { $0 - 10 }
        )
        let completedTask = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .upload,
            bucket: "alpha", key: "done.bin", localPath: queueSource.path,
            size: 10, bytesDone: 10, status: .completed, error: nil
        )
        queueStore.save([validUpload, runningUpload, queuedDownload, missingUpload, pausedMissing, changedSize, sameSizeChanged, completedTask])
        let queueMode = (try? FileManager.default.attributesOfItem(atPath: queueStoreURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(queueMode == 0o600, "queue state file is owner-only")

        let restoredQueue = TransferQueue(stateStore: TransferQueueStore(fileURL: queueStoreURL), credentialProvider: nil)
        check(restoredQueue.tasks.count == 7, "completed/canceled transfer tasks are not restored")
        if let restoredRunning = restoredQueue.tasks.first(where: { $0.key == "running.bin" }) {
            check(restoredRunning.status == .paused, "running transfer restores paused")
        } else {
            check(false, "running transfer restores paused")
        }
        if let restoredQueued = restoredQueue.tasks.first(where: { $0.key == "download.bin" }) {
            check(restoredQueued.status == .paused, "queued transfer restores paused")
            check(restoredQueued.accountID == queueAccount.id, "restored transfer keeps its account id")
        } else {
            check(false, "queued transfer restores paused")
            check(false, "restored transfer keeps its account id")
        }
        if let restoredFailed = restoredQueue.tasks.first(where: { $0.key == "missing.bin" }) {
            check(restoredFailed.status == .failed, "failed transfer keeps failed state")
            check(restoredFailed.error == "old failure", "failed transfer keeps its error")
        } else {
            check(false, "failed transfer keeps failed state")
            check(false, "failed transfer keeps its error")
        }
        if let restoredUpload = restoredQueue.tasks.first(where: { $0.key == "source.bin" }) {
            check(restoredUpload.bytesDone == 20, "restored upload keeps completed bytes")
            check(restoredUpload.status == .paused, "restored upload is paused")
            check(restoredUpload.id == validUpload.id, "restored upload keeps its task id")
        } else {
            check(false, "restored upload keeps completed bytes")
            check(false, "restored upload is paused")
            check(false, "restored upload keeps its task id")
        }
        if let changed = restoredQueue.tasks.first(where: { $0.key == "changed-size.bin" }) {
            check(changed.status == .failed, "changed upload source is not silently resumed")
            check(changed.error?.contains("changed") == true, "changed upload source explains the failure")
        } else {
            check(false, "changed upload source is not silently resumed")
            check(false, "changed upload source explains the failure")
        }
        if let sameSize = restoredQueue.tasks.first(where: { $0.key == "same-size-changed.bin" }) {
            check(sameSize.status == .failed, "same-size edited upload is rejected by modification time")
        } else {
            check(false, "same-size edited upload is rejected by modification time")
        }
        if let missing = restoredQueue.tasks.first(where: { $0.key == "paused-missing.bin" }) {
            check(missing.status == .failed, "missing upload source is not silently resumed")
            check(missing.error?.isEmpty == false, "missing upload source gets an actionable error")
        } else {
            check(false, "missing upload source is not silently resumed")
            check(false, "missing upload source gets an actionable error")
        }
        restoredQueue.flushPersistence()
        let roundTrip = queueStore.load()
        check(roundTrip.count == 7, "flushed queue omits completed tasks")
        check(!roundTrip.contains { $0.key == "done.bin" }, "completed task is never persisted")
        let queueText = (try? String(contentsOf: queueStoreURL, encoding: .utf8)) ?? ""
        check(!queueText.contains(queueAccount.accessKeyID), "queue state never contains credentials")

        let noProviderURL = queueDir.appendingPathComponent("no-provider.json")
        let noProviderStore = TransferQueueStore(fileURL: noProviderURL)
        noProviderStore.save([validUpload])
        let noProviderQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: noProviderURL),
            credentialProvider: nil
        )
        noProviderQueue.startAll()
        check(noProviderQueue.tasks.first?.status == .failed,
              "restored task without credentials fails safely")
        check(noProviderQueue.tasks.first?.error?.lowercased().contains("credential") == true,
              "restored task without credentials reports the cause")
        check(noProviderQueue.tasks.first?.bytesDone == 20,
              "retry preserves resumable upload progress")
        noProviderQueue.flushPersistence()

        let pumpStoreURL = queueDir.appendingPathComponent("pump-queue.json")
        let pumpStore = TransferQueueStore(fileURL: pumpStoreURL)
        pumpStore.save((0..<6).map { index in
            PersistedTransferTask(
                id: UUID(), accountID: queueAccount.id, direction: .upload,
                bucket: "alpha", key: "pump-\(index).bin", localPath: queueSource.path,
                size: 100, bytesDone: 0, status: .paused, error: nil,
                fileModified: sourceModified
            )
        })
        let pumpQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: pumpStoreURL),
            credentialProvider: nil
        )
        pumpQueue.startAll()
        check(pumpQueue.tasks.allSatisfy { $0.status == .failed },
              "pump keeps draining queued tasks after synchronous start failures")
        check(pumpQueue.tasks.allSatisfy {
            $0.error?.lowercased().contains("credential") == true
        }, "every stranded task reports its start failure")
        pumpQueue.flushPersistence()

        let unreadableURL = queueDir.appendingPathComponent("does-not-exist.bin")
        let unreadableQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: queueDir.appendingPathComponent("unreadable-queue.json")),
            credentialProvider: nil
        )
        unreadableQueue.enqueueUpload(
            account: queueAccount, secret: UUID().uuidString, bucket: "alpha", key: "unreadable.bin", url: unreadableURL
        )
        check(unreadableQueue.tasks.first?.status == .failed,
              "unreadable upload source is rejected at enqueue")
        check(unreadableQueue.tasks.first?.error?.lowercased().contains("readable") == true,
              "unreadable upload source has an actionable error")
        unreadableQueue.flushPersistence()

        let resumeURL = queueDir.appendingPathComponent("resume-queue.json")
        let resumePath = queueDir.appendingPathComponent("resume.bin")
        let resumeTemporary = S3Service.downloadTemporaryURL(for: resumePath)
        try? Data(repeating: 0x44, count: 100).write(to: resumeTemporary)
        let partialDownload = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .download,
            bucket: "alpha", key: "resume.bin",
            localPath: resumePath.path, size: 200, bytesDone: 100,
            status: .paused, error: nil, downloadETag: "\"etag-resume\""
        )
        TransferQueueStore(fileURL: resumeURL).save([partialDownload])
        let resumeQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: resumeURL),
            credentialProvider: nil
        )
        check(resumeQueue.tasks.first?.bytesDone == 100,
              "partial download progress is restored")
        check(resumeQueue.tasks.first?.downloadETag == "\"etag-resume\"",
              "download ETag is restored for range validation")
        check(resumeQueue.tasks.first?.status == .paused,
              "partial download restores paused")
        try? Data("keep destination".utf8).write(to: resumePath)
        if let resumeTask = resumeQueue.tasks.first {
            resumeQueue.cancel(id: resumeTask.id)
        }
        check(!FileManager.default.fileExists(atPath: resumeTemporary.path),
              "canceling a partial download removes its temporary file")
        check(FileManager.default.fileExists(atPath: resumePath.path),
              "canceling a partial download preserves the destination")
        resumeQueue.flushPersistence()

        let cancelPath = queueDir.appendingPathComponent("pre-existing-download.bin")
        try? Data("keep me".utf8).write(to: cancelPath)
        let cancelURL = queueDir.appendingPathComponent("cancel-download-queue.json")
        let cancelStore = TransferQueueStore(fileURL: cancelURL)
        cancelStore.save([
            PersistedTransferTask(
                id: UUID(), accountID: queueAccount.id, direction: .download,
                bucket: "alpha", key: "download.bin", localPath: cancelPath.path,
                size: 20, bytesDone: 0, status: .queued, error: nil
            )
        ])
        let cancelQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: cancelURL),
            credentialProvider: nil
        )
        if let cancelTask = cancelQueue.tasks.first {
            cancelQueue.cancel(id: cancelTask.id)
        }
        check(FileManager.default.fileExists(atPath: cancelPath.path),
              "canceling a queued download preserves an existing destination")
        cancelQueue.flushPersistence()

        let copyTemp = queueDir.appendingPathComponent(
            "BucketManager-Copy-\(UUID().uuidString).tmp"
        )
        try? Data("copy".utf8).write(to: copyTemp)
        let copyDestinationAccount = UUID()
        let copyRecord = PersistedTransferTask(
            id: UUID(), accountID: queueAccount.id, direction: .copy,
            bucket: "alpha", key: "source/copy.txt", localPath: copyTemp.path,
            size: 10, bytesDone: 4, status: .paused, error: nil,
            destinationAccountID: copyDestinationAccount,
            destinationBucket: "archive", destinationKey: "incoming/copy.txt",
            moveSource: true, sourceETag: "\"etag-copy\"",
            destinationUploadID: "upload-copy"
        )
        let copyURL = queueDir.appendingPathComponent("copy-queue.json")
        TransferQueueStore(fileURL: copyURL).save([copyRecord])
        let copyQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: copyURL),
            credentialProvider: nil
        )
        if let restoredCopy = copyQueue.tasks.first {
            check(restoredCopy.direction == .copy, "copy transfer restores its direction")
            check(restoredCopy.status == .paused, "copy transfer restores paused")
            check(restoredCopy.destinationAccountID == copyDestinationAccount,
                  "copy transfer keeps destination account")
            check(restoredCopy.destinationBucket == "archive",
                  "copy transfer keeps destination bucket")
            check(restoredCopy.destinationKey == "incoming/copy.txt",
                  "copy transfer keeps destination key")
            check(restoredCopy.moveSource, "copy transfer keeps move intent")
            check(restoredCopy.destinationUploadID == "upload-copy",
                  "copy transfer keeps destination upload id")
            check(restoredCopy.bytesDone == 0, "copy transfer restarts from zero")
            check(!FileManager.default.fileExists(atPath: copyTemp.path),
                  "copy restore discards its temporary file")
            check(restoredCopy.title.contains("Moving"), "copy transfer title reflects move intent")
        } else {
            check(false, "copy transfer restores its direction")
        }
        copyQueue.flushPersistence()

        let unsafeCopyPath = queueDir.appendingPathComponent("keep-me.txt")
        try? Data("keep".utf8).write(to: unsafeCopyPath)
        let unsafeCopyURL = queueDir.appendingPathComponent("unsafe-copy-queue.json")
        TransferQueueStore(fileURL: unsafeCopyURL).save([
            PersistedTransferTask(
                id: UUID(), accountID: queueAccount.id, direction: .copy,
                bucket: "alpha", key: "source.txt", localPath: unsafeCopyPath.path,
                size: 4, bytesDone: 0, status: .paused, error: nil,
                destinationAccountID: copyDestinationAccount,
                destinationBucket: "archive", destinationKey: "source.txt"
            )
        ])
        let unsafeCopyQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: unsafeCopyURL),
            credentialProvider: nil
        )
        check(FileManager.default.fileExists(atPath: unsafeCopyPath.path),
              "restored copy never deletes an unsafe path")
        check(unsafeCopyQueue.tasks.first?.status == .failed,
              "unsafe restored copy fails safely")
        check(unsafeCopyQueue.tasks.first?.error?.lowercased().contains("invalid") == true,
              "unsafe restored copy reports its invalid path")

        let corruptURL = queueDir.appendingPathComponent("corrupt-queue.json")
        try? Data("not-json".utf8).write(to: corruptURL)
        check(TransferQueueStore(fileURL: corruptURL).load().isEmpty, "corrupt queue state fails safely")

        let mixedURL = queueDir.appendingPathComponent("mixed-queue.json")
        let validData = (try? JSONEncoder().encode([validUpload])) ?? Data()
        var mixedArray = ((try? JSONSerialization.jsonObject(with: validData)) as? [Any]) ?? []
        mixedArray.append(["id": UUID().uuidString, "status": "Bogus"])
        try? JSONSerialization.data(withJSONObject: mixedArray).write(to: mixedURL)
        check(TransferQueueStore(fileURL: mixedURL).load().count == 1,
              "one invalid queue record does not discard valid records")
        check(FileManager.default.fileExists(atPath: mixedURL.path),
              "partially invalid queue state is preserved")
        check(FileManager.default.fileExists(atPath: mixedURL.appendingPathExtension("corrupt").path),
              "partially invalid queue state is backed up")

        let emptyQueue = TransferQueue(
            stateStore: TransferQueueStore(fileURL: queueDir.appendingPathComponent("empty.json")),
            credentialProvider: nil
        )
        check(emptyQueue.tasks.isEmpty, "missing queue state starts empty")
        try? FileManager.default.removeItem(at: queueDir)

        let maintenanceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BucketManager-maintenance-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: maintenanceDir, withIntermediateDirectories: true)
        let orphanTemp = maintenanceDir.appendingPathComponent("orphan.bmdownload")
        let activeTemp = maintenanceDir.appendingPathComponent("active.bmdownload")
        let orphanCopyTemp = maintenanceDir.appendingPathComponent(
            "BucketManager-Copy-\(UUID().uuidString).tmp"
        )
        let unrelatedFile = maintenanceDir.appendingPathComponent("keep.txt")
        try? Data("orphan".utf8).write(to: orphanTemp)
        try? Data("active".utf8).write(to: activeTemp)
        try? Data("copy".utf8).write(to: orphanCopyTemp)
        try? Data("keep".utf8).write(to: unrelatedFile)
        let registryURL = maintenanceDir.appendingPathComponent("download-temps.json")
        let registry = DownloadTempRegistry(fileURL: registryURL)
        registry.register(orphanTemp)
        registry.register(activeTemp)
        registry.register(orphanCopyTemp)
        registry.register(unrelatedFile)
        registry.cleanup(active: [activeTemp.path])
        check(!FileManager.default.fileExists(atPath: orphanTemp.path),
              "orphan download temp file is removed")
        check(!FileManager.default.fileExists(atPath: orphanCopyTemp.path),
              "orphan copy temp file is removed")
        check(FileManager.default.fileExists(atPath: activeTemp.path),
              "active download temp file is preserved")
        check(FileManager.default.fileExists(atPath: unrelatedFile.path),
              "cleanup never removes a non-download file")
        check(DownloadTempRegistry(fileURL: registryURL).registered().map(\.path) == [activeTemp.path],
              "active download temp remains registered")
        let registryAttributes = try? FileManager.default.attributesOfItem(atPath: registryURL.path)
        let registryMode = (registryAttributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(registryMode == 0o600, "download temp registry is owner-only")

        let staleStateDir = maintenanceDir.appendingPathComponent("state", isDirectory: true)
        try? FileManager.default.createDirectory(at: staleStateDir, withIntermediateDirectories: true)
        let staleTemp = staleStateDir.appendingPathComponent(".transfer-queue-old.tmp")
        try? Data("stale".utf8).write(to: staleTemp)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: staleTemp.path
        )
        _ = TransferQueueStore(fileURL: staleStateDir.appendingPathComponent("transfer-queue.json"))
        check(!FileManager.default.fileExists(atPath: staleTemp.path),
              "stale queue atomic-write temporary file is removed")

        let now = Date()
        let activeUploadAccount = UUID()
        let activeUploadTask = {
            var task = TransferTask(
                direction: .upload, bucket: "alpha", key: "active.bin",
                localURL: maintenanceDir.appendingPathComponent("active.bin"), size: 100
            )
            task.accountID = activeUploadAccount
            task.status = .paused
            return task
        }()
        let activeRecord = MultipartUploadRecord(
            accountID: activeUploadAccount, bucket: "alpha", key: "active.bin",
            uploadID: "active-upload", fileSize: 100, fileModified: nil,
            partSize: 8, parts: [], createdAt: now.addingTimeInterval(-600),
            updatedAt: now
        )
        let orphanRecord = MultipartUploadRecord(
            accountID: UUID(), bucket: "alpha", key: "orphan.bin",
            uploadID: "orphan-upload", fileSize: 100, fileModified: nil,
            partSize: 8, parts: [], createdAt: now.addingTimeInterval(-600),
            updatedAt: now.addingTimeInterval(-600)
        )
        var pausedCopy = TransferTask(
            direction: .copy, bucket: "source.bin", key: "source.bin",
            localURL: maintenanceDir.appendingPathComponent("copy.bin"), size: 100
        )
        pausedCopy.destinationAccountID = activeUploadAccount
        pausedCopy.destinationBucket = "alpha"
        pausedCopy.destinationKey = "copy.bin"
        pausedCopy.status = .paused
        let orphanCopyRecord = MultipartUploadRecord(
            accountID: activeUploadAccount, bucket: "alpha", key: "copy.bin",
            uploadID: "copy-upload", fileSize: 100, fileModified: nil,
            partSize: 8, parts: [], createdAt: now.addingTimeInterval(-600),
            updatedAt: now.addingTimeInterval(-600)
        )
        let planned = MultipartOrphanPlanner.orphans(
            records: [activeRecord, orphanRecord, orphanCopyRecord],
            activeUploads: [activeUploadTask, pausedCopy],
            now: now,
            grace: 60
        )
        check(planned.contains { $0.uploadID == "orphan-upload" },
              "multipart orphan planner keeps active uploads")
        check(planned.contains { $0.key == "orphan.bin" },
              "multipart orphan planner finds stale upload state")
        check(planned.contains { $0.uploadID == "copy-upload" },
              "multipart orphan planner reclaims paused copy uploads")
        try? FileManager.default.removeItem(at: maintenanceDir)

        // Download destinations never collide.
        let dl = URL(fileURLWithPath: "/tmp/bm-plan", isDirectory: true)
        let noDirs: (URL) -> Bool = { _ in false }
        let plannedPaths = DownloadPlanner.resolve([
            dl.appendingPathComponent("p/x"),
            dl.appendingPathComponent("p/x/y"),
            dl.appendingPathComponent("a_b.txt"),
            dl.appendingPathComponent("a_b.txt"),
            dl.appendingPathComponent("docs/Readme.md"),
            dl.appendingPathComponent("docs/readme.md")
        ], isDirectory: noDirs).map { $0.path.replacingOccurrences(of: dl.path + "/", with: "") }
        check(plannedPaths == ["p/x (2)", "p/x/y", "a_b.txt", "a_b (2).txt", "docs/Readme.md", "docs/readme (2).md"],
              "download planner separates file/folder, sanitised and case-only collisions: \(plannedPaths)")
        let existingDir = DownloadPlanner.resolve(
            [dl.appendingPathComponent("Photos")],
            isDirectory: { $0.lastPathComponent == "Photos" }
        )
        check(existingDir.first?.lastPathComponent == "Photos (2)",
              "a download never replaces an existing local folder")
        let reservedPlan = DownloadPlanner.resolve(
            [dl.appendingPathComponent("report.pdf")],
            reserved: [dl.appendingPathComponent("Report.PDF").path],
            isDirectory: noDirs
        )
        check(reservedPlan.first?.lastPathComponent == "report (2).pdf",
              "a new download never shares a destination with a queued one")
        check(DownloadPlanner.resolve([dl.appendingPathComponent("caf\u{65}\u{301}.txt"),
                                       dl.appendingPathComponent("caf\u{e9}.txt")], isDirectory: noDirs)
                .last?.lastPathComponent == "caf\u{e9} (2).txt",
              "download planner treats Unicode-equivalent names as one file")

        let queuedFolderPlan = DownloadPlanner.resolve(
            [dl.appendingPathComponent("p/x")],
            reserved: [dl.appendingPathComponent("p/x/y").path],
            isDirectory: noDirs
        )
        check(queuedFolderPlan.first?.lastPathComponent == "x (2)",
              "a new download never takes a folder a queued download needs")

        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("bm-preview-test-\(UUID().uuidString)", isDirectory: true)
        let oldPreview = previewRoot.appendingPathComponent("old", isDirectory: true)
        let newPreview = previewRoot.appendingPathComponent("new", isDirectory: true)
        try? FileManager.default.createDirectory(at: oldPreview, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: newPreview, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * 24 * 60 * 60)], ofItemAtPath: oldPreview.path
        )
        BrowserModel.prunePreviews(in: previewRoot)
        check(!FileManager.default.fileExists(atPath: oldPreview.path)
                  && FileManager.default.fileExists(atPath: newPreview.path),
              "opened-file copies older than a day are cleaned up")
        try? FileManager.default.removeItem(at: previewRoot)

        check(DownloadPlanner.resolve([dl.appendingPathComponent("Straße.pdf"),
                                       dl.appendingPathComponent("STRASSE.pdf")], isDirectory: noDirs)
                .last?.lastPathComponent == "STRASSE (2).pdf",
              "download planner uses APFS-style full case folding")
        let underQueuedFile = DownloadPlanner.resolve(
            [dl.appendingPathComponent("p/x/y"), dl.appendingPathComponent("p/x/z")],
            reserved: [dl.appendingPathComponent("p/x").path],
            isDirectory: noDirs
        ).map { $0.path.replacingOccurrences(of: dl.path + "/", with: "") }
        check(underQueuedFile == ["p/x (2)/y", "p/x (2)/z"],
              "a folder named like a queued file is renamed once for every file below it: \(underQueuedFile)")
        let manySame = DownloadPlanner.resolve(
            Array(repeating: dl.appendingPathComponent("same.txt"), count: 3_000), isDirectory: noDirs
        )
        check(Set(manySame.map(\.path)).count == 3_000 && manySame.last?.lastPathComponent == "same (3000).txt",
              "thousands of colliding names stay unique")

        // Undelete removes every delete marker stacked on the latest data.
        let t0 = Date(timeIntervalSince1970: 1_000)
        func version(_ id: String, _ offset: TimeInterval, marker: Bool, latest: Bool = false) -> ObjectVersion {
            ObjectVersion(versionID: id, isLatest: latest, isDeleteMarker: marker, size: marker ? nil : 1,
                          lastModified: t0.addingTimeInterval(offset), eTag: nil, storageClass: nil)
        }
        let stacked = BrowserModel.markersHidingLatestData([
            version("data", 0, marker: false), version("m1", 10, marker: true),
            version("m2", 20, marker: true, latest: true), version("old", -10, marker: true)
        ])
        check(stacked.map(\.versionID) == ["m2", "m1"], "undelete removes every stacked delete marker, newest first")
        check(BrowserModel.markersHidingLatestData([version("data", 0, marker: false, latest: true),
                                                    version("m", -5, marker: true)]).isEmpty,
              "an object whose latest version is data has no hiding markers")

        // Only transfers that change the open folder refresh it.
        let here = UUID()
        var upload = TransferTask(direction: .upload, bucket: "b", key: "docs/a.txt",
                                  localURL: URL(fileURLWithPath: "/tmp/a"), size: 1)
        upload.accountID = here
        check(BrowserModel.transfer(upload, changes: here, bucket: "b", prefix: "docs/"),
              "an upload into the open folder refreshes it")
        check(!BrowserModel.transfer(upload, changes: here, bucket: "b", prefix: "other/"),
              "an upload elsewhere leaves the open folder alone")
        var download = upload
        download.direction = .download
        check(!BrowserModel.transfer(download, changes: here, bucket: "b", prefix: "docs/"),
              "a finished download never reloads the folder")
        var move = TransferTask(direction: .copy, bucket: "b", key: "docs/a.txt",
                                localURL: URL(fileURLWithPath: "/tmp/c"), size: 1)
        move.accountID = here
        move.destinationAccountID = UUID()
        move.destinationBucket = "x"
        move.destinationKey = "y/a.txt"
        move.moveSource = true
        check(BrowserModel.transfer(move, changes: here, bucket: "b", prefix: "docs/"),
              "a move out of the open folder refreshes it")

        // Restore refuses what CopyObject cannot do.
        check(S3Service.restoreBlocker(size: 6 * 1024 * 1024 * 1024) != nil,
              "versions over 5 GB cannot be restored in place")
        check(S3Service.restoreBlocker(size: 10, archived: true) != nil,
              "archived versions cannot be restored without a Glacier restore")
        check(S3Service.restoreBlocker(size: 10) == nil,
              "ordinary and already-restored versions can be restored")

        // Folder sizes refresh for every folder an upload changed.
        check(BrowserModel.folders(between: "", and: "docs/sub/a.txt") == ["docs/", "docs/sub/"]
                  && BrowserModel.folders(between: "docs/", and: "docs/a.txt").isEmpty,
              "uploads invalidate the sizes of the folders that contain them")

        // Short keys are redacted whole, never inside other words.
        check(LogRedactor.replacingWhole("a", in: "Created folder a/ from a.txt") == "Created folder <object key>/ from a.txt",
              "redaction replaces whole keys only")
        check(LogRedactor.replacingWhole("docs/x", in: "Destination already contains docs/x.") ==
                  "Destination already contains <object key>.",
              "redaction still matches a key at the end of a sentence")

        // Object keys never reach stored logs when the setting is off.
        var noKeys = LoggingSettings()
        noKeys.includeObjectKeys = false
        let keyed = LogRecord(level: .info, category: .app, event: "app.log",
                              message: "Renamed docs/a.txt to docs/ab.txt",
                              metadata: LogRedactor.objectKeysMetadata(["docs/a.txt", "docs/ab.txt"])
                                .merging(["sourceKey": "docs/a.txt", "accessKeyId": "AKIA"]) { a, _ in a })
        let redacted = LogRedactor.record(keyed, settings: noKeys)
        check(redacted.message == "Renamed <object key> to <object key>"
                  && redacted.metadata["sourceKey"] == "<object key>"
                  && redacted.metadata["_objectKeys"] == nil,
              "log redaction hides keys inside messages and metadata: \(redacted.message)")
        var withKeys = LoggingSettings()
        withKeys.includeObjectKeys = true
        let kept = LogRedactor.record(keyed, settings: withKeys)
        check(kept.message.contains("docs/ab.txt") && kept.metadata["_objectKeys"] == nil,
              "keys stay when the setting is on, and the internal field is always dropped")

        // Plain HTTP is only for local hosts.
        check(!EndpointValidator.isLocalHost("2001:db8::1") && !EndpointValidator.isLocalHost("[2606:4700::1111]"),
              "public IPv6 addresses are not local")
        check(EndpointValidator.isLocalHost("minio") && EndpointValidator.isLocalHost("fd00::5"),
              "single-label names and private IPv6 stay local")

        // A folder a partial scan never reached shows unknown, not "≥ Zero KB".
        let statsKey = FolderStatsKey(accountID: here, bucket: "b", prefix: "zz/")
        let unreached = FolderStatsSnapshot(key: statsKey, record: FolderStatsRecord(
            accountID: here, bucket: "b", prefix: "zz/", size: 0, objectCount: 0,
            newestObjectDate: nil, computedAt: Date(), partial: true
        ), state: .partial)
        check(unreached.sizeText == "—" && unreached.tooltip?.contains("open this folder") == true,
              "folders past a partial scan's cutoff show as unknown")
        check(FolderStatsScanner.isFullyScanned(prefix: "big/a/", lastKey: "big/m/file.txt")
                  && !FolderStatsScanner.isFullyScanned(prefix: "big/m/", lastKey: "big/m/file.txt")
                  && !FolderStatsScanner.isFullyScanned(prefix: "big/z/", lastKey: "big/m/file.txt")
                  && !FolderStatsScanner.isFullyScanned(prefix: "big/a/", lastKey: nil),
              "a partial scan counts folders that sort before where it stopped in full")
        // "e" + combining accent sorts before a precomposed "é" in bytes,
        // though Swift treats the two as the same character.
        check(FolderStatsScanner.isFullyScanned(prefix: "big/Z/", lastKey: "big/a.txt")
                  && FolderStatsScanner.isFullyScanned(prefix: "big/e\u{301}/", lastKey: "big/\u{E9}.txt"),
              "scan cutoffs compare keys in S3's byte order")
        check(!FolderStatsScanner.isFullyScanned(prefix: "big/a/", lastKey: "big/m/file.txt", bucket: "data--usw2-az1--x-s3"),
              "directory buckets, which list out of order, keep cut-off folders partial")

        // Selecting a row keeps each column's own colour.
        let plain = S3Item(key: "a.txt", kind: .object)
        check(BrowserViewController.textColor(column: "type", item: plain, selected: false) == Theme.Colors.secondaryText
                  && BrowserViewController.textColor(column: "size", item: plain, selected: false) == Theme.Colors.text,
              "Type stays secondary and Size primary when rows are recoloured")

        // Right-click targets the row under the pointer.
        let contextTable = NSTableView()
        contextTable.addTableColumn(NSTableColumn(identifier: .init("c")))
        final class Rows: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 4 }
        }
        let rows = Rows()
        contextTable.dataSource = rows
        contextTable.allowsMultipleSelection = true
        contextTable.reloadData()
        contextTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        BrowserTableView.prepareContextSelection(contextTable, clickedRow: 2)
        check(contextTable.selectedRowIndexes == IndexSet(integer: 2),
              "right-clicking an unselected row selects it")
        contextTable.selectRowIndexes(IndexSet([1, 3]), byExtendingSelection: false)
        BrowserTableView.prepareContextSelection(contextTable, clickedRow: 3)
        check(contextTable.selectedRowIndexes == IndexSet([1, 3]),
              "right-clicking inside a multi-selection keeps it")
        BrowserTableView.prepareContextSelection(contextTable, clickedRow: -1)
        check(contextTable.selectedRowIndexes.isEmpty, "right-clicking empty space clears the selection")

        // Sizes use digits even for zero.
        check(Int64(0).byteString == "0 bytes" && Int64(3).byteString == "3 bytes",
              "an empty size reads 0 bytes, not Zero KB")

        // Check for Updates picks the newest published Mac release.
        check(UpdateChecker.isNewer("1.1.0", than: "1.0.0") && UpdateChecker.isNewer("1.10", than: "1.9.9")
                  && !UpdateChecker.isNewer("1.0", than: "1.0.0") && !UpdateChecker.isNewer("1.0.0", than: "1.1.0")
                  && !UpdateChecker.isNewer("junk", than: "1.0.0"),
              "update versions compare numerically")
        let releasesJSON = """
        [
          {"tag_name": "windows-v9.0.0", "body": "", "draft": false, "prerelease": false,
           "html_url": "https://github.com/allenhack638/bucket-manager/releases/tag/windows-v9.0.0", "assets": []},
          {"tag_name": "macos-v2.0.0", "body": "", "draft": true, "prerelease": false,
           "html_url": "https://github.com/allenhack638/bucket-manager/releases/tag/macos-v2.0.0", "assets": []},
          {"tag_name": "macos-v1.3.0", "body": "", "draft": false, "prerelease": true,
           "html_url": "https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.3.0", "assets": []},
          {"tag_name": "macos-v1.1.0", "body": "  Faster lists.  ", "draft": false, "prerelease": false,
           "html_url": "https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.1.0",
           "assets": [
             {"name": "BucketManager-1.1.0-arm64.dmg.sha256", "browser_download_url": "https://github.com/allenhack638/bucket-manager/releases/download/macos-v1.1.0/BucketManager-1.1.0-arm64.dmg.sha256"},
             {"name": "BucketManager-1.1.0-arm64.dmg", "browser_download_url": "https://github.com/allenhack638/bucket-manager/releases/download/macos-v1.1.0/BucketManager-1.1.0-arm64.dmg"}
           ]},
          {"tag_name": "macos-v1.0.5", "body": "", "draft": false, "prerelease": false,
           "html_url": "https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.0.5", "assets": []}
        ]
        """.data(using: .utf8)!
        let offered = try? UpdateChecker.update(from: releasesJSON, installed: "1.0.0")
        check(offered?.version == "1.1.0" && offered?.notes == "Faster lists."
                  && offered?.downloadURL.lastPathComponent == "BucketManager-1.1.0-arm64.dmg",
              "the update is the newest published Mac release and links its DMG")
        check((try? UpdateChecker.update(from: releasesJSON, installed: "1.1.0")) == .some(nil),
              "no update is offered when the installed version is the newest")
        check(UpdateChecker.isTrustedDownload(URL(string: "https://github.com/allenhack638/bucket-manager/releases/download/x.dmg")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "https://github.com/someone/else/releases/download/x.dmg")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "https://raw.githubusercontent.com/allenhack638/bucket-manager/x")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "https://github.com/allenhack638/bucket-manager/../../evil/x")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "https://github.com/allenhack638/bucket-manager/%2E%2E/x")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "http://github.com/allenhack638/bucket-manager/x")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "https://github.com.evil.example/x")!)
                  && !UpdateChecker.isTrustedDownload(URL(string: "file:///Applications")!),
              "update downloads only open from GitHub over HTTPS")
        check(UpdateChecker.notesExcerpt("# Title\r\n\r\n\r\n## Fixed\r\n- **Bold** and `code`\n```bash\nxattr x\n```") == "Title\n\nFixed\n- Bold and code\nxattr x",
              "release notes show as plain text")
        let feedXML = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/allenhack638/bucket-manager/releases/tag/windows-v0.3.0"/>
            <content type="html">&lt;p&gt;Windows notes&lt;/p&gt;</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.2.0"/>
            <content type="html">&lt;h2&gt;What&amp;#39;s new&lt;/h2&gt;
        &lt;ul&gt;
        &lt;li&gt;&lt;strong&gt;Faster&lt;/strong&gt; lists &amp;amp; uploads&lt;/li&gt;
        &lt;li&gt;Fixes&lt;/li&gt;
        &lt;/ul&gt;</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.1.0"/>
            <content type="html">&lt;p&gt;Older&lt;/p&gt;</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://evil.example/allenhack638/bucket-manager/releases/tag/macos-v9.0.0"/>
            <content type="html">&lt;p&gt;Not GitHub&lt;/p&gt;</content>
          </entry>
        </feed>

        """#.data(using: .utf8)!
        let fromFeed = try? UpdateChecker.update(fromFeed: feedXML, installed: "1.1.0")
        check(fromFeed?.version == "1.2.0"
                  && fromFeed?.downloadURL.absoluteString == "https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.2.0"
                  && fromFeed?.notes == "What's new\n- Faster lists & uploads\n- Fixes",
              "when the GitHub API is limited, the releases feed finds the newest Mac release and its notes")
        check((try? UpdateChecker.update(fromFeed: feedXML, installed: "1.2.0")) == .some(nil),
              "the releases feed reports up to date for the newest version")
        check((try? UpdateChecker.update(fromFeed: Data("<html>Wi-Fi login</html>".utf8), installed: "1.1.0")) == nil,
              "a page that is not the releases feed is an error, never \"up to date\"")
        let prereleaseFeed = Data(#"<feed><entry><link href="https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.3.0-beta.1"/><content type="html"></content></entry><entry><link href="https://github.com/allenhack638/bucket-manager/releases/tag/macos-v1.2.0"/><content type="html"></content></entry></feed>"#.utf8)
        check((try? UpdateChecker.update(fromFeed: prereleaseFeed, installed: "1.1.0"))??.version == "1.2.0",
              "the releases feed never offers a Mac pre-release")
        check(UpdateChecker.htmlToText("<p>Click Done on the<br>\nwarning&nbsp;now &#8594; ok</p>\n<ul><li class=\"task-list-item\">One</li></ul>")
                  == "Click Done on the\nwarning now \u{2192} ok\n- One",
              "feed notes keep wrapped lines together and decode entities")

        // The date format follows the Options choice.
        let savedFormat = UserDefaults.standard.string(forKey: DateDisplayFormat.defaultsKey)
        let sampleDate = Date(timeIntervalSince1970: 1_763_131_693)
        DateDisplayFormat.current = .iso
        let isoText = sampleDate.s3ListString
        DateDisplayFormat.current = .dayFirst24h
        let dayFirstText = sampleDate.s3ListString
        DateDisplayFormat.current = .monthFirst12h
        let monthFirstText = sampleDate.s3ListString
        if let savedFormat {
            UserDefaults.standard.set(savedFormat, forKey: DateDisplayFormat.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: DateDisplayFormat.defaultsKey)
        }
        check(isoText.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil
                  && dayFirstText.range(of: #"^\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil
                  && (monthFirstText.hasSuffix("AM") || monthFirstText.hasSuffix("PM")),
              "dates switch to the format chosen in Options")

        // The account menu opens below its button and lists every account,
        // so choosing one near the end never pushes the list off the screen.
        do {
            let menuAccounts = ["Alpha", "Beta", "Gamma", "Gamma"].map {
                Account(displayName: $0, accessKeyID: "K", kind: .compatible, endpoint: "http://127.0.0.1:9")
            }
            let menuModel = BrowserModel(accounts: AccountStore(inMemoryAccounts: menuAccounts, secretLoader: { _ in "secret" }))
            menuModel.selectAccount(menuAccounts[2])
            let sidebar = SidebarViewController(model: menuModel)
            _ = sidebar.view
            sidebar.reload()
            let popup = sidebar.testAccountPopup
            let listed = Array(popup.itemArray.dropFirst())
            check(popup.pullsDown, "the account menu opens below its button")
            check(popup.title == "Gamma", "the account button shows the selected account")
            check(listed.map(\.title) == ["Alpha", "Beta", "Gamma", "Gamma"],
                  "the account menu lists every account, including repeated names")
            check(listed.filter { $0.state == .on }.compactMap { $0.representedObject as? String }
                    == [menuAccounts[2].id.uuidString],
                  "only the selected account is ticked")
            popup.menu?.performActionForItem(at: 4)
            check(menuModel.selectedAccount?.id == menuAccounts[3].id,
                  "choosing an account from the menu opens that account")
            check(popup.title == "Gamma" && popup.itemArray.dropFirst().filter { $0.state == .on }
                    .compactMap { $0.representedObject as? String } == [menuAccounts[3].id.uuidString],
                  "the tick moves to the chosen account")
            popup.menu?.performActionForItem(at: 1)
            check(menuModel.selectedAccount?.id == menuAccounts[0].id && popup.title == "Alpha",
                  "the button title follows the chosen account")
        }

        // Copy to… / Move to… lists accounts that share a name separately, so the
        // chosen row is the account the files go to.
        do {
            let twins = ["X", "X", "Y"].map { Account(displayName: $0, accessKeyID: "K", kind: .amazonS3) }
            let destination = BrowserViewController.makeDestinationAccountPopup(accounts: twins, selectedID: twins[1].id)
            check(destination.itemTitles == ["X", "X", "Y"],
                  "Copy/Move lists every account, including repeated names")
            check(destination.indexOfSelectedItem == 1,
                  "Copy/Move starts on the current account")
            destination.selectItem(at: 2)
            check(twins[destination.indexOfSelectedItem].displayName == "Y",
                  "the account chosen in Copy/Move is the one used")
        }

        // The Logs and Statistics account filters list every account ID, so
        // accounts that share a name can each be filtered on their own.
        do {
            let first = UUID(), second = UUID(), other = UUID()
            let filter = NSPopUpButton()
            LogsWindowController.fillAccountFilter(filter, with: [
                (first, "X"), (other, "Alpha"), (second, "X"), (first, "X"),
            ])
            let ids = filter.itemArray.map { $0.representedObject as? String }
            check(filter.itemArray.count == 4 && filter.itemArray.first?.title == "All accounts" && ids.first == .some(nil),
                  "account filters list All accounts plus one item per account")
            check(filter.itemTitles.dropFirst().sorted() == ["Alpha", "X", "X (2)"],
                  "accounts that share a name get separate, numbered filter items")
            check(Set(ids.dropFirst().compactMap { $0 }) == Set([first, second, other].map(\.uuidString)),
                  "each account filter item carries its own account")
            if let secondIndex = ids.firstIndex(of: second.uuidString) {
                filter.selectItem(at: secondIndex)
            }
            LogsWindowController.fillAccountFilter(filter, with: [(second, "X"), (first, "X")])
            check(filter.selectedItem?.representedObject as? String == second.uuidString,
                  "the chosen account filter survives a refresh")
        }

        // Keep Both names, Open with several ticked rows, and the prompt shown
        // when Copy, Move or Paste destinations already exist.
        do {
            check(S3Key.numbered("docs/report.pdf", 2) == "docs/report (2).pdf"
                    && S3Key.numbered("README", 3) == "README (3)"
                    && S3Key.numbered("a/.env", 2) == "a/.env (2)"
                    && S3Key.numbered("a.b/archive.tar.gz", 2) == "a.b/archive.tar (2).gz",
                  "Keep Both numbers the last name before its extension")

            let file = { (key: String) in S3Item.listed(key: key, size: 1, lastModified: nil, storageClass: nil, eTag: nil) }
            let folder = S3Item.listed(key: "photos/", size: nil, lastModified: nil, storageClass: nil, eTag: nil)
            let mixed = BrowserViewController.openPlan(for: [folder, file("a.txt"), file("b.txt")])
            check(mixed.files.map(\.key) == ["a.txt", "b.txt"] && mixed.folder == nil,
                  "Open opens every ticked file and leaves folders alone")
            let folders = BrowserViewController.openPlan(for: [folder])
            check(folders.files.isEmpty && folders.folder?.key == "photos/",
                  "Open goes into a ticked folder when no file is ticked")

            let one = BrowserViewController.makeConflictAlert(existing: ["in/report.pdf"], total: 3, move: false)
            check(one.buttons.map(\.title) == ["Keep Both", "Replace", "Skip", "Cancel"],
                  "the conflict prompt offers Keep Both, Replace, Skip and Cancel")
            check(one.messageText.contains("report.pdf") && one.informativeText.contains("report (2).pdf")
                    && one.informativeText.contains("copies only the others"),
                  "the conflict prompt names the file and its Keep Both name")
            check(one.buttons[1].hasDestructiveAction, "Replace is marked as destructive")
            let all = BrowserViewController.makeConflictAlert(existing: ["a", "b"], total: 2, move: true)
            check(all.messageText.hasPrefix("2 of 2") && all.informativeText.contains("leaves them as they are"),
                  "the conflict prompt counts the existing items")
            check(BrowserViewController.conflictChoice(for: .alertFirstButtonReturn) == .keepBoth
                    && BrowserViewController.conflictChoice(for: .alertSecondButtonReturn) == .replace
                    && BrowserViewController.conflictChoice(for: .alertThirdButtonReturn) == .skip
                    && BrowserViewController.conflictChoice(for: NSApplication.ModalResponse(rawValue: 1003)) == nil,
                  "each conflict button maps to its choice, and Cancel cancels")

            let openModel = BrowserModel(accounts: AccountStore(inMemoryAccounts: []))
            openModel.loadDemoData()
            openModel.setSelection([])
            let openList = BrowserViewController(model: openModel)
            _ = openList.view
            openList.reload()
            let openFiles = openModel.visibleItems.filter { $0.kind == .object && !$0.isDeleted }.prefix(3)
            for item in openFiles { openList.toggleRowSelection(key: item.key) }
            check(openFiles.count == 3 && openList.testOpenItems.map(\.key) == openFiles.map(\.key),
                  "Open acts on every ticked row, in list order")
        }

        // In the file list only the checkboxes select: real clicks, a
        // double-click and the arrow keys on a row leave the selection alone.
        do {
            let listModel = BrowserModel(accounts: AccountStore(inMemoryAccounts: []))
            listModel.loadDemoData()
            let list = BrowserViewController(model: listModel)
            final class KeyWindow: NSWindow {
                override var canBecomeKey: Bool { true }
                override var isKeyWindow: Bool { true }
            }
            let listWindow = KeyWindow(
                contentRect: NSRect(x: -30000, y: -30000, width: 900, height: 500),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            listWindow.contentViewController = list
            // Off every screen, so nothing shows; key, so clicks act as usual.
            listWindow.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            listWindow.orderFrontRegardless()
            list.reload()
            listWindow.layoutIfNeeded()
            let listTable = list.testTable
            listTable.layoutSubtreeIfNeeded()
            func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
            func click(row: Int, column: Int, count: Int = 1) {
                let rect = listTable.frameOfCell(atColumn: column, row: row)
                let point = listTable.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                let start = ProcessInfo.processInfo.systemUptime
                for clickCount in 1...count {
                    let now = start + Double(clickCount - 1) * 0.05
                    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now, windowNumber: listWindow.windowNumber, context: nil, eventNumber: clickCount * 2, clickCount: clickCount, pressure: 1)!
                    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now, windowNumber: listWindow.windowNumber, context: nil, eventNumber: clickCount * 2 + 1, clickCount: clickCount, pressure: 0)!
                    NSApp.postEvent(up, atStart: false)
                    listTable.mouseDown(with: down)
                }
                spin()
            }
            let objectRow = listModel.visibleItems.firstIndex { $0.kind == .object } ?? 0
            let nameColumn = listTable.column(withIdentifier: .init("name"))
            let checkColumn = listTable.column(withIdentifier: .init("check"))
            check(listModel.visibleItems.count > 2 && nameColumn >= 0 && checkColumn >= 0,
                  "the file list test has rows, a name column and a checkbox column")
            listModel.setSelection([])
            list.reload()
            click(row: objectRow, column: nameColumn)
            check(listTable.selectedRowIndexes.isEmpty && listModel.selection.isEmpty,
                  "clicking a file name does not select it")
            var openedRow = -1
            let listOpen = (listTable as? BrowserTableView)?.onOpenRow
            (listTable as? BrowserTableView)?.onOpenRow = { row in
                openedRow = row
                listOpen?(row)
            }
            click(row: objectRow, column: nameColumn, count: 2)
            check(listOpen != nil && openedRow == objectRow, "double-clicking a file still opens it")
            check(listTable.selectedRowIndexes.isEmpty && listModel.selection.isEmpty,
                  "double-clicking a file does not select it")
            click(row: objectRow, column: checkColumn)
            check(listModel.selection == [listModel.visibleItems[objectRow].key],
                  "clicking a row checkbox selects that row")
            click(row: objectRow + 1, column: nameColumn)
            check(listModel.selection == [listModel.visibleItems[objectRow].key],
                  "clicking another row keeps the checked rows as they are")
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let arrow = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: listWindow.windowNumber, context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125)!
                if type == .keyDown { listTable.keyDown(with: arrow) }
            }
            spin()
            check(listModel.selection == [listModel.visibleItems[objectRow].key],
                  "the arrow keys do not move the selection")
            click(row: objectRow, column: checkColumn)
            check(listModel.selection.isEmpty, "clicking a ticked checkbox clears that row")
            listTable.selectAll(nil)
            check(listModel.selection.count == listModel.visibleItems.count, "Edit > Select All still ticks every row")
            listWindow.orderOut(nil)
        }

        // A click on a row checkbox is routed to the checkbox, not the table.
        final class CheckCells: NSObject, NSTableViewDataSource, NSTableViewDelegate {
            func numberOfRows(in tableView: NSTableView) -> Int { 3 }
            func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
                let cell = NSTableCellView()
                if tableColumn?.identifier.rawValue == "check" {
                    let box = CheckboxView(frame: NSRect(x: 3, y: 0, width: 18, height: 18))
                    cell.addSubview(box)
                }
                return cell
            }
        }
        let checkTable = BrowserTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 90))
        let checkColumn = NSTableColumn(identifier: .init("check"))
        checkColumn.width = 24
        checkTable.addTableColumn(checkColumn)
        let nameColumn = NSTableColumn(identifier: .init("name"))
        nameColumn.width = 200
        checkTable.addTableColumn(nameColumn)
        checkTable.rowHeight = 18
        let checkCells = CheckCells()
        checkTable.dataSource = checkCells
        checkTable.delegate = checkCells
        let checkWindow = NSWindow(contentRect: checkTable.frame, styleMask: [], backing: .buffered, defer: true)
        checkWindow.contentView?.addSubview(checkTable)
        checkTable.reloadData()
        checkTable.layoutSubtreeIfNeeded()
        let rowRect = checkTable.rect(ofRow: 1)
        let boxPoint = NSPoint(x: checkTable.rect(ofColumn: 0).minX + 12, y: rowRect.midY)
        let namePoint = NSPoint(x: checkTable.rect(ofColumn: 1).midX, y: rowRect.midY)
        check(BrowserTableView.checkbox(in: checkTable, at: boxPoint) != nil,
              "a click on a row checkbox reaches the checkbox")
        check(BrowserTableView.checkbox(in: checkTable, at: namePoint) == nil,
              "a click on a row name is left to the table")

        print("UITEST SUMMARY passed=\(passed) failed=\(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
