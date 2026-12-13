import AppKit
import Foundation

/// What Copy, Move or Paste does with destination objects that already exist.
enum CopyConflictChoice {
    case replace, keepBoth, skip
}

/// Asked once per Copy, Move or Paste when some destinations already exist:
/// the existing destination keys and how many items are being copied. Nil
/// cancels the whole operation.
typealias CopyConflictResolver = @MainActor (_ existing: [String], _ total: Int) async -> CopyConflictChoice?

@MainActor
final class BrowserModel {
    enum SortColumn: String {
        case name, size, type, modified, storage, etag
    }

    struct ClipboardItem: Sendable, Equatable {
        let accountID: UUID
        let bucket: String
        let key: String
        let size: Int64?
        let eTag: String?
        let isFolder: Bool
    }

    let accounts: AccountStore
    let transfers: TransferQueue
    let folderStats: FolderStatsCoordinator
    private(set) var isDemoData = false
    private(set) var showDeletedObjects = false
    private let service = S3Service.shared

    var onTreeChange: (() -> Void)?
    var onFilesChange: (() -> Void)?
    var onChromeChange: (() -> Void)?
    var onTransferChange: (() -> Void)?
    var onDetailsChange: (() -> Void)?
    var onLogChange: (() -> Void)?
    var onFolderMetric: ((String) -> Void)?

    private(set) var buckets: [S3Bucket] = []

    private(set) var selectedAccount: Account?
    private(set) var selectedBucket: String?
    private(set) var prefix: String = ""

    private(set) var items: [S3Item] = []
    private(set) var filterText = ""
    private(set) var nextToken: String?
    private(set) var isTruncated = false
    private(set) var selection: Set<String> = []

    private(set) var isBusy = false
    private(set) var isLoadingBuckets = false
    private(set) var status = "Ready"
    private(set) var bucketError: String?
    private(set) var errorMessage: String?
    private(set) var lastUpdated: Date?

    private(set) var details: ObjectDetails?
    private(set) var versions: [ObjectVersion] = []
    private(set) var acl: [String] = []
    private(set) var previewText: String?
    private(set) var previewImage: NSImage?

    private(set) var logs: [String] = []

    var calculateFolderSizes: Bool = true {
        didSet {
            UserDefaults.standard.set(calculateFolderSizes, forKey: "BucketManagerCalculateFolderSizes")
        }
    }

    private var sortColumn: SortColumn = .name
    private var sortAscending = true
    private var clipboard: [ClipboardItem] = []
    private(set) var clipboardIsCut = false
    private var pasteInFlight = false

    private var listingRequestID = 0
    /// The message of the last failed listing. A later listing clears it even
    /// when asked to keep errors, since the failure it reports is over.
    private var listingError: String?
    private var bucketRequestID = 0
    private var sortRefreshScheduled = false
    private var detailsKey: String?
    private var versionsKey: String?
    private var aclKey: String?
    private(set) var tagsKey: String?
    private var previewKey: String?
    private(set) var tags: [String: String] = [:]

    private var detailsCache: [String: (details: ObjectDetails, at: Date)] = [:]
    private var tagsCache: [String: (tags: [String: String], at: Date)] = [:]
    private let metadataTTL: TimeInterval = 60
    private let metadataCacheLimit = 40
    private var inflightDetails: Set<String> = []
    private var inflightVersions: Set<String> = []
    private var inflightACL: Set<String> = []
    private var inflightTags: Set<String> = []
    private var inflightPreview: Set<String> = []

    init(
        accounts: AccountStore,
        folderStatsCache: FolderStatsCache = FolderStatsCache()
    ) {
        self.accounts = accounts
        self.transfers = TransferQueue(credentialProvider: { id in
            guard let account = accounts.account(id: id),
                  let secret = try? accounts.secret(for: account) else { return nil }
            return (account, secret)
        })
        self.folderStats = FolderStatsCoordinator(
            cache: folderStatsCache,
            scanner: FolderStatsScanner(service: S3Service.shared)
        )
        let defaults = UserDefaults.standard
        if let current = defaults.object(forKey: "BucketManagerCalculateFolderSizes") as? Bool {
            self.calculateFolderSizes = current
        } else {
            self.calculateFolderSizes = true
        }
        transfers.onChange = { [weak self] in self?.onTransferChange?() }
        transfers.onLog = { [weak self] message, keys in self?.appendLog(message, keys: keys) }
        transfers.onFinished = { [weak self] task in
            self?.transferFinished(task)
        }
        reloadAccounts()
        folderStats.onSnapshots = { [weak self] snapshots in
            guard let self else { return }
            for snapshot in snapshots {
                self.onFolderMetric?(snapshot.key.prefix)
            }
            if self.sortColumn == .size || self.sortColumn == .modified {
                guard !self.sortRefreshScheduled else { return }
                self.sortRefreshScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.sortRefreshScheduled = false
                    let before = self.items.map(\.key)
                    self.sortItems()
                    if self.items.map(\.key) != before {
                        self.onFilesChange?()
                    }
                }
            }
            self.onChromeChange?()
        }
    }

    // MARK: - Derived state

    var selectedItem: S3Item? {
        guard let key = selection.first else { return nil }
        return items.first { $0.key == key }
    }

    var selectedItems: [S3Item] { items.filter { selection.contains($0.key) } }

    /// Selected rows that still exist. Download, Delete, Copy, Cut, Copy to
    /// and Move to act only on these; deleted rows only offer Undelete.
    var liveSelection: [S3Item] { selectedItems.filter { !$0.isDeleted } }

    /// The one live object selected, for actions that need a single target
    /// (Rename, Copy Share Link). Nil for folders, deleted rows or several rows.
    var singleLiveObject: S3Item? {
        let selected = selectedItems
        guard selected.count == 1, selected[0].kind == .object, !selected[0].isDeleted else { return nil }
        return selected[0]
    }

    var visibleItems: [S3Item] {
        guard !filterText.isEmpty else { return items }
        return items.filter {
            $0.displayName.localizedCaseInsensitiveContains(filterText)
                || $0.key.localizedCaseInsensitiveContains(filterText)
        }
    }

    var isFiltering: Bool { !filterText.isEmpty }

    var hasAccounts: Bool { !accounts.accounts.isEmpty }

    var currentPath: String {
        guard let selectedBucket else { return "" }
        return prefix.isEmpty ? "/\(selectedBucket)/" : "/\(selectedBucket)/\(prefix)"
    }

    func folderKey(for item: S3Item) -> FolderStatsKey? {
        guard item.kind == .folder, let account = selectedAccount, let bucket = selectedBucket else {
            return nil
        }
        return FolderStatsKey(accountID: account.id, bucket: bucket, prefix: item.key)
    }

    func folderSnapshot(for key: String) -> FolderStatsSnapshot? {
        guard let account = selectedAccount, let bucket = selectedBucket else { return nil }
        return folderStats.snapshot(
            for: FolderStatsKey(accountID: account.id, bucket: bucket, prefix: key)
        )
    }

    func sizeForDisplay(_ item: S3Item) -> Int64? {
        if item.kind == .object { return item.size }
        guard let key = folderKey(for: item) else { return nil }
        return folderStats.record(for: key)?.size
    }

    func modifiedForDisplay(_ item: S3Item) -> Date? {
        if item.kind == .object { return item.lastModified }
        guard let key = folderKey(for: item) else { return nil }
        return folderStats.record(for: key)?.newestObjectDate
    }

    func sizeText(for item: S3Item) -> String {
        if item.isDeleted { return "—" }
        if item.kind == .object { return item.size?.byteString ?? "" }
        return folderSnapshot(for: item.key)?.sizeText ?? ""
    }

    func modifiedText(for item: S3Item) -> String {
        if item.isDeleted { return item.lastModified?.s3ListString ?? "" }
        if item.kind == .object { return item.lastModified?.s3ListString ?? "" }
        return folderSnapshot(for: item.key)?.modifiedText ?? ""
    }

    func folderTooltip(for item: S3Item) -> String? {
        guard item.kind == .folder, !item.isDeleted else { return nil }
        return folderSnapshot(for: item.key)?.tooltip
    }

    var statusText: String {
        guard selectedBucket != nil else { return errorMessage ?? status }
        if errorMessage != nil, items.isEmpty { return "" }
        let visible = visibleItems
        let total = visible.reduce(Int64(0)) { $0 + (sizeForDisplay($1) ?? 0) }
        let count = visible.count
        let noun = count == 1 ? "item" : "items"
        var text: String
        if isFiltering {
            text = "\(count) of \(items.count) \(noun) (\(total.byteString))"
        } else {
            text = "\(count) \(noun) (\(total.byteString))"
        }
        let deleted = visible.filter(\.isDeleted).count
        if deleted > 0 { text += ", \(deleted) deleted" }
        if !selection.isEmpty {
            text += ", \(selection.count) selected"
        }
        return text
    }

    var summaryText: String {
        let total = transfers.totalBytes
        let done = transfers.doneBytes
        let speed = transfers.aggregateSpeed
        let time = Self.durationString(transfers.tasks.reduce(0) { $0 + $1.elapsed })
        return "All (\(transfers.tasks.count))  ·  \(done.byteString) / \(total.byteString)  ·  \(speed.rateString)  ·  \(time)"
    }

    var summaryCompactText: String {
        let total = transfers.totalBytes
        let done = transfers.doneBytes
        let speed = transfers.aggregateSpeed
        return "All (\(transfers.tasks.count))  ·  \(done.byteString) / \(total.byteString)  ·  \(speed.rateString)"
    }

    static func durationString(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    // MARK: - Accounts / buckets

    func loadDemoData() {
        isDemoData = true
        let demo = Account(
            id: UUID(),
            displayName: "Amazon S3 Storage",
            accessKeyID: "EXAMPLE_ACCESS_KEY",
            kind: .amazonS3,
            region: "us-east-1"
        )
        selectedAccount = demo
        filterText = ""
        buckets = ["analytics-data", "app-logs", "archive", "backups-2026", "customer-uploads", "documents", "media-library", "my-backups", "my-photos", "data-lake", "photos", "production-data", "reports", "demo-storage", "static-content", "tests"].map { S3Bucket(name: $0, creationDate: Date()) }
        selectedBucket = "my-photos"
        prefix = ""

        let base = Date().addingTimeInterval(-30 * 86_400)
        items = [
            S3Item(key: "originals/", kind: .folder),
            S3Item(key: "thumbnails/", kind: .folder),
            S3Item(key: "IMG_7071.JPG", kind: .object, size: 2_421_760, lastModified: base, storageClass: "STANDARD", eTag: "a1b2c3"),
            S3Item(key: "IMG_7072.JPG", kind: .object, size: 3_890_204, lastModified: base, storageClass: "STANDARD", eTag: "d4e5f6"),
            S3Item(key: "IMG_7073.JPG", kind: .object, size: 5_746_688, lastModified: base, storageClass: "STANDARD", eTag: "g7h8i9"),
            S3Item(key: "IMG_7074.JPG", kind: .object, size: 832_102, lastModified: base, storageClass: "STANDARD", eTag: "j1k2l3"),
            S3Item(key: "IMG_7075.JPG", kind: .object, size: 4_852_736, lastModified: base, storageClass: "STANDARD", eTag: "m4n5o6"),
            S3Item(key: "IMG_7076.JPG", kind: .object, size: 15_421, lastModified: base, storageClass: "STANDARD", eTag: "p7q8r9"),
            S3Item(key: "IMG_7077.JPG", kind: .object, size: 918_528, lastModified: base, storageClass: "STANDARD", eTag: "s1t2u3"),
            S3Item(key: "IMG_7078.JPG", kind: .object, size: 28_355, lastModified: base, storageClass: "STANDARD", eTag: "v4w5x6"),
            S3Item(key: "IMG_7079.JPG", kind: .object, size: 46_284_800, lastModified: base, storageClass: "STANDARD_IA", eTag: "y7z8a9"),
            S3Item(key: "IMG_7080.JPG", kind: .object, size: 8_939, lastModified: base, storageClass: "STANDARD", eTag: "b1c2d3"),
            S3Item(key: "IMG_7081.JPG", kind: .object, size: 63_867_904, lastModified: base, storageClass: "INTELLIGENT_TIERING", eTag: "e4f5g6"),
            S3Item(key: "IMG_7082.JPG", kind: .object, size: 5_222, lastModified: base, storageClass: "STANDARD", eTag: "h7i8j9"),
            S3Item(key: "IMG_7083.JPG", kind: .object, size: 1_268_736, lastModified: base, storageClass: "STANDARD_IA", eTag: "k1l2m3"),
            S3Item(key: "IMG_7084.JPG", kind: .object, size: 68_413, lastModified: base, storageClass: "STANDARD", eTag: "n4o5p6"),
            S3Item(key: "IMG_7085.JPG", kind: .object, size: 3_145_728, lastModified: base, storageClass: "INTELLIGENT_TIERING", eTag: "q7r8s9"),
            S3Item(key: "IMG_7086.JPG", kind: .object, size: 15_360, lastModified: base, storageClass: "STANDARD", eTag: "t1u2v3"),
            S3Item(key: "IMG_7087.JPG", kind: .object, size: 1_340_416, lastModified: base, storageClass: "STANDARD", eTag: "w4x5y6")
        ]
        if let account = selectedAccount, let bucket = selectedBucket {
            folderStats.seed(records: [
                FolderStatsRecord(
                    accountID: account.id, bucket: bucket, prefix: "originals/",
                    size: 12_480_512, objectCount: 27, newestObjectDate: base,
                    computedAt: Date(), partial: false
                ),
                FolderStatsRecord(
                    accountID: account.id, bucket: bucket, prefix: "thumbnails/",
                    size: 3_204_096, objectCount: 48, newestObjectDate: base,
                    computedAt: Date(), partial: false
                )
            ], persist: false)
        }
        selection = ["IMG_7072.JPG"]
        status = "Ready"
        errorMessage = nil
        isTruncated = false
        statusTextCache = ""

        transfers.seedDemoTasks()
        appendLog("Loaded sample account for the layout snapshot")

        onTreeChange?()
        onFilesChange?()
        onChromeChange?()
        onTransferChange?()
        onDetailsChange?()
    }

    private var statusTextCache = ""

    func loadDemoDetails() {
        guard let item = selectedItem else { return }
        details = ObjectDetails(
            contentType: "image/png",
            contentLength: item.size,
            eTag: item.eTag,
            lastModified: item.lastModified,
            storageClass: item.storageClass ?? "STANDARD",
            versionID: "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo",
            metadata: ["cache-control": "max-age=3600", "owner": "design-team"],
            cacheControl: "max-age=3600",
            contentDisposition: "inline",
            contentEncoding: "identity",
            contentLanguage: "en-US",
            serverSideEncryption: "AES256",
            expires: nil,
            acceptRanges: "bytes",
            tags: ["environment": "production", "team": "design"]
        )
        versions = [
            ObjectVersion(versionID: "3HL4kqt...", isLatest: true, isDeleteMarker: false, size: item.size, lastModified: item.lastModified, eTag: item.eTag, storageClass: "STANDARD"),
            ObjectVersion(versionID: "2GJ3jps...", isLatest: false, isDeleteMarker: false, size: (item.size ?? 0) - 1024, lastModified: item.lastModified?.addingTimeInterval(-86400), eTag: "older", storageClass: "STANDARD"),
            ObjectVersion(versionID: "1FI2ior...", isLatest: false, isDeleteMarker: true, size: nil, lastModified: item.lastModified?.addingTimeInterval(-172800), eTag: nil, storageClass: nil)
        ]
        acl = [
            "FULL_CONTROL — owner",
            "READ — AllUsers",
            "READ_ACP — AuthenticatedUsers"
        ]
        previewText = "PNG image preview (1.2 MB).\n\nThe Preview tab renders text files directly and shows a placeholder for images in this build."
        detailsKey = item.key
        versionsKey = item.key
        aclKey = item.key
        tags = details?.tags ?? [:]
        tagsKey = item.key
        onDetailsChange?()
        onLogChange?()
    }

    func clearLogsForSnapshot() {
        logs.removeAll()
        onLogChange?()
    }

    func setPrefixForSnapshot(_ value: String) {
        prefix = value
        onChromeChange?()
    }

    func setErrorForSnapshot(_ message: String) {
        errorMessage = message
        items = []
        isBusy = false
        onFilesChange?()
        onChromeChange?()
    }

    func clearBucketForDemo() {
        selectedBucket = nil
        prefix = ""
        items = []
        selection = []
        onFilesChange?()
        onChromeChange?()
    }

    func clearItemsForDemo() {
        items = []
        selection = []
        isTruncated = false
        onFilesChange?()
        onChromeChange?()
    }

    func reloadAccounts() {
        let selectedID = selectedAccount?.id
        if let selectedID, let account = accounts.account(id: selectedID) {
            selectedAccount = account
        } else if let first = accounts.accounts.first {
            if selectedAccount?.id != first.id { clearBrowserState() }
            selectedAccount = first
        } else {
            clearBrowserState()
            selectedAccount = nil
        }
        onTreeChange?()
        onChromeChange?()
    }

    private func clearBrowserState() {
        folderStats.cancelAll()
        listingRequestID += 1
        selectedBucket = nil
        prefix = ""
        buckets = []
        items = []
        filterText = ""
        nextToken = nil
        isTruncated = false
        isBusy = false
        isLoadingBuckets = false
        bucketError = nil
        errorMessage = nil
        status = "Ready"
        selection = []
        resetInspector()
        onFilesChange?()
    }

    func selectAccount(_ account: Account) {
        let accountChanged = selectedAccount?.id != account.id
        listingRequestID += 1
        bucketRequestID += 1
        let requestID = bucketRequestID
        selectedAccount = account
        selectedBucket = nil
        prefix = ""
        filterText = ""
        LogStore.shared.log(
            .info, category: .ui, event: "ui.account.opened",
            message: "Account opened", accountID: account.id,
            accountName: account.displayName
        )
        if accountChanged { buckets = [] }
        items = []
        nextToken = nil
        isTruncated = false
        isBusy = false
        isLoadingBuckets = true
        bucketError = nil
        errorMessage = nil
        status = "Loading buckets"
        selection = []
        resetInspector()
        onTreeChange?()
        onFilesChange?()
        onChromeChange?()

        if let scopedBucket = account.bucket?.trimmingCharacters(in: .whitespacesAndNewlines),
           !scopedBucket.isEmpty {
            buckets = [S3Bucket(name: scopedBucket, creationDate: nil)]
            isLoadingBuckets = false
            status = "Ready"
            onTreeChange?()
            onChromeChange?()
            return
        }

        Task {
            await loadBuckets(account: account, requestID: requestID, useCache: true)
        }
    }

    private func loadBuckets(account: Account, requestID: Int, useCache: Bool) async {
        do {
            let secret = try accounts.secret(for: account)
            let list = try await service.listBuckets(account: account, secret: secret, useCache: useCache)
            guard requestID == bucketRequestID,
                  selectedAccount?.id == account.id else { return }
            buckets = list
            isLoadingBuckets = false
            bucketError = nil
            if selectedBucket == nil { status = "Ready" }
            onTreeChange?()
            onFilesChange?()
            onChromeChange?()
        } catch {
            guard requestID == bucketRequestID,
                  selectedAccount?.id == account.id else { return }
            isLoadingBuckets = false
            let detail = S3ErrorPresenter.message(for: error)
            if account.bucket?.isEmpty != false,
               detail.localizedCaseInsensitiveContains("denied") || detail.localizedCaseInsensitiveContains("not entitled") {
                bucketError = "This key cannot list all buckets. Edit the account and set its bucket name."
            } else {
                bucketError = detail
            }
            AppLog.shared.error("List buckets failed: \(S3ErrorPresenter.message(for: error))")
            onTreeChange?()
            onChromeChange?()
        }
    }

    func selectBucket(_ bucket: String) {
        guard let account = selectedAccount else { return }
        openLocation(accountID: account.id, bucket: bucket, prefix: "")
    }

    /// Selects an account, bucket and prefix as one atomic change. Folder rows
    /// in the sidebar can belong to a bucket other than the one currently open;
    /// updating only the prefix would leave the path bar on the old bucket.
    func openLocation(accountID: UUID, bucket: String, prefix newPrefix: String) {
        guard let account = accounts.account(id: accountID) else { return }
        let accountChanged = selectedAccount?.id != accountID
        if accountChanged {
            selectedAccount = account
            buckets = []
        }
        folderStats.cancelAll()
        listingRequestID += 1
        let requestID = listingRequestID
        selectedBucket = bucket
        prefix = newPrefix
        filterText = ""
        items = []
        nextToken = nil
        isTruncated = false
        selection = []
        errorMessage = nil
        status = "Loading \(bucket)/\(newPrefix)"
        isBusy = true
        LogStore.shared.log(
            .info, category: .ui, event: "ui.bucket.opened",
            message: "Bucket opened", accountID: account.id,
            accountName: account.displayName, bucket: bucket,
            operation: "openBucket", metadata: ["prefix": newPrefix]
        )
        resetInspector()
        onTreeChange?()
        onFilesChange?()
        onChromeChange?()
        Task {
            await reload(
                useCache: true,
                account: account,
                bucket: bucket,
                prefix: newPrefix,
                generation: requestID
            )
        }
    }

    func navigate(toPrefix newPrefix: String) async {
        guard let account = selectedAccount, let bucket = selectedBucket else { return }
        folderStats.cancelAll()
        listingRequestID += 1
        let requestID = listingRequestID
        prefix = newPrefix
        filterText = ""
        items = []
        nextToken = nil
        isTruncated = false
        selection = []
        errorMessage = nil
        status = "Loading \(selectedBucket ?? "")/\(prefix)"
        isBusy = true
        LogStore.shared.log(
            .info, category: .ui, event: "ui.prefix.opened",
            message: "Prefix opened", accountID: account.id,
            accountName: account.displayName, bucket: bucket,
            operation: "openPrefix", metadata: ["prefix": newPrefix]
        )
        resetInspector()
        onFilesChange?()
        onChromeChange?()
        await reload(
            useCache: true,
            account: account,
            bucket: bucket,
            prefix: newPrefix,
            generation: requestID
        )
    }

    func up() async {
        guard !prefix.isEmpty else { return }
        var parts = prefix.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        let parent = parts.isEmpty ? "" : parts.joined(separator: "/") + "/"
        await navigate(toPrefix: parent)
    }

    func open(_ item: S3Item) async {
        guard item.kind == .folder else { return }
        await navigate(toPrefix: item.key)
    }

    func refreshBuckets() async {
        guard let account = selectedAccount else { return }
        if let scopedBucket = account.bucket?.trimmingCharacters(in: .whitespacesAndNewlines),
           !scopedBucket.isEmpty {
            buckets = [S3Bucket(name: scopedBucket, creationDate: nil)]
            isLoadingBuckets = false
            bucketError = nil
            if selectedBucket == nil { status = "Ready" }
            onTreeChange?()
            onChromeChange?()
            return
        }
        bucketRequestID += 1
        let requestID = bucketRequestID
        isLoadingBuckets = true
        if selectedBucket == nil {
            status = "Loading buckets"
            onChromeChange?()
        }
        do {
            let secret = try accounts.secret(for: account)
            let list = try await service.listBuckets(account: account, secret: secret, useCache: false)
            guard requestID == bucketRequestID,
                  selectedAccount?.id == account.id else { return }
            buckets = list
            isLoadingBuckets = false
            bucketError = nil
            if selectedBucket == nil {
                errorMessage = nil
                status = "Ready"
            }
            onTreeChange?()
            onChromeChange?()
        } catch {
            guard requestID == bucketRequestID,
                  selectedAccount?.id == account.id else { return }
            isLoadingBuckets = false
            bucketError = S3ErrorPresenter.message(for: error)
            AppLog.shared.error("Refresh buckets failed: \(S3ErrorPresenter.message(for: error))")
            onTreeChange?()
        }
    }

    // MARK: - Listing

    func reload(
        useCache: Bool = true,
        account targetAccount: Account? = nil,
        bucket targetBucket: String? = nil,
        prefix targetPrefixOverride: String? = nil,
        generation: Int? = nil,
        keepingError: Bool = false
    ) async {
        guard let account = targetAccount ?? selectedAccount,
              let bucket = targetBucket ?? selectedBucket else {
            isBusy = false
            onFilesChange?()
            onChromeChange?()
            return
        }
        if generation == nil, !useCache {
            listingRequestID += 1
        }
        let requestID = generation ?? listingRequestID
        guard requestID == listingRequestID else { return }
        if !useCache {
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
        }
        folderStats.cancelAll()
        if !useCache {
            detailsCache.removeAll()
            tagsCache.removeAll()
            resetInspector()
        }
        let targetPrefix = targetPrefixOverride ?? prefix
        isBusy = true
        // A background refresh must not wipe an error the user has not seen
        // yet, such as a refused copy reported just before it ran.
        let keepsError = keepingError && errorMessage != listingError
        if !(keepsError && errorMessage != nil) {
            status = useCache ? "Loading \(bucket)/\(targetPrefix)" : "Refreshing \(bucket)/\(targetPrefix)"
        }
        if !keepsError { errorMessage = nil }
        onChromeChange?()

        do {
            let secret = try accounts.secret(for: account)
            let page = try await service.list(
                account: account, secret: secret,
                bucket: bucket, prefix: targetPrefix, useCache: useCache
            )
            guard requestID == listingRequestID,
                  selectedAccount?.id == account.id,
                  selectedBucket == bucket,
                  prefix == targetPrefix else { return }
            // Build the full listing before publishing it: the table must not
            // show a half-merged, unsorted list while the version scan runs,
            // and two overlapping reloads must not both append deleted rows.
            var listed = page.items
            var deletedNote: String?
            if showDeletedObjects {
                do {
                    let deleted = try await service.deletedItems(
                        account: account, secret: secret, bucket: bucket,
                        prefix: targetPrefix, live: Set(page.items.map(\.key)),
                        includeFolders: !page.isTruncated
                    )
                    guard requestID == listingRequestID,
                          selectedAccount?.id == account.id,
                          selectedBucket == bucket,
                          prefix == targetPrefix else { return }
                    // The toggle may have been turned off during the scan.
                    if showDeletedObjects { listed += deleted }
                } catch {
                    deletedNote = "Deleted objects unavailable: \(S3ErrorPresenter.message(for: error))"
                }
            }
            items = listed
            nextToken = page.nextToken
            isTruncated = page.isTruncated
            sortItems()
            lastUpdated = Date()
            listingError = nil
            if !(keepsError && errorMessage != nil) { status = deletedNote ?? "Ready" }
            pruneSelection()
        } catch {
            guard requestID == listingRequestID,
                  selectedAccount?.id == account.id,
                  selectedBucket == bucket,
                  prefix == targetPrefix else { return }
            AppLog.shared.error(
                "List bucket=\(bucket) prefix=\(targetPrefix): \(S3ErrorPresenter.message(for: error))",
                objectKeys: [targetPrefix]
            )
            setError(error, keys: [targetPrefix])
            listingError = errorMessage
        }

        guard requestID == listingRequestID else { return }
        isBusy = false
        onFilesChange?()
        onChromeChange?()
    }

    func refresh() async {
        guard let account = selectedAccount else { return }
        guard let bucket = selectedBucket else {
            await refreshBuckets()
            return
        }
        await service.invalidateListing(account: account.id, bucket: bucket, prefix: prefix)
        await reload(useCache: false)
    }

    func loadMore() async {
        guard isTruncated, let token = nextToken,
              let account = selectedAccount, let bucket = selectedBucket else { return }
        let requestID = listingRequestID
        let targetPrefix = prefix
        isBusy = true
        status = "Loading more…"
        onChromeChange?()
        do {
            let secret = try accounts.secret(for: account)
            let page = try await service.list(
                account: account, secret: secret,
                bucket: bucket, prefix: targetPrefix,
                continuationToken: token, useCache: false
            )
            guard requestID == listingRequestID,
                  selectedAccount?.id == account.id,
                  selectedBucket == bucket,
                  prefix == targetPrefix else { return }
            // A live row on a later page replaces a deleted placeholder.
            let incoming = Set(page.items.map(\.key))
            items.removeAll { $0.isDeleted && incoming.contains($0.key) }
            let existing = Set(items.map(\.key))
            items.append(contentsOf: page.items.filter { !existing.contains($0.key) })
            nextToken = page.nextToken
            isTruncated = page.isTruncated
            sortItems()
            status = "Ready"
        } catch {
            guard requestID == listingRequestID,
                  selectedAccount?.id == account.id,
                  selectedBucket == bucket,
                  prefix == targetPrefix else { return }
            setError(error)
        }
        guard requestID == listingRequestID else { return }
        isBusy = false
        onFilesChange?()
        onChromeChange?()
    }

    func sort(by column: SortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = true
        }
        sortItems()
        onFilesChange?()
    }

    var currentSort: (column: SortColumn, ascending: Bool) { (sortColumn, sortAscending) }

    private func sortItems() {
        let ascending = sortAscending
        items.sort { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .folder }
            let result: ComparisonResult
            switch sortColumn {
            case .name:
                result = lhs.displayName.localizedStandardCompare(rhs.displayName)
            case .size:
                let l = sizeForDisplay(lhs), r = sizeForDisplay(rhs)
                if l == nil || r == nil {
                    if l == nil && r == nil { result = .orderedSame }
                    else { return l != nil }
                } else {
                    result = l == r ? .orderedSame : (l! < r! ? .orderedAscending : .orderedDescending)
                }
            case .type:
                result = lhs.typeSortKey.localizedStandardCompare(rhs.typeSortKey)
            case .modified:
                let l = modifiedForDisplay(lhs), r = modifiedForDisplay(rhs)
                if l == nil || r == nil {
                    if l == nil && r == nil { result = .orderedSame }
                    else { return l != nil }
                } else {
                    result = l == r ? .orderedSame : (l! < r! ? .orderedAscending : .orderedDescending)
                }
            case .storage:
                result = (lhs.storageClass ?? "").localizedStandardCompare(rhs.storageClass ?? "")
            case .etag:
                result = (lhs.eTag ?? "").localizedStandardCompare(rhs.eTag ?? "")
            }
            if result == .orderedSame { return lhs.key < rhs.key }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    // MARK: - Folder stats

    func invalidateFolderStats(accountID: UUID) {
        folderStats.invalidateAccount(accountID: accountID)
    }

    func flushTransfers() {
        transfers.flushPersistence()
    }

    func flushFolderStats() {
        folderStats.flush()
    }

    func setCalculateFolderSizes(_ enabled: Bool) {
        calculateFolderSizes = enabled
        LogStore.shared.audit(
            event: "settings.folder_sizes.changed",
            message: "Folder size setting changed",
            outcome: "success",
            metadata: ["enabled": String(enabled)]
        )
        if !enabled {
            folderStats.cancelAll()
            onFilesChange?()
        }
    }

    /// Requests cache-first stats for every folder row in the current listing.
    /// The coordinator coalesces siblings into one parent scan and keeps cached
    /// values visible while refreshing.
    func requestFolderStats(for visibleItems: [S3Item]) {
        guard calculateFolderSizes,
              let account = selectedAccount,
              let bucket = selectedBucket else {
            folderStats.cancelAll()
            return
        }
        let keys = visibleItems.compactMap { item -> FolderStatsKey? in
            // A deleted folder holds no live objects; scanning it costs a
            // full prefix listing for a guaranteed zero.
            guard item.kind == .folder, !item.isDeleted else { return nil }
            return FolderStatsKey(accountID: account.id, bucket: bucket, prefix: item.key)
        }
        let secret = folderStats.needsScan(for: keys)
            ? ((try? accounts.secret(for: account)) ?? "")
            : ""
        folderStats.update(keys: keys, account: account, secret: secret)
    }

    private func pruneSelection() {
        let keys = Set(visibleItems.map(\.key))
        let oldSelection = selection
        selection = selection.intersection(keys)
        if selection != oldSelection { resetInspector() }
    }

    func setFilter(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != filterText else { return }
        filterText = trimmed
        pruneSelection()
        onFilesChange?()
        onChromeChange?()
    }

    // MARK: - Selection

    func setSelection(_ keys: Set<String>) {
        if selection != keys {
            selection = keys
            errorMessage = nil
            status = "Ready"
            resetInspector()
        } else {
            selection = keys
        }
        onChromeChange?()
    }


    // MARK: - Operations

    func upload(urls: [URL]) {
        guard let account = selectedAccount, let bucket = selectedBucket else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        transfers.batch {
            for url in urls {
                let key = prefix + url.lastPathComponent
                transfers.enqueueUpload(account: account, secret: secret, bucket: bucket, key: key, url: url)
            }
        }
        folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
        onTransferChange?()
    }

    func uploadDirectory(_ root: URL) {
        guard let account = selectedAccount, let bucket = selectedBucket else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var queued = 0
        transfers.batch {
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
                let relative = fileURL.path.replacingOccurrences(of: root.path + "/", with: "")
                let key = prefix + root.lastPathComponent + "/" + relative
                transfers.enqueueUpload(account: account, secret: secret, bucket: bucket, key: key, url: fileURL)
                queued += 1
            }
        }
        appendLog("Queued \(queued) file(s) from folder \(root.lastPathComponent)", keys: [prefix + root.lastPathComponent, root.lastPathComponent])
        folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
        onTransferChange?()
    }

    func openObject(_ item: S3Item) {
        guard item.kind == .object, let account = selectedAccount, let bucket = selectedBucket else { return }
        guard let secret = try? accounts.secret(for: account) else { return }
        // A fresh folder per open, so two opens of same-named objects (or a
        // stale temp from a failed open) never share a file.
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("BucketManagerPreview", isDirectory: true)
        Self.prunePreviews(in: previewRoot)
        let directory = previewRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(S3Key.safeLocalName(item.displayName))
        Task {
            do {
                try await service.download(
                    account: account, secret: secret, bucket: bucket, key: item.key,
                    to: destination, progress: { _ in }
                )
                appendLog("Opened \(item.key)", keys: [item.key])
                NSWorkspace.shared.open(destination)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                setError(error)
            }
        }
    }

    /// Opened copies live in per-open folders; drop ones older than a day so
    /// repeated opens of large files do not pile up in the temp directory.
    nonisolated static func prunePreviews(in root: URL, olderThan age: TimeInterval = 24 * 60 * 60) {
        let fileManager = FileManager.default
        guard let folders = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if modified < cutoff { try? fileManager.removeItem(at: folder) }
        }
    }

    func download(items selected: [S3Item], to directory: URL) async {
        let selected = selected.filter { !$0.isDeleted }
        guard let account = selectedAccount, let bucket = selectedBucket, !selected.isEmpty else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }

        var downloads: [(item: S3Item, destination: URL)] = []
        var seen = Set<String>()
        for item in selected where item.kind == .object {
            guard !item.key.hasSuffix("/") else { continue }
            seen.insert(item.key)
            downloads.append((
                item,
                directory.appendingPathComponent(S3Key.safeLocalName(item.displayName))
            ))
        }

        for folder in selected where folder.kind == .folder {
            let folderPrefix = folder.key.hasSuffix("/") ? folder.key : folder.key + "/"
            do {
                let objects = try await service.listAllObjects(
                    account: account, secret: secret, bucket: bucket, prefix: folderPrefix
                )
                let root = directory.appendingPathComponent(
                    S3Key.safeLocalName(folder.displayName), isDirectory: true
                )
                for object in objects where object.kind == .object && !object.key.hasSuffix("/") {
                    guard seen.insert(object.key).inserted else { continue }
                    let relative = String(object.key.dropFirst(folderPrefix.count))
                    let safeRelative = S3Key.safeRelativePath(relative)
                    guard !safeRelative.isEmpty else { continue }
                    downloads.append((object, root.appendingPathComponent(safeRelative)))
                }
            } catch {
                setError(error)
                return
            }
        }

        let destinations = DownloadPlanner.resolve(
            downloads.map(\.destination),
            reserved: transfers.reservedDownloadPaths
        )
        transfers.batch {
            for (download, destination) in zip(downloads, destinations) {
                transfers.enqueueDownload(
                    account: account, secret: secret, bucket: bucket, key: download.item.key,
                    size: download.item.size ?? 0, to: destination
                )
            }
        }
        onTransferChange?()
    }

    func delete(items selected: [S3Item]) async {
        let selected = selected.filter { !$0.isDeleted }
        guard let account = selectedAccount, let bucket = selectedBucket, !selected.isEmpty else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        isBusy = true
        status = "Preparing to delete…"
        onChromeChange?()

        var targets: [S3Item] = []
        var seen = Set<String>()
        var expandedPrefixes: [String] = []
        for item in selected where item.kind == .object {
            guard seen.insert(item.key).inserted else { continue }
            targets.append(item)
        }
        for folder in selected where folder.kind == .folder {
            let folderPrefix = folder.key.hasSuffix("/") ? folder.key : folder.key + "/"
            expandedPrefixes.append(folderPrefix)
            do {
                let objects = try await service.listAllObjects(
                    account: account, secret: secret, bucket: bucket, prefix: folderPrefix
                )
                for object in objects where object.kind == .object && !object.key.hasSuffix("/") {
                    guard seen.insert(object.key).inserted else { continue }
                    targets.append(object)
                }
                if seen.insert(folderPrefix).inserted {
                    targets.append(S3Item(key: folderPrefix, kind: .object))
                }
            } catch {
                isBusy = false
                setError(error)
                return
            }
        }

        guard !targets.isEmpty else {
            isBusy = false
            status = "Ready"
            onChromeChange?()
            return
        }

        status = "Deleting \(targets.count) object\(targets.count == 1 ? "" : "s")…"
        onChromeChange?()
        let results = await withTaskGroup(of: (String, String?).self) { group in
            for item in targets {
                group.addTask { [service, account, secret, bucket] in
                    do {
                        try await service.delete(
                            account: account, secret: secret, bucket: bucket, key: item.key
                        )
                        return (item.key, nil)
                    } catch {
                        return (item.key, S3ErrorPresenter.message(for: error))
                    }
                }
            }
            var values: [(String, String?)] = []
            for await value in group { values.append(value) }
            return values
        }
        var failures: [String] = []
        for (key, message) in results {
            if let message {
                let name = String(key.split(separator: "/").last ?? Substring(key))
                failures.append("\(name): \(message)")
            } else {
                appendLog("Deleted \(key)", keys: [key])
            }
        }
        await service.invalidateListing(account: account.id, bucket: bucket, prefix: prefix)
        for expandedPrefix in expandedPrefixes {
            await service.invalidateListing(account: account.id, bucket: bucket, prefix: expandedPrefix)
        }
        folderStats.invalidateBucket(accountID: account.id, bucket: bucket)
        await reload(useCache: false)
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
            status = "Some deletes failed"
        }
        auditOperation(
            event: targets.count == 1 ? "object.deleted" : "objects.deleted",
            message: failures.isEmpty ? "Objects deleted" : "Some objects failed to delete",
            account: account,
            bucket: bucket,
            key: selected.count == 1 ? selected[0].key : nil,
            outcome: failures.isEmpty ? "success" : "failure",
            metadata: [
                "count": String(targets.count),
                "folders": String(selected.filter { $0.kind == .folder }.count),
                "failed": String(failures.count)
            ]
        )
        isBusy = false
        onChromeChange?()
    }

    func createFolder(named name: String) async {
        guard let account = selectedAccount, let bucket = selectedBucket else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else {
            setError(NSError(domain: "BucketManager", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Enter a folder name."
            ]))
            return
        }
        guard !clean.contains("/") else {
            setError(NSError(domain: "BucketManager", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Folder names cannot contain /."
            ]))
            return
        }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        do {
            try await service.createFolder(account: account, secret: secret, bucket: bucket, prefix: prefix, name: clean)
            appendLog("Created folder \(prefix + clean)/", keys: [prefix + clean])
            auditOperation(
                event: "folder.created",
                message: "Folder created",
                account: account,
                bucket: bucket,
                key: prefix + clean + "/"
            )
            await service.invalidateListing(account: account.id, bucket: bucket, prefix: prefix)
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
            await reload(useCache: false)
        } catch {
            auditOperation(
                event: "folder.create.failed",
                message: "Folder creation failed",
                account: account,
                bucket: bucket,
                key: prefix + clean + "/",
                outcome: "failure"
            )
            setError(error)
        }
    }

    func rename(_ item: S3Item, to newName: String) async {
        guard !item.isDeleted, let account = selectedAccount, let bucket = selectedBucket else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.displayName else { return }
        guard !trimmed.contains("/") else {
            setError(NSError(domain: "BucketManager", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Names cannot contain /."
            ]))
            return
        }
        // The item's own folder, not the live prefix, which can change.
        let folder = S3Key.parentPrefix(of: item.key)
        let destination = folder + trimmed
        do {
            if try await objectExists(account: account, secret: secret, bucket: bucket, key: destination) {
                setError(NSError(domain: "BucketManager", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "Destination already contains \(destination)."
                ]), keys: [destination])
                return
            }
            try await service.copyObject(
                account: account, secret: secret,
                sourceBucket: bucket, sourceKey: item.key,
                destinationBucket: bucket, destinationKey: destination
            )
            try await service.delete(account: account, secret: secret, bucket: bucket, key: item.key)
            appendLog("Renamed \(item.key) to \(destination)", keys: [item.key, destination])
            auditOperation(
                event: "object.renamed",
                message: "Object renamed",
                account: account,
                bucket: bucket,
                key: destination,
                metadata: ["sourceKey": item.key]
            )
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: folder)
            await reload(useCache: false)
        } catch {
            auditOperation(
                event: "object.rename.failed",
                message: "Object rename failed",
                account: account,
                bucket: bucket,
                key: destination,
                outcome: "failure"
            )
            setError(error)
        }
    }

    /// Presigns a time-limited GET link. The URL embeds a signature, so it is
    /// never written to logs; only the key and lifetime are audited.
    func shareLink(for item: S3Item, expiresIn: TimeInterval) async -> URL? {
        guard item.kind == .object, !item.isDeleted,
              let account = selectedAccount, let bucket = selectedBucket else { return nil }
        if isDemoData {
            return URL(string: "https://demo-bucket.example.com/\(item.key)?X-Amz-Expires=\(Int(expiresIn))")
        }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return nil
        }
        do {
            let url = try await service.shareLink(
                account: account, secret: secret, bucket: bucket, key: item.key, expiresIn: expiresIn
            )
            appendLog("Created share link for \(item.key)", keys: [item.key])
            auditOperation(
                event: "object.share_link.created",
                message: "Share link created",
                account: account,
                bucket: bucket,
                key: item.key,
                metadata: ["expiresInSeconds": String(Int(expiresIn))]
            )
            return url
        } catch {
            auditOperation(
                event: "object.share_link.failed",
                message: "Share link creation failed",
                account: account,
                bucket: bucket,
                key: item.key,
                outcome: "failure"
            )
            setError(error)
            return nil
        }
    }

    func copy(
        items selected: [S3Item],
        toBucket: String,
        toPrefix: String,
        move: Bool,
        toAccount: Account? = nil,
        resolveConflicts resolver: CopyConflictResolver? = nil
    ) async {
        let selected = selected.filter { !$0.isDeleted }
        guard let account = selectedAccount, let bucket = selectedBucket, !selected.isEmpty else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        if let toAccount, toAccount.id != account.id {
            await copyCrossAccount(
                items: selected,
                sourceAccount: account,
                sourceSecret: secret,
                sourceBucket: bucket,
                destinationAccount: toAccount,
                destinationBucket: toBucket,
                destinationPrefix: toPrefix,
                move: move,
                resolver: resolver
            )
            return
        }
        isBusy = true
        status = "\(move ? "Moving" : "Copying") \(selected.count) object\(selected.count == 1 ? "" : "s")…"
        onChromeChange?()
        // Destinations that already exist are resolved up front; copying onto
        // the source itself is left out here and refused per item below.
        let objects = selected.filter { $0.kind == .object }
        let checked = objects.filter { !(toBucket == bucket && toPrefix + $0.displayName == $0.key) }
        var destinationFor: [String: String] = [:]
        var skipped = 0
        do {
            let planned = checked.map { toPrefix + $0.displayName }
            if !planned.isEmpty {
                status = "Checking destination…"
                onChromeChange?()
            }
            let existing = try await existingDestinations(
                planned.map { ($0, true) }, account: account, secret: secret, bucket: toBucket
            )
            guard let resolved = try await resolveConflicts(
                planned: planned, existing: existing, resolver: resolver,
                deniedMeansMissing: Set(planned),
                account: account, secret: secret, bucket: toBucket
            ) else {
                status = "Ready"
                isBusy = false
                onChromeChange?()
                return
            }
            for (item, destination) in zip(checked, resolved) {
                if let destination { destinationFor[item.key] = destination } else { skipped += 1 }
            }
        } catch {
            isBusy = false
            setError(error)
            onChromeChange?()
            return
        }
        let results = await withTaskGroup(of: (String, String?).self) { group in
            for item in objects {
                let isSelf = toBucket == bucket && toPrefix + item.displayName == item.key
                guard isSelf || destinationFor[item.key] != nil else { continue }
                let destination = destinationFor[item.key] ?? item.key
                group.addTask { [service, account, secret, bucket] in
                    if isSelf {
                        return (item.key, "Cannot copy an object onto itself.")
                    }
                    do {
                        try await service.copyObject(
                            account: account, secret: secret,
                            sourceBucket: bucket, sourceKey: item.key,
                            destinationBucket: toBucket, destinationKey: destination
                        )
                        if move {
                            try await service.delete(
                                account: account, secret: secret, bucket: bucket, key: item.key
                            )
                        }
                        return (item.key, nil)
                    } catch {
                        return (item.key, S3ErrorPresenter.message(for: error))
                    }
                }
            }
            var values: [(String, String?)] = []
            for await value in group { values.append(value) }
            return values
        }

        var failures: [String] = []
        for (key, message) in results {
            if let message {
                failures.append("\(key): \(message)")
            } else {
                appendLog("\(move ? "Moved" : "Copied") \(key)", keys: [key])
            }
        }
        for folder in selected where folder.kind == .folder {
            failures.append("\(folder.key): folder copy is not supported for same-account transfers")
        }
        folderStats.invalidate(accountID: account.id, bucket: toBucket, prefix: toPrefix)
        if move {
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
        }
        await reload(useCache: false)
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
            status = "Some \(move ? "moves" : "copies") failed"
        } else if skipped > 0 {
            status = "Skipped \(skipped) existing object\(skipped == 1 ? "" : "s")"
        }
        auditOperation(
            event: move ? "objects.moved" : "objects.copied",
            message: failures.isEmpty
                ? (move ? "Objects moved" : "Objects copied")
                : "Some object transfers failed",
            account: account,
            bucket: toBucket,
            key: toPrefix,
            outcome: failures.isEmpty ? "success" : "failure",
            metadata: [
                "count": String(selected.count - skipped),
                "failed": String(failures.count),
                "skipped": String(skipped),
                "sourceBucket": bucket,
                "sourcePrefix": prefix
            ]
        )
        isBusy = false
        onChromeChange?()
    }

    private struct CopyEntry {
        let sourceKey: String
        let destinationKey: String
        let size: Int64
        let eTag: String?
    }

    private func copyCrossAccount(
        items selected: [S3Item],
        sourceAccount: Account,
        sourceSecret: String,
        sourceBucket: String,
        destinationAccount: Account,
        destinationBucket: String,
        destinationPrefix: String,
        move: Bool,
        resolver: CopyConflictResolver?
    ) async {
        guard !destinationBucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setError(NSError(domain: "BucketManager", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Choose a destination bucket."
            ]))
            return
        }
        guard let destinationSecret = try? accounts.secret(for: destinationAccount) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        let prefix = destinationPrefix.isEmpty || destinationPrefix.hasSuffix("/")
            ? destinationPrefix
            : destinationPrefix + "/"
        isBusy = true
        status = "Preparing \(move ? "move" : "copy")…"
        onChromeChange?()

        var entries: [CopyEntry] = []
        do {
            for item in selected {
                if item.kind == .object {
                    entries.append(CopyEntry(
                        sourceKey: item.key,
                        destinationKey: prefix + item.displayName,
                        size: item.size ?? 0,
                        eTag: item.eTag
                    ))
                    continue
                }
                let objects = try await service.listAllObjects(
                    account: sourceAccount,
                    secret: sourceSecret,
                    bucket: sourceBucket,
                    prefix: item.key
                )
                for object in objects {
                    let relative = object.key.hasPrefix(item.key)
                        ? String(object.key.dropFirst(item.key.count))
                        : object.displayName
                    guard !relative.isEmpty || object.key == item.key else { continue }
                    entries.append(CopyEntry(
                        sourceKey: object.key,
                        destinationKey: prefix + item.displayName + "/" + relative,
                        size: object.size ?? 0,
                        eTag: object.eTag
                    ))
                }
            }
        } catch {
            isBusy = false
            setError(error)
            onChromeChange?()
            return
        }

        guard !entries.isEmpty else {
            isBusy = false
            status = "No objects to copy"
            onChromeChange?()
            return
        }

        let destinationKeys = entries.map(\.destinationKey)
        guard Set(destinationKeys).count == destinationKeys.count else {
            isBusy = false
            setError(NSError(domain: "BucketManager", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Multiple selected objects map to the same destination key."
            ]))
            onChromeChange?()
            return
        }
        if storageIdentity(sourceAccount) == storageIdentity(destinationAccount),
           sourceBucket == destinationBucket,
           entries.contains(where: { $0.sourceKey == $0.destinationKey }) {
            isBusy = false
            setError(NSError(domain: "BucketManager", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "The source and destination resolve to the same object."
            ]))
            onChromeChange?()
            return
        }

        var skipped = 0
        status = "Checking destination…"
        onChromeChange?()
        do {
            let existing = try await existingDestinations(
                entries.map { ($0.destinationKey, false) },
                account: destinationAccount, secret: destinationSecret, bucket: destinationBucket
            )
            guard let resolved = try await resolveConflicts(
                planned: entries.map(\.destinationKey), existing: existing, resolver: resolver,
                account: destinationAccount, secret: destinationSecret, bucket: destinationBucket
            ) else {
                status = "Ready"
                isBusy = false
                onChromeChange?()
                return
            }
            entries = zip(entries, resolved).compactMap { entry, destination in
                guard let destination else { return nil }
                return CopyEntry(
                    sourceKey: entry.sourceKey, destinationKey: destination,
                    size: entry.size, eTag: entry.eTag
                )
            }
            skipped = resolved.count - entries.count
        } catch {
            isBusy = false
            setError(error)
            onChromeChange?()
            return
        }
        guard !entries.isEmpty else {
            status = "Skipped \(skipped) existing object\(skipped == 1 ? "" : "s")"
            isBusy = false
            onChromeChange?()
            return
        }

        transfers.batch {
            for entry in entries {
                transfers.enqueueCopy(
                    sourceAccount: sourceAccount,
                    sourceSecret: sourceSecret,
                    sourceBucket: sourceBucket,
                    sourceKey: entry.sourceKey,
                    sourceSize: entry.size,
                    sourceETag: entry.eTag,
                    destinationAccount: destinationAccount,
                    destinationSecret: destinationSecret,
                    destinationBucket: destinationBucket,
                    destinationKey: entry.destinationKey,
                    move: move
                )
            }
        }
        appendLog("Queued \(move ? "move" : "copy") of \(entries.count) object(s) from \(sourceBucket) to \(destinationAccount.displayName)/\(destinationBucket)")
        auditOperation(
            event: move ? "objects.move.queued" : "objects.copy.queued",
            message: "Cross-account transfer queued",
            account: sourceAccount,
            bucket: sourceBucket,
            key: S3Key.parentPrefix(of: entries[0].sourceKey),
            metadata: [
                "count": String(entries.count),
                "destinationAccount": destinationAccount.displayName,
                "destinationBucket": destinationBucket,
                "destinationPrefix": prefix,
                "skipped": String(skipped),
                "sourceBucket": sourceBucket
            ]
        )
        for entry in entries {
            folderStats.invalidate(
                accountID: sourceAccount.id,
                bucket: sourceBucket,
                prefix: S3Key.parentPrefix(of: entry.sourceKey)
            )
        }
        folderStats.invalidate(accountID: destinationAccount.id, bucket: destinationBucket, prefix: prefix)
        status = "Queued \(entries.count) \(move ? "move" : "copy")\(entries.count == 1 ? "" : "s")"
            + (skipped > 0 ? ", skipped \(skipped) existing" : "")
        isBusy = false
        onChromeChange?()
    }

    private func storageIdentity(_ account: Account) -> String {
        var endpoint = account.endpoint?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        while endpoint.hasSuffix("/") { endpoint.removeLast() }
        return [
            account.kind.rawValue,
            endpoint,
            account.region.lowercased(),
            String(account.usePathStyle)
        ].joined(separator: "|")
    }

    /// The planned destination keys that already exist. A key whose
    /// `deniedMeansMissing` flag is set counts as free when HEAD is denied:
    /// same-account copies worked before without read access to the
    /// destination. Any other failure is thrown.
    private func existingDestinations(
        _ keys: [(key: String, deniedMeansMissing: Bool)],
        account: Account, secret: String, bucket: String
    ) async throws -> Set<String> {
        var existing = Set<String>()
        // A folder marker ("photos/") that already exists is the same empty
        // folder, so it never counts as a conflict.
        for entry in keys where !entry.key.hasSuffix("/") {
            do {
                _ = try await service.objectDetails(account: account, secret: secret, bucket: bucket, key: entry.key)
                existing.insert(entry.key)
            } catch {
                if isNotFound(error) || (entry.deniedMeansMissing && isAccessDenied(error)) { continue }
                throw error
            }
        }
        return existing
    }

    /// Applies the user's conflict choice to planned destination keys.
    /// Returns one destination per planned key (nil = skip it), or nil when
    /// the user cancels. Without a resolver an existing destination is an
    /// error, so nothing is ever overwritten silently.
    private func resolveConflicts(
        planned: [String],
        existing: Set<String>,
        resolver: CopyConflictResolver?,
        deniedMeansMissing: Set<String> = [],
        account: Account, secret: String, bucket: String
    ) async throws -> [String?]? {
        guard !existing.isEmpty else { return planned }
        guard let resolver else {
            let message = existing.count == 1
                ? "Destination already contains \(existing.first ?? "")."
                : "Destination already contains \(existing.count) of the objects."
            throw NSError(domain: "BucketManager", code: 8, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let ordered = planned.filter { existing.contains($0) }
        guard let choice = await resolver(ordered, planned.count) else { return nil }
        switch choice {
        case .replace:
            return planned
        case .skip:
            return planned.map { existing.contains($0) ? nil : $0 }
        case .keepBoth:
            var taken = Set(planned)
            var resolved: [String?] = []
            for key in planned {
                guard existing.contains(key) else { resolved.append(key); continue }
                resolved.append(try await firstFreeNumberedKey(
                    for: key, taken: &taken, deniedMeansMissing: deniedMeansMissing.contains(key),
                    account: account, secret: secret, bucket: bucket
                ))
            }
            return resolved
        }
    }

    /// The first "name (n)" form of `key`, from n = 2, that is neither in
    /// `taken` nor already in the bucket. The result is added to `taken`.
    private func firstFreeNumberedKey(
        for key: String,
        taken: inout Set<String>,
        deniedMeansMissing: Bool,
        account: Account, secret: String, bucket: String
    ) async throws -> String {
        var counter = 2
        var candidate = S3Key.numbered(key, counter)
        while true {
            if !taken.contains(candidate) {
                let found = try await existingDestinations(
                    [(candidate, deniedMeansMissing)],
                    account: account, secret: secret, bucket: bucket
                )
                if found.isEmpty { break }
            }
            counter += 1
            guard counter <= 1_000 else {
                throw NSError(domain: "BucketManager", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "No free numbered name for \(key)."
                ])
            }
            candidate = S3Key.numbered(key, counter)
        }
        taken.insert(candidate)
        return candidate
    }

    /// True when HEAD finds the key; false only on a definite 404. Any other
    /// failure (503, 500, wrong region…) is thrown so a conflict check can
    /// never pass by accident.
    private func objectExists(account: Account, secret: String, bucket: String, key: String) async throws -> Bool {
        do {
            _ = try await service.objectDetails(account: account, secret: secret, bucket: bucket, key: key)
            return true
        } catch {
            if isNotFound(error) { return false }
            throw error
        }
    }

    private func isAccessDenied(_ error: Error) -> Bool {
        if let status = S3Service.httpStatus(of: error) { return status == 403 }
        let text = String(describing: error).lowercased()
        return text.contains("accessdenied") || text.contains("status code: 403")
    }

    /// A definite 404. The SDK reports every bodyless HEAD failure as
    /// UnknownHTTPServiceError, so the status code decides, not the text.
    private func isNotFound(_ error: Error) -> Bool {
        if let status = S3Service.httpStatus(of: error) { return status == 404 }
        let text = String(describing: error).lowercased()
        return text.contains("nosuchkey")
            || text.contains("nosuchbucket")
            || text.contains("status code: 404")
    }

    func copySelectionToClipboard(cut: Bool) {
        // Copying only deleted rows must not wipe what is already on the clipboard.
        guard let account = selectedAccount, let bucket = selectedBucket, !liveSelection.isEmpty else { return }
        clipboard = selectedItems.filter { !$0.isDeleted }.map {
            ClipboardItem(
                accountID: account.id,
                bucket: bucket,
                key: $0.key,
                size: $0.size,
                eTag: $0.eTag,
                isFolder: $0.kind == .folder
            )
        }
        clipboardIsCut = cut
        appendLog("\(cut ? "Cut" : "Copied") \(clipboard.count) object(s)")
    }

    var hasClipboard: Bool { !clipboard.isEmpty }

    func paste(resolveConflicts resolver: CopyConflictResolver? = nil) async {
        guard !pasteInFlight else { return }
        pasteInFlight = true
        defer { pasteInFlight = false }
        guard let account = selectedAccount, let bucket = selectedBucket, !clipboard.isEmpty else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        if clipboard.contains(where: \.isFolder) {
            setError(NSError(domain: "BucketManager", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Paste supports objects only. Use Copy to… for folders."
            ]))
            return
        }
        // Captured once: the user may open another folder, or copy/cut
        // something else, while this runs.
        let targetPrefix = prefix
        let entries = clipboard
        let isCut = clipboardIsCut
        var destinationKeys = Set<String>()
        var inPlace: [Bool] = []
        for entry in entries {
            guard let sourceAccount = accounts.account(id: entry.accountID),
                  (try? accounts.secret(for: sourceAccount)) != nil else {
                setError(S3ServiceError.missingCredentials)
                return
            }
            let name = String(entry.key.split(separator: "/").last ?? "object")
            let destination = targetPrefix + name
            guard destinationKeys.insert(destination).inserted else {
                setError(NSError(domain: "BucketManager", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "Multiple clipboard items map to the same destination key."
                ]))
                return
            }
            inPlace.append(
                storageIdentity(sourceAccount) == storageIdentity(account)
                    && entry.bucket == bucket
                    && entry.key == destination
            )
        }
        let planned = entries.map { targetPrefix + String($0.key.split(separator: "/").last ?? "object") }
        // A cut pasted back where it came from is already where it belongs.
        if isCut, !inPlace.contains(false) {
            if clipboard == entries { clipboard = [] }
            status = "Already in this folder"
            onChromeChange?()
            return
        }
        let destinationFor: [String?]
        status = "Checking destination…"
        onChromeChange?()
        do {
            let deniedMeansMissing = Set(zip(entries, planned).filter { $0.0.accountID == account.id }.map(\.1))
            let others = zip(planned, inPlace).filter { !$0.1 }.map(\.0)
            let existing = try await existingDestinations(
                others.map { ($0, deniedMeansMissing.contains($0)) },
                account: account, secret: secret, bucket: bucket
            )
            guard let resolvedOthers = try await resolveConflicts(
                planned: others, existing: existing, resolver: resolver,
                deniedMeansMissing: deniedMeansMissing,
                account: account, secret: secret, bucket: bucket
            ) else {
                status = "Ready"
                onChromeChange?()
                return
            }
            // Copies pasted onto themselves become numbered duplicates
            // without asking; cut ones need no work at all.
            var taken = Set(planned).union(resolvedOthers.compactMap { $0 })
            var resolved: [String?] = []
            var nextOther = 0
            for (key, isInPlace) in zip(planned, inPlace) {
                if !isInPlace {
                    resolved.append(resolvedOthers[nextOther])
                    nextOther += 1
                } else if isCut {
                    resolved.append(nil)
                } else {
                    resolved.append(try await firstFreeNumberedKey(
                        for: key, taken: &taken, deniedMeansMissing: deniedMeansMissing.contains(key),
                        account: account, secret: secret, bucket: bucket
                    ))
                }
            }
            destinationFor = resolved
        } catch {
            setError(error, keys: planned)
            return
        }
        let alreadyInPlace = isCut ? inPlace.filter { $0 }.count : 0
        let skipped = destinationFor.filter { $0 == nil }.count - alreadyInPlace
        let copies = entries.count - skipped - alreadyInPlace
        // Skipped items were not moved, so they stay cut for another paste.
        let stillCut = entries.indices.filter { destinationFor[$0] == nil && !inPlace[$0] }.map { entries[$0] }
        guard copies > 0 else {
            if isCut, clipboard == entries { clipboard = stillCut }
            status = "Skipped \(skipped) existing object\(skipped == 1 ? "" : "s")"
            onChromeChange?()
            return
        }
        isBusy = true
        status = "Pasting \(copies) object(s)…"
        onChromeChange?()
        var queued = 0
        do {
            for (entry, resolved) in zip(entries, destinationFor) {
                guard let destination = resolved else { continue }
                guard let sourceAccount = accounts.account(id: entry.accountID) else {
                    throw S3ServiceError.missingCredentials
                }
                let sourceSecret = try accounts.secret(for: sourceAccount)
                if sourceAccount.id == account.id {
                    try await service.copyObject(
                        account: account, secret: secret,
                        sourceBucket: entry.bucket, sourceKey: entry.key,
                        destinationBucket: bucket, destinationKey: destination
                    )
                    if isCut {
                        try await service.delete(
                            account: account, secret: secret, bucket: entry.bucket, key: entry.key
                        )
                    }
                } else {
                    transfers.enqueueCopy(
                        sourceAccount: sourceAccount,
                        sourceSecret: sourceSecret,
                        sourceBucket: entry.bucket,
                        sourceKey: entry.key,
                        sourceSize: entry.size ?? 0,
                        sourceETag: entry.eTag,
                        destinationAccount: account,
                        destinationSecret: secret,
                        destinationBucket: bucket,
                        destinationKey: destination,
                        move: isCut
                    )
                    queued += 1
                }
            }
            appendLog(
                queued > 0
                    ? "Queued \(queued) cross-account paste(s) into \(bucket)/\(targetPrefix)"
                    : "Pasted \(copies) object(s) into \(bucket)/\(targetPrefix)"
            )
            auditOperation(
                event: isCut ? "clipboard.moved" : "clipboard.copied",
                message: queued > 0 ? "Cross-account clipboard transfer queued" : "Clipboard paste completed",
                account: account,
                bucket: bucket,
                key: targetPrefix,
                metadata: [
                    "count": String(copies),
                    "skipped": String(skipped),
                    "alreadyInPlace": String(alreadyInPlace),
                    "queuedCrossAccount": String(queued)
                ]
            )
            let pastedEntries = entries
            if isCut, clipboard == entries {
                clipboard = stillCut
            }
            status = queued > 0 ? "Queued \(queued) cross-account transfer\(queued == 1 ? "" : "s")" : "Ready"
            if skipped > 0 {
                status = queued > 0
                    ? status + ", skipped \(skipped) existing"
                    : "Skipped \(skipped) existing object\(skipped == 1 ? "" : "s")"
            }
            for entry in pastedEntries {
                let sourcePrefix = S3Key.parentPrefix(of: entry.key)
                folderStats.invalidate(accountID: entry.accountID, bucket: entry.bucket, prefix: sourcePrefix)
            }
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: targetPrefix)
            await reload(useCache: false)
        } catch {
            setError(error)
        }
        isBusy = false
        onChromeChange?()
    }

    func createBucket(named name: String) async {
        guard let account = selectedAccount else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        do {
            try await service.createBucket(account: account, secret: secret, name: name)
            appendLog("Created bucket \(name)")
            auditOperation(
                event: "bucket.created",
                message: "Bucket created",
                account: account,
                bucket: name
            )
            await refreshBuckets()
        } catch {
            auditOperation(
                event: "bucket.create.failed",
                message: "Bucket creation failed",
                account: account,
                bucket: name,
                outcome: "failure"
            )
            setError(error)
        }
    }

    func deleteBucket(_ name: String) async {
        guard let account = selectedAccount else { return }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        do {
            try await service.deleteBucket(account: account, secret: secret, name: name)
            appendLog("Deleted bucket \(name)")
            auditOperation(
                event: "bucket.deleted",
                message: "Bucket deleted",
                account: account,
                bucket: name
            )
            folderStats.invalidateBucket(accountID: account.id, bucket: name)
            if selectedBucket == name {
                selectedBucket = nil
                items = []
            }
            await refreshBuckets()
            onFilesChange?()
            onChromeChange?()
        } catch {
            auditOperation(
                event: "bucket.delete.failed",
                message: "Bucket deletion failed",
                account: account,
                bucket: name,
                outcome: "failure"
            )
            setError(error)
        }
    }

    private func auditOperation(
        event: String,
        message: String,
        account: Account,
        bucket: String?,
        key: String? = nil,
        outcome: String = "success",
        metadata: [String: String] = [:]
    ) {
        LogStore.shared.audit(
            event: event,
            message: message,
            accountID: account.id,
            accountName: account.displayName,
            bucket: bucket,
            key: key,
            outcome: outcome,
            metadata: metadata
        )
    }

    // MARK: - Inspector

    private func metadataKey(_ account: Account, _ bucket: String, _ key: String) -> String {
        account.id.uuidString + "\u{1F}" + bucket + "\u{1F}" + key
    }

    private func cacheDetails(_ value: ObjectDetails, for key: String) {
        detailsCache[key] = (value, Date())
        trimMetadataCaches()
    }

    private func cacheTags(_ value: [String: String], for key: String) {
        tagsCache[key] = (value, Date())
        trimMetadataCaches()
    }

    private func trimMetadataCaches() {
        let now = Date()
        detailsCache = detailsCache.filter { now.timeIntervalSince($0.value.at) < metadataTTL }
        tagsCache = tagsCache.filter { now.timeIntervalSince($0.value.at) < metadataTTL }
        if detailsCache.count > metadataCacheLimit {
            for entry in detailsCache.sorted(by: { $0.value.at < $1.value.at }).prefix(detailsCache.count - metadataCacheLimit) {
                detailsCache[entry.key] = nil
            }
        }
        if tagsCache.count > metadataCacheLimit {
            for entry in tagsCache.sorted(by: { $0.value.at < $1.value.at }).prefix(tagsCache.count - metadataCacheLimit) {
                tagsCache[entry.key] = nil
            }
        }
    }

    private func isCurrent(_ item: S3Item, account: Account, bucket: String) -> Bool {
        selectedAccount?.id == account.id && selectedBucket == bucket && selectedItem?.key == item.key
    }

    func inspectorLoaded(_ tab: String, for item: S3Item) -> Bool {
        switch tab {
        case "properties", "headers": return detailsKey == item.key
        case "tags": return tagsKey == item.key
        case "permissions": return aclKey == item.key
        case "versions": return versionsKey == item.key
        case "preview": return previewKey == item.key
        default: return true
        }
    }

    func loadDetails(for item: S3Item, force: Bool = false) async {
        guard item.kind == .object, !item.isDeleted, let account = selectedAccount, let bucket = selectedBucket else { return }
        if isDemoData {
            details = ObjectDetails(
                contentType: item.fileExtension == "png" ? "image/png" : "application/octet-stream",
                contentLength: item.size,
                eTag: item.eTag,
                lastModified: item.lastModified,
                storageClass: item.storageClass,
                versionID: "demo-v1",
                metadata: ["owner": "demo", "source": "sample-data"],
                tags: ["team": "design", "environment": "demo"]
            )
            detailsKey = item.key
            onDetailsChange?()
            return
        }
        let cacheKey = metadataKey(account, bucket, item.key)

        if !force, let cached = detailsCache[cacheKey], Date().timeIntervalSince(cached.at) < metadataTTL {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            details = cached.details
            detailsKey = item.key
            onDetailsChange?()
            return
        }
        if !force, detailsKey == item.key, details != nil { return }
        guard !inflightDetails.contains(cacheKey) else { return }
        inflightDetails.insert(cacheKey)
        defer { inflightDetails.remove(cacheKey) }

        guard let secret = try? accounts.secret(for: account) else { return }
        do {
            let loaded = try await service.objectDetails(
                account: account, secret: secret, bucket: bucket, key: item.key
            )
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            details = loaded
            detailsKey = item.key
            cacheDetails(loaded, for: cacheKey)
            onDetailsChange?()
        } catch {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            details = nil
            detailsKey = item.key
            onDetailsChange?()
            setError(error)
        }
    }

    func loadTags(for item: S3Item, force: Bool = false) async {
        guard item.kind == .object, !item.isDeleted, let account = selectedAccount, let bucket = selectedBucket else { return }
        if isDemoData {
            tags = ["team": "design", "environment": "demo"]
            tagsKey = item.key
            onDetailsChange?()
            return
        }
        let cacheKey = metadataKey(account, bucket, item.key)

        if !force, let cached = tagsCache[cacheKey], Date().timeIntervalSince(cached.at) < metadataTTL {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            tags = cached.tags
            tagsKey = item.key
            onDetailsChange?()
            return
        }
        if !force, tagsKey == item.key { return }
        guard !inflightTags.contains(cacheKey) else { return }
        inflightTags.insert(cacheKey)
        defer { inflightTags.remove(cacheKey) }

        guard let secret = try? accounts.secret(for: account) else { return }
        do {
            let loaded = try await service.objectTags(
                account: account, secret: secret, bucket: bucket, key: item.key
            )
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            tags = loaded
            tagsKey = item.key
            cacheTags(loaded, for: cacheKey)
            onDetailsChange?()
        } catch {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            tags = [:]
            tagsKey = item.key
            onDetailsChange?()
            setError(error)
        }
    }

    func loadVersions(for item: S3Item, force: Bool = false) async {
        guard item.kind == .object, let account = selectedAccount, let bucket = selectedBucket else { return }
        if isDemoData {
            versions = [ObjectVersion(
                versionID: "demo-v1", isLatest: true, isDeleteMarker: false,
                size: item.size, lastModified: item.lastModified, eTag: item.eTag,
                storageClass: item.storageClass
            )]
            versionsKey = item.key
            onDetailsChange?()
            return
        }
        if !force, versionsKey == item.key { return }
        // Scoped to account and bucket: the same key in another bucket is a
        // different object and must not be skipped as "already loading".
        let inflightKey = "\(account.id)/\(bucket)/\(item.key)"
        guard !inflightVersions.contains(inflightKey) else { return }
        inflightVersions.insert(inflightKey)
        defer { inflightVersions.remove(inflightKey) }

        guard let secret = try? accounts.secret(for: account) else { return }
        do {
            let loaded = try await service.versions(
                account: account, secret: secret, bucket: bucket, key: item.key
            )
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            versions = loaded
            versionsKey = item.key
            onDetailsChange?()
        } catch {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            versions = []
            versionsKey = item.key
            onDetailsChange?()
            setError(error)
        }
    }

    enum VersionAction {
        case restore
        case delete

        var event: String { self == .restore ? "object.version.restored" : "object.version.deleted" }
        var message: String { self == .restore ? "Object version restored" : "Object version deleted" }
    }

    /// Restore copies a version over the key; delete removes it permanently.
    /// Both refresh the listing and the version history afterwards.
    /// The object whose history `versions` holds. Version actions must target
    /// this, not the selection, which can change while the panel is open.
    var versionsOwner: S3Item? {
        guard let versionsKey else { return nil }
        return items.first { $0.key == versionsKey && $0.kind == .object }
    }

    @discardableResult
    func apply(_ action: VersionAction, to version: ObjectVersion, of item: S3Item) async -> Bool {
        guard item.kind == .object, let account = selectedAccount, let bucket = selectedBucket else { return false }
        // Refuse a version that was listed for a different object.
        if let versionsKey, versionsKey != item.key, versions.contains(version) { return false }
        if action == .restore, version.isDeleteMarker || version.isLatest { return false }
        if action == .restore, let blocker = S3Service.restoreBlocker(size: version.size) {
            setError(S3ServiceError.restoreUnsupported(blocker))
            return false
        }
        if isDemoData {
            appendLog("Demo data is read-only")
            return false
        }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return false
        }
        let metadata = ["versionId": version.versionID, "deleteMarker": String(version.isDeleteMarker)]
        do {
            switch action {
            case .restore:
                try await service.restoreVersion(
                    account: account, secret: secret, bucket: bucket, key: item.key, versionID: version.versionID
                )
                appendLog("Restored \(item.key) to version \(version.versionID)", keys: [item.key])
            case .delete:
                try await service.deleteVersion(
                    account: account, secret: secret, bucket: bucket, key: item.key, versionID: version.versionID
                )
                appendLog("Deleted version \(version.versionID) of \(item.key)", keys: [item.key])
            }
            auditOperation(
                event: action.event, message: action.message,
                account: account, bucket: bucket, key: item.key, metadata: metadata
            )
            detailsCache[metadataKey(account, bucket, item.key)] = nil
            folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: S3Key.parentPrefix(of: item.key))
            await reload(useCache: false)
            await loadVersions(for: item, force: true)
            return true
        } catch {
            auditOperation(
                event: action.event + ".failed", message: action.message + " failed",
                account: account, bucket: bucket, key: item.key, outcome: "failure", metadata: metadata
            )
            setError(error)
            return false
        }
    }

    func setShowDeletedObjects(_ show: Bool) async {
        guard show != showDeletedObjects else { return }
        applyShowDeleted(show)
        guard show, !isDemoData else { return }
        // A new generation, so a listing already in flight (without deleted
        // rows) cannot finish after this one and overwrite it.
        listingRequestID += 1
        await reload(useCache: true, generation: listingRequestID)
    }

    /// Updates the flag and the rows already on screen; live listings then
    /// reload to fetch delete markers, while demo data adds a sample row.
    func applyShowDeleted(_ show: Bool) {
        showDeletedObjects = show
        if !show { items.removeAll(where: \.isDeleted) }
        if show, isDemoData {
            items.append(S3Item(
                key: prefix + "IMG_7070.JPG", kind: .object,
                lastModified: Date().addingTimeInterval(-2 * 86_400), isDeleted: true
            ))
            sortItems()
        }
        pruneSelection()
        onFilesChange?()
        onChromeChange?()
    }

    /// Removes the delete marker that hides each object, so its most recent
    /// data version becomes current again.
    func undelete(items selected: [S3Item]) async {
        let targets = selected.filter { $0.isDeleted && $0.kind == .object }
        guard let account = selectedAccount, let bucket = selectedBucket, !targets.isEmpty else { return }
        if isDemoData {
            appendLog("Demo data is read-only")
            return
        }
        guard let secret = try? accounts.secret(for: account) else {
            setError(S3ServiceError.missingCredentials)
            return
        }
        var restored = 0
        var failure: Error?
        for item in targets {
            do {
                // Deleting an already-deleted object stacks markers; every one
                // newer than the latest data version must go. Timestamps are
                // only second-precise, so re-list until no marker is current.
                var removed: [String] = []
                for _ in 0..<5 {
                    let history = try await service.versions(
                        account: account, secret: secret, bucket: bucket, key: item.key
                    )
                    guard history.contains(where: { $0.isDeleteMarker && $0.isLatest }) else { break }
                    let markers = Self.markersHidingLatestData(history)
                    let targets = markers.isEmpty ? history.filter { $0.isDeleteMarker && $0.isLatest } : markers
                    for marker in targets {
                        try await service.deleteVersion(
                            account: account, secret: secret, bucket: bucket, key: item.key, versionID: marker.versionID
                        )
                        removed.append(marker.versionID)
                    }
                }
                guard !removed.isEmpty else { continue }
                restored += 1
                auditOperation(
                    event: "object.undeleted", message: "Object undeleted",
                    account: account, bucket: bucket, key: item.key,
                    metadata: ["versionId": removed[0], "markers": String(removed.count)]
                )
            } catch {
                auditOperation(
                    event: "object.undelete.failed", message: "Object undelete failed",
                    account: account, bucket: bucket, key: item.key, outcome: "failure"
                )
                failure = error
            }
        }
        appendLog("Undeleted \(restored) of \(targets.count) object(s)")
        folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: prefix)
        await reload(useCache: false)
        // Reported after the reload, which would otherwise clear it.
        if let failure { setError(failure) }
    }

    /// Delete markers newer than the most recent data version, newest first.
    /// Empty when the object is not hidden by a marker.
    nonisolated static func markersHidingLatestData(_ history: [ObjectVersion]) -> [ObjectVersion] {
        let newestFirst = history.sorted {
            let (a, b) = ($0.lastModified ?? .distantPast, $1.lastModified ?? .distantPast)
            return a != b ? a > b : ($0.isLatest && !$1.isLatest)
        }
        guard newestFirst.first?.isDeleteMarker == true else { return [] }
        return Array(newestFirst.prefix { $0.isDeleteMarker })
    }

    func loadACL(for item: S3Item, force: Bool = false) async {
        guard item.kind == .object, !item.isDeleted, let account = selectedAccount, let bucket = selectedBucket else { return }
        if isDemoData {
            acl = ["FULL_CONTROL — demo-owner", "READ — demo-reader"]
            aclKey = item.key
            onDetailsChange?()
            return
        }
        if !force, aclKey == item.key { return }
        // Scoped to account and bucket: the same key in another bucket is a
        // different object and must not be skipped as "already loading".
        let inflightKey = "\(account.id)/\(bucket)/\(item.key)"
        guard !inflightACL.contains(inflightKey) else { return }
        inflightACL.insert(inflightKey)
        defer { inflightACL.remove(inflightKey) }

        guard let secret = try? accounts.secret(for: account) else { return }
        do {
            let loaded = try await service.objectACL(
                account: account, secret: secret, bucket: bucket, key: item.key
            )
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            acl = loaded
            aclKey = item.key
            onDetailsChange?()
        } catch {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            acl = []
            aclKey = item.key
            onDetailsChange?()
            setError(error)
        }
    }

    func loadPreview(for item: S3Item, force: Bool = false) async {
        guard item.kind == .object, !item.isDeleted, let account = selectedAccount, let bucket = selectedBucket else { return }
        if isDemoData {
            previewText = "[demo preview] \(item.displayName) — \((item.size ?? 0).byteString)"
            previewImage = nil
            previewKey = item.key
            onDetailsChange?()
            return
        }
        if !force, previewKey == item.key, previewText != nil || previewImage != nil { return }
        // Scoped to account and bucket: the same key in another bucket is a
        // different object and must not be skipped as "already loading".
        let inflightKey = "\(account.id)/\(bucket)/\(item.key)"
        guard !inflightPreview.contains(inflightKey) else { return }
        inflightPreview.insert(inflightKey)
        defer { inflightPreview.remove(inflightKey) }

        guard let secret = try? accounts.secret(for: account) else { return }
        do {
            let data = try await service.previewData(
                account: account, secret: secret, bucket: bucket, key: item.key
            )
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            if ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "heic"].contains(item.fileExtension),
               let image = NSImage(data: data) {
                previewImage = image
                previewText = nil
            } else if let text = String(data: data, encoding: .utf8) {
                previewImage = nil
                previewText = String(text.prefix(200_000))
            } else {
                previewImage = nil
                previewText = "[binary] \(item.displayName) — first \(Int64(data.count).byteString)"
            }
            previewKey = item.key
            onDetailsChange?()
        } catch {
            guard isCurrent(item, account: account, bucket: bucket) else { return }
            previewImage = nil
            previewText = "Preview failed: \(S3ErrorPresenter.message(for: error))"
            previewKey = item.key
            onDetailsChange?()
        }
    }

    func resetInspector() {
        details = nil
        versions = []
        acl = []
        tags = [:]
        previewText = nil
        previewImage = nil
        detailsKey = nil
        versionsKey = nil
        aclKey = nil
        tagsKey = nil
        previewKey = nil
        onDetailsChange?()
    }

    // MARK: - Log

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func appendLog(_ message: String, keys: [String] = []) {
        AppLog.shared.log(message, objectKeys: keys)
        logs.append("\(Self.logTimeFormatter.string(from: Date()))  \(message)")
        if logs.count > 1000 { logs.removeFirst(logs.count - 1000) }
        onLogChange?()
    }

    // MARK: - Helpers

    private var transferRefreshPending = false

    /// Refreshes the open folder after a transfer that changed it. Downloads
    /// never do, and a burst of finished uploads refreshes once. The reload
    /// keeps the selection and inspector (it bypasses the listing cache
    /// without resetting them).
    private func transferFinished(_ task: TransferTask) {
        guard let account = selectedAccount, let bucket = selectedBucket,
              Self.transfer(task, changes: account.id, bucket: bucket, prefix: prefix) else { return }
        // Every folder between the open one and the changed object has a new size.
        var changedKeys: [String] = []
        if task.direction == .upload || task.moveSource { changedKeys.append(task.key) }
        if task.direction == .copy, task.destinationBucket == bucket, let key = task.destinationKey { changedKeys.append(key) }
        for key in changedKeys {
            for folder in Self.folders(between: prefix, and: key) {
                folderStats.invalidate(accountID: account.id, bucket: bucket, prefix: folder)
            }
        }
        guard !transferRefreshPending else { return }
        transferRefreshPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            self.transferRefreshPending = false
            guard let account = self.selectedAccount, let bucket = self.selectedBucket else { return }
            await self.service.invalidateListing(account: account.id, bucket: bucket, prefix: self.prefix)
            await self.reload(useCache: true, keepingError: true)
        }
    }

    /// Folder prefixes below `prefix` that contain `key`, e.g. "docs/" and
    /// "docs/sub/" for key "docs/sub/a.txt" when viewing the bucket root.
    nonisolated static func folders(between prefix: String, and key: String) -> [String] {
        guard key.hasPrefix(prefix) else { return [] }
        let parts = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).dropLast()
        var folders: [String] = []
        var current = prefix
        for part in parts where !part.isEmpty {
            current += part + "/"
            folders.append(current)
        }
        return folders
    }

    /// Whether a finished transfer added or removed something at or below the
    /// folder being viewed.
    nonisolated static func transfer(_ task: TransferTask, changes accountID: UUID, bucket: String, prefix: String) -> Bool {
        switch task.direction {
        case .download:
            return false
        case .upload:
            return task.accountID == accountID && task.bucket == bucket && task.key.hasPrefix(prefix)
        case .copy:
            let destination = task.destinationAccountID == accountID
                && task.destinationBucket == bucket
                && (task.destinationKey ?? "").hasPrefix(prefix)
            let movedFromHere = task.moveSource
                && task.accountID == accountID && task.bucket == bucket && task.key.hasPrefix(prefix)
            return destination || movedFromHere
        }
    }

    /// - Parameter keys: object keys the message may mention, so stored logs
    ///   can hide them when "Include object keys" is off.
    private func setError(_ error: Error, keys: [String] = []) {
        errorMessage = S3ErrorPresenter.message(for: error)
        status = "Error"
        AppLog.shared.error(errorMessage ?? "S3 operation failed", objectKeys: keys)
        appendLog("Error: \(errorMessage ?? "")", keys: keys)
        onChromeChange?()
    }
}

extension Double {
    var rateString: String {
        guard self > 0 else { return "0 KB/s" }
        return "\(Int64(self).byteString)/s"
    }
}
