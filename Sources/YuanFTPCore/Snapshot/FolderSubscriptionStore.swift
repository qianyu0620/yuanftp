import Foundation

public struct SubscribedFolder: Codable, Identifiable, Hashable, Sendable {
    public var id: String {
        DirectorySnapshotStore.makeKey(serverKey: serverKey, path: path)
    }

    public var serverKey: String
    public var serverDisplayName: String
    public var path: String
    public var folderName: String
    public var subscribedAt: Date
    public var lastCheckedAt: Date?
    public var lastChangeCount: Int
    public var lastScannedDirectoryCount: Int
    public var lastScannedFileCount: Int
    public var lastCheckWasComplete: Bool

    public init(
        serverKey: String,
        serverDisplayName: String,
        path: String,
        folderName: String? = nil,
        subscribedAt: Date = Date(),
        lastCheckedAt: Date? = nil,
        lastChangeCount: Int = 0,
        lastScannedDirectoryCount: Int = 0,
        lastScannedFileCount: Int = 0,
        lastCheckWasComplete: Bool = false
    ) {
        let normalized = ListingParser.normalizeRemotePath(path)
        self.serverKey = serverKey
        self.serverDisplayName = serverDisplayName
        self.path = normalized
        if let folderName, !folderName.isEmpty {
            self.folderName = folderName
        } else if normalized == "/" {
            self.folderName = "/"
        } else {
            self.folderName = (normalized as NSString).lastPathComponent
        }
        self.subscribedAt = subscribedAt
        self.lastCheckedAt = lastCheckedAt
        self.lastChangeCount = lastChangeCount
        self.lastScannedDirectoryCount = lastScannedDirectoryCount
        self.lastScannedFileCount = lastScannedFileCount
        self.lastCheckWasComplete = lastCheckWasComplete
    }

    private enum CodingKeys: String, CodingKey {
        case serverKey, serverDisplayName, path, folderName, subscribedAt
        case lastCheckedAt, lastChangeCount
        case lastScannedDirectoryCount, lastScannedFileCount, lastCheckWasComplete
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serverKey = try c.decode(String.self, forKey: .serverKey)
        self.serverDisplayName = try c.decode(String.self, forKey: .serverDisplayName)
        self.path = try c.decode(String.self, forKey: .path)
        self.folderName = try c.decode(String.self, forKey: .folderName)
        self.subscribedAt = try c.decode(Date.self, forKey: .subscribedAt)
        self.lastCheckedAt = try c.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        self.lastChangeCount = try c.decodeIfPresent(Int.self, forKey: .lastChangeCount) ?? 0
        self.lastScannedDirectoryCount = try c.decodeIfPresent(Int.self, forKey: .lastScannedDirectoryCount) ?? 0
        self.lastScannedFileCount = try c.decodeIfPresent(Int.self, forKey: .lastScannedFileCount) ?? 0
        self.lastCheckWasComplete = try c.decodeIfPresent(Bool.self, forKey: .lastCheckWasComplete) ?? (self.lastCheckedAt != nil)
    }
}

public struct SubscribedFolderCheckResult: Identifiable, Sendable {
    public var id: String { subscription.id }
    public var subscription: SubscribedFolder
    public var checkedAt: Date
    public var isFirstBaseline: Bool
    public var errorMessage: String?
    public var subpathDiffs: [SubfolderUpdateSummary]
    public var rawScannedSnapshots: [String: [RemoteItem]]
    public var scannedDirectoryCount: Int
    public var scannedFileCount: Int
    public var failedPaths: [String]
    public var isTruncated: Bool
    public var isAcknowledged: Bool

    public init(
        subscription: SubscribedFolder,
        checkedAt: Date = Date(),
        isFirstBaseline: Bool = false,
        errorMessage: String? = nil,
        subpathDiffs: [SubfolderUpdateSummary] = [],
        rawScannedSnapshots: [String: [RemoteItem]] = [:],
        scannedDirectoryCount: Int? = nil,
        scannedFileCount: Int? = nil,
        failedPaths: [String] = [],
        isTruncated: Bool = false,
        isAcknowledged: Bool = false
    ) {
        self.subscription = subscription
        self.checkedAt = checkedAt
        self.isFirstBaseline = isFirstBaseline
        self.errorMessage = errorMessage
        self.subpathDiffs = subpathDiffs
        self.rawScannedSnapshots = rawScannedSnapshots
        self.scannedDirectoryCount = scannedDirectoryCount ?? rawScannedSnapshots.count
        if let scannedFileCount {
            self.scannedFileCount = scannedFileCount
        } else {
            self.scannedFileCount = rawScannedSnapshots.values.reduce(0) { sum, items in
                sum + items.reduce(0) { $0 + ($1.isDirectory ? 0 : 1) }
            }
        }
        self.failedPaths = failedPaths
        self.isTruncated = isTruncated
        self.isAcknowledged = isAcknowledged
    }

    public var changedFiles: [RemoteItem] {
        var seen = Set<String>()
        var files: [RemoteItem] = []
        for diff in subpathDiffs {
            for item in diff.addedItems + diff.modifiedItems where !item.isDirectory {
                if seen.insert(item.id).inserted {
                    files.append(item)
                }
            }
        }
        return files
    }

    public var totalAddedCount: Int {
        subpathDiffs.reduce(0) { $0 + $1.addedItems.count }
    }

    public var totalModifiedCount: Int {
        subpathDiffs.reduce(0) { $0 + $1.modifiedItems.count }
    }

    public var totalRemovedCount: Int {
        subpathDiffs.reduce(0) { $0 + $1.removedEntries.count }
    }

    public var totalChangeCount: Int {
        subpathDiffs.reduce(0) { $0 + $1.changeCount }
    }

    public var hasChanges: Bool {
        totalChangeCount > 0
    }

    public var isComplete: Bool {
        errorMessage == nil && failedPaths.isEmpty && !isTruncated && scannedDirectoryCount > 0
    }

    public var hasIncompleteWarning: Bool {
        !isComplete && !isAcknowledged
    }

    public var hasNotableAlert: Bool {
        hasChanges || hasIncompleteWarning
    }
}

/// Thread-safe persistent store for user-subscribed remote folders (`subscriptions.json`).
public final class FolderSubscriptionStore: @unchecked Sendable {
    public static let shared = FolderSubscriptionStore()
    private let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.yuanftp.subscriptions.io", qos: .utility)
    private var entries: [String: SubscribedFolder] = [:]
    private var mutationGeneration: UInt64 = 0
    private var persistedGeneration: UInt64 = 0

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("subscriptions.json")
        }
        load()
    }

    public func isSubscribed(serverKey: String, path: String) -> Bool {
        let key = DirectorySnapshotStore.makeKey(serverKey: serverKey, path: path)
        lock.lock()
        defer { lock.unlock() }
        return entries[key] != nil
    }

    public func subscriptions(for serverKey: String) -> [SubscribedFolder] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values
            .filter { $0.serverKey == serverKey }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    public func allSubscriptions() -> [SubscribedFolder] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.sorted { lhs, rhs in
            if lhs.serverDisplayName != rhs.serverDisplayName {
                return lhs.serverDisplayName.localizedStandardCompare(rhs.serverDisplayName) == .orderedAscending
            }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    @discardableResult
    public func subscribe(
        serverKey: String,
        serverDisplayName: String,
        path: String,
        folderName: String? = nil,
        now: Date = Date(),
        persist: Bool = true
    ) -> SubscribedFolder {
        let normalized = ListingParser.normalizeRemotePath(path)
        let key = DirectorySnapshotStore.makeKey(serverKey: serverKey, path: normalized)
        lock.lock()
        let entry: SubscribedFolder
        if var existing = entries[key] {
            existing.serverDisplayName = serverDisplayName
            if let folderName, !folderName.isEmpty {
                existing.folderName = folderName
            }
            entries[key] = existing
            entry = existing
        } else {
            let created = SubscribedFolder(
                serverKey: serverKey,
                serverDisplayName: serverDisplayName,
                path: normalized,
                folderName: folderName,
                subscribedAt: now
            )
            entries[key] = created
            entry = created
        }
        mutationGeneration &+= 1
        lock.unlock()
        if persist {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }
        return entry
    }

    public func unsubscribe(serverKey: String, path: String, persist: Bool = true) {
        let key = DirectorySnapshotStore.makeKey(serverKey: serverKey, path: path)
        lock.lock()
        let removed = entries.removeValue(forKey: key) != nil
        if removed {
            mutationGeneration &+= 1
        }
        lock.unlock()
        if removed && persist {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }
    }

    /// Toggles subscription state and returns `true` if now subscribed, `false` if unsubscribed.
    @discardableResult
    public func toggleSubscription(
        serverKey: String,
        serverDisplayName: String,
        path: String,
        folderName: String? = nil
    ) -> Bool {
        if isSubscribed(serverKey: serverKey, path: path) {
            unsubscribe(serverKey: serverKey, path: path)
            return false
        } else {
            subscribe(serverKey: serverKey, serverDisplayName: serverDisplayName, path: path, folderName: folderName)
            return true
        }
    }

    public func updateCheckMetadata(
        serverKey: String,
        path: String,
        checkedAt: Date,
        changeCount: Int,
        scannedDirectoryCount: Int? = nil,
        scannedFileCount: Int? = nil,
        isComplete: Bool = true,
        persist: Bool = false
    ) {
        let key = DirectorySnapshotStore.makeKey(serverKey: serverKey, path: path)
        lock.lock()
        guard var existing = entries[key] else {
            lock.unlock()
            return
        }
        existing.lastCheckedAt = checkedAt
        existing.lastChangeCount = changeCount
        if let scannedDirectoryCount {
            existing.lastScannedDirectoryCount = scannedDirectoryCount
        }
        if let scannedFileCount {
            existing.lastScannedFileCount = scannedFileCount
        }
        existing.lastCheckWasComplete = isComplete
        entries[key] = existing
        mutationGeneration &+= 1
        lock.unlock()
        if persist {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }
    }

    public func flush() {
        ioQueue.sync { self.persistLatestOnIOQueue() }
    }

    public func flushAsync() {
        ioQueue.async { [weak self] in
            self?.persistLatestOnIOQueue()
        }
    }

    private func persistLatestOnIOQueue() {
        lock.lock()
        guard mutationGeneration > persistedGeneration else {
            lock.unlock()
            return
        }
        let snapshot = entries
        let gen = mutationGeneration
        lock.unlock()
        writeToDisk(snapshot)
        lock.lock()
        if gen > persistedGeneration {
            persistedGeneration = gen
        }
        lock.unlock()
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode([String: SubscribedFolder].self, from: data) {
            entries = loaded
        }
    }

    private func writeToDisk(_ map: [String: SubscribedFolder]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(map) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
