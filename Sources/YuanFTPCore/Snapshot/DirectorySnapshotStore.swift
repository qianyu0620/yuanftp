import Foundation

public struct SnapshotEntry: Codable, Hashable, Sendable {
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modifiedTimestamp: TimeInterval?
    public var rawNameBytes: Data?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64,
        modifiedAt: Date?,
        rawNameBytes: Data? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedTimestamp = modifiedAt?.timeIntervalSince1970
        self.rawNameBytes = rawNameBytes
    }

    public var modifiedAt: Date? {
        modifiedTimestamp.map { Date(timeIntervalSince1970: $0) }
    }
}

public struct DirectorySnapshot: Codable, Sendable {
    public var directoryKey: String
    public var serverKey: String
    public var path: String
    public var lastVisitedAt: Date
    public var entries: [String: SnapshotEntry]

    public init(directoryKey: String, serverKey: String, path: String, lastVisitedAt: Date, entries: [String: SnapshotEntry]) {
        self.directoryKey = directoryKey
        self.serverKey = serverKey
        self.path = path
        self.lastVisitedAt = lastVisitedAt
        self.entries = entries
    }
}

public struct DirectoryDiffResult: Sendable {
    public var directoryKey: String
    public var path: String
    public var isFirstVisit: Bool
    public var baselineDate: Date?
    public var addedItems: [RemoteItem]
    public var modifiedItems: [RemoteItem]
    public var removedEntries: [SnapshotEntry]
    public var annotatedItems: [RemoteItem]

    public init(
        directoryKey: String,
        path: String,
        isFirstVisit: Bool,
        baselineDate: Date?,
        addedItems: [RemoteItem],
        modifiedItems: [RemoteItem],
        removedEntries: [SnapshotEntry],
        annotatedItems: [RemoteItem]
    ) {
        self.directoryKey = directoryKey
        self.path = path
        self.isFirstVisit = isFirstVisit
        self.baselineDate = baselineDate
        self.addedItems = addedItems
        self.modifiedItems = modifiedItems
        self.removedEntries = removedEntries
        self.annotatedItems = annotatedItems
    }

    public var hasChanges: Bool {
        !isFirstVisit && (!addedItems.isEmpty || !modifiedItems.isEmpty || !removedEntries.isEmpty)
    }

    public var totalChangeCount: Int {
        addedItems.count + modifiedItems.count + removedEntries.count
    }

    public var summaryText: String {
        if isFirstVisit {
            return L10n.t("diff.firstVisit")
        }
        guard hasChanges else {
            return L10n.t("diff.noChanges")
        }
        var parts: [String] = []
        if !addedItems.isEmpty { parts.append(L10n.tf("diff.partAdded", addedItems.count)) }
        if !modifiedItems.isEmpty { parts.append(L10n.tf("diff.partModified", modifiedItems.count)) }
        if !removedEntries.isEmpty { parts.append(L10n.tf("diff.partRemoved", removedEntries.count)) }
        let datePart: String
        if let d = baselineDate {
            let rel = RelativeDateTimeFormatter()
            rel.locale = AppSettings.shared.resolvedLocale
            rel.unitsStyle = .short
            datePart = L10n.tf("diff.sincePrefix", rel.localizedString(for: d, relativeTo: Date()))
        } else {
            datePart = L10n.t("diff.sincePlain")
        }
        return datePart + parts.joined(separator: " · ")
    }
}

public struct SubfolderUpdateSummary: Identifiable, Sendable {
    public var id: String { folderPath }
    public var folderName: String
    public var folderPath: String
    public var isFirstVisit: Bool
    public var baselineDate: Date?
    public var addedItems: [RemoteItem]
    public var modifiedItems: [RemoteItem]
    public var removedEntries: [SnapshotEntry]

    public var changeCount: Int { addedItems.count + modifiedItems.count + removedEntries.count }

    public init(
        folderName: String,
        folderPath: String,
        isFirstVisit: Bool,
        baselineDate: Date?,
        addedItems: [RemoteItem],
        modifiedItems: [RemoteItem],
        removedEntries: [SnapshotEntry]
    ) {
        self.folderName = folderName
        self.folderPath = folderPath
        self.isFirstVisit = isFirstVisit
        self.baselineDate = baselineDate
        self.addedItems = addedItems
        self.modifiedItems = modifiedItems
        self.removedEntries = removedEntries
    }
}

/// Manages directory snapshots with anti-flicker session baselines:
/// - On first open of path P in a connection session, pins the previous disk snapshot in `sessionBaselines[P]`.
/// - Immediately saves the new snapshot to disk so closing the app preserves the latest state for next launch.
/// - Refreshes/re-entries to P during the same session keep diffing against `sessionBaselines[P]`
///   until the user explicitly clicks 「已知晓」 (`acknowledge`) or disconnects (`resetSession`).
public final class DirectorySnapshotStore: @unchecked Sendable {
    public static let shared = DirectorySnapshotStore()
    private let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.yuanftp.snapshots.io", qos: .utility)
    private var snapshots: [String: DirectorySnapshot] = [:]
    /// Key -> baseline snapshot (nil wrapped in `.some(nil)` means first visit in this session).
    private var sessionBaselines: [String: DirectorySnapshot?] = [:]
    private var mutationGeneration: UInt64 = 0
    private var persistedGeneration: UInt64 = 0

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("snapshots.json")
        }
        load()
    }

    public static func makeKey(serverKey: String, path: String) -> String {
        let normalized = ListingParser.normalizeRemotePath(path)
        return "\(serverKey)|\(normalized)"
    }

    public func resetSession() {
        lock.lock()
        sessionBaselines.removeAll()
        lock.unlock()
    }

    public func resetSession(forServerKey serverKey: String) {
        lock.lock()
        let prefix = serverKey + "|"
        sessionBaselines = sessionBaselines.filter { !$0.key.hasPrefix(prefix) }
        lock.unlock()
    }

    public static func makeByteQualifiedEntryKey(name: String, rawNameBytes: Data) -> String {
        "\(name)\u{0000}\(rawNameBytes.base64EncodedString())"
    }

    private func purgeRemovedChildDirectorySubtreesLocked(
        serverKey: String,
        previousSnapshot: DirectorySnapshot?,
        currentItems: [RemoteItem]
    ) {
        guard let previousSnapshot else { return }
        let currentDirPaths = Set(currentItems.filter(\.isDirectory).map { ListingParser.normalizeRemotePath($0.path) })
        for oldEntry in previousSnapshot.entries.values where oldEntry.isDirectory {
            let oldNorm = ListingParser.normalizeRemotePath(oldEntry.path)
            guard !currentDirPaths.contains(oldNorm) else { continue }
            let childKey = Self.makeKey(serverKey: serverKey, path: oldNorm)
            let childPrefix = childKey + "/"
            for k in Array(snapshots.keys) where k == childKey || k.hasPrefix(childPrefix) {
                snapshots.removeValue(forKey: k)
            }
            for k in Array(sessionBaselines.keys) where k == childKey || k.hasPrefix(childPrefix) {
                sessionBaselines.removeValue(forKey: k)
            }
        }
    }

    public func acknowledge(serverKey: String, path: String, currentItems: [RemoteItem], persist: Bool = true) -> DirectoryDiffResult {
        let normalizedPath = ListingParser.normalizeRemotePath(path)
        let key = Self.makeKey(serverKey: serverKey, path: normalizedPath)
        let now = Date()
        let newSnapshot = makeSnapshot(key: key, serverKey: serverKey, path: normalizedPath, items: currentItems, visitedAt: now)

        lock.lock()
        let prev = snapshots[key] ?? (sessionBaselines[key] ?? nil)
        purgeRemovedChildDirectorySubtreesLocked(serverKey: serverKey, previousSnapshot: prev, currentItems: currentItems)
        snapshots[key] = newSnapshot
        sessionBaselines[key] = newSnapshot
        mutationGeneration &+= 1
        lock.unlock()
        if persist {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }

        return DirectoryDiffResult(
            directoryKey: key,
            path: normalizedPath,
            isFirstVisit: false,
            baselineDate: now,
            addedItems: [],
            modifiedItems: [],
            removedEntries: [],
            annotatedItems: currentItems.map { item in
                var copy = item
                copy.changeStatus = .none
                copy.previousSize = nil
                copy.previousModifiedAt = nil
                return copy
            }
        )
    }

    public func recordAndDiff(
        serverKey: String,
        path: String,
        items: [RemoteItem],
        now: Date = Date(),
        persist: Bool = true
    ) -> DirectoryDiffResult {
        let normalizedPath = ListingParser.normalizeRemotePath(path)
        let key = Self.makeKey(serverKey: serverKey, path: normalizedPath)
        let newSnapshot = makeSnapshot(key: key, serverKey: serverKey, path: normalizedPath, items: items, visitedAt: now)

        lock.lock()
        let baseline: DirectorySnapshot?
        if let pinned = sessionBaselines[key] {
            baseline = pinned
        } else {
            let diskPrevious = snapshots[key]
            sessionBaselines[key] = diskPrevious
            baseline = diskPrevious
        }
        // Persist latest state immediately so quitting the app remembers this visit.
        let previousSnapshot = snapshots[key]
        purgeRemovedChildDirectorySubtreesLocked(serverKey: serverKey, previousSnapshot: previousSnapshot, currentItems: items)
        snapshots[key] = newSnapshot
        mutationGeneration &+= 1
        lock.unlock()
        if persist {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }

        return computeDiff(key: key, path: normalizedPath, baseline: baseline, currentItems: items)
    }

    public func flush() {
        ioQueue.sync { self.persistLatestOnIOQueue() }
    }

    public func flushAsync() {
        ioQueue.async { [weak self] in
            self?.persistLatestOnIOQueue()
        }
    }

    /// Returns stored baseline date for a directory, if visited previously.
    public func lastVisitedDate(serverKey: String, path: String) -> Date? {
        let key = Self.makeKey(serverKey: serverKey, path: path)
        lock.lock()
        defer { lock.unlock() }
        return snapshots[key]?.lastVisitedAt
    }

    /// Returns true if a persisted snapshot baseline exists for the given directory.
    public func hasBaseline(serverKey: String, path: String) -> Bool {
        let key = Self.makeKey(serverKey: serverKey, path: path)
        lock.lock()
        defer { lock.unlock() }
        return snapshots[key] != nil
    }

    /// Compares a subscribed directory against its saved baseline **without** overwriting the
    /// persisted disk snapshot when a baseline already exists. Unacknowledged updates remain
    /// intact across restarts until the user opens the folder (`recordAndDiff`) or marks it seen (`acknowledge`).
    public func inspectSubscribedDiff(
        serverKey: String,
        path: String,
        items: [RemoteItem],
        parentWasNewlyAdded: Bool = false,
        now: Date = Date(),
        persistFirstBaseline: Bool = true
    ) -> DirectoryDiffResult {
        let normalizedPath = ListingParser.normalizeRemotePath(path)
        let key = Self.makeKey(serverKey: serverKey, path: normalizedPath)

        lock.lock()
        // Case 0: If this directory lives under a newly added parent folder, keep its empty baseline
        // pinned AND persisted so nested new files remain `.added` across restarts until acknowledged.
        if parentWasNewlyAdded {
            if let existingPinned = sessionBaselines[key], let validPinned = existingPinned {
                lock.unlock()
                return computeDiff(key: key, path: normalizedPath, baseline: validPinned, currentItems: items)
            }
            let emptyBaseline = DirectorySnapshot(
                directoryKey: key,
                serverKey: serverKey,
                path: normalizedPath,
                lastVisitedAt: now,
                entries: [:]
            )
            snapshots[key] = emptyBaseline
            sessionBaselines[key] = emptyBaseline
            mutationGeneration &+= 1
            lock.unlock()
            if persistFirstBaseline {
                ioQueue.sync { self.persistLatestOnIOQueue() }
            }
            return computeDiff(key: key, path: normalizedPath, baseline: emptyBaseline, currentItems: items)
        }

        let effectiveBaseline: DirectorySnapshot?
        if let outer = sessionBaselines[key], let validPinned = outer {
            effectiveBaseline = validPinned
        } else if let diskBaseline = snapshots[key] {
            effectiveBaseline = diskBaseline
            sessionBaselines[key] = diskBaseline
        } else {
            effectiveBaseline = nil
        }

        // Case 1: Existing baseline in session or on disk -> diff WITHOUT advancing disk snapshot.
        if let baseline = effectiveBaseline {
            lock.unlock()
            return computeDiff(key: key, path: normalizedPath, baseline: baseline, currentItems: items)
        }

        // Case 2: Truly first baseline for this subscribed folder -> save initial baseline to disk
        // and pin it as a concrete snapshot in-session so subsequent checks in the same session detect changes.
        let newSnapshot = makeSnapshot(key: key, serverKey: serverKey, path: normalizedPath, items: items, visitedAt: now)
        snapshots[key] = newSnapshot
        sessionBaselines[key] = newSnapshot
        mutationGeneration &+= 1
        lock.unlock()
        if persistFirstBaseline {
            ioQueue.sync { self.persistLatestOnIOQueue() }
        }
        return computeDiff(key: key, path: normalizedPath, baseline: nil, currentItems: items)
    }

    private func makeSnapshot(
        key: String,
        serverKey: String,
        path: String,
        items: [RemoteItem],
        visitedAt: Date
    ) -> DirectorySnapshot {
        var nameCounts: [String: Int] = [:]
        for item in items {
            nameCounts[item.name, default: 0] += 1
        }
        var map: [String: SnapshotEntry] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            let entryKey: String
            if nameCounts[item.name, default: 0] > 1 {
                let baseKey = Self.makeByteQualifiedEntryKey(name: item.name, rawNameBytes: item.rawNameBytes)
                if map[baseKey] == nil {
                    entryKey = baseKey
                } else {
                    var suffix = 2
                    var candidate = "\(baseKey)#\(suffix)"
                    while map[candidate] != nil {
                        suffix += 1
                        candidate = "\(baseKey)#\(suffix)"
                    }
                    entryKey = candidate
                }
            } else {
                entryKey = item.name
            }
            map[entryKey] = SnapshotEntry(
                name: item.name,
                path: item.path,
                isDirectory: item.isDirectory,
                size: item.size,
                modifiedAt: item.modifiedAt,
                rawNameBytes: item.rawNameBytes
            )
        }
        return DirectorySnapshot(
            directoryKey: key,
            serverKey: serverKey,
            path: path,
            lastVisitedAt: visitedAt,
            entries: map
        )
    }

    private func computeDiff(
        key: String,
        path: String,
        baseline: DirectorySnapshot?,
        currentItems: [RemoteItem]
    ) -> DirectoryDiffResult {
        guard let baseline else {
            let clean = currentItems.map { item -> RemoteItem in
                var copy = item
                copy.changeStatus = .none
                return copy
            }
            return DirectoryDiffResult(
                directoryKey: key,
                path: path,
                isFirstVisit: true,
                baselineDate: nil,
                addedItems: [],
                modifiedItems: [],
                removedEntries: [],
                annotatedItems: clean
            )
        }

        var currentNameCounts: [String: Int] = [:]
        var indicesByName: [String: [Int]] = [:]
        for (idx, item) in currentItems.enumerated() {
            currentNameCounts[item.name, default: 0] += 1
            indicesByName[item.name, default: []].append(idx)
        }

        // For legacy single-entry baselines when multiple files now share the same decoded display name,
        // bind that single legacy baseline entry to the best-matching candidate so siblings don't collide.
        var reservedLegacyIndexByName: [String: Int] = [:]
        for (name, indices) in indicesByName where indices.count > 1 {
            guard let legacyOld = baseline.entries[name] else { continue }
            if let oldRaw = legacyOld.rawNameBytes,
               let rawIdx = indices.first(where: { currentItems[$0].rawNameBytes == oldRaw }) {
                reservedLegacyIndexByName[name] = rawIdx
                continue
            }
            let sameType = indices.filter { currentItems[$0].isDirectory == legacyOld.isDirectory }
            let pool = sameType.isEmpty ? indices : sameType
            let unmodified = pool.filter { !isItemModified(old: legacyOld, new: currentItems[$0]) }
            let bestPool = unmodified.isEmpty ? pool : unmodified
            if let best = bestPool.min(by: { lhs, rhs in
                let lt = abs((currentItems[lhs].modifiedAt?.timeIntervalSince1970 ?? 0) - (legacyOld.modifiedTimestamp ?? 0))
                let rt = abs((currentItems[rhs].modifiedAt?.timeIntervalSince1970 ?? 0) - (legacyOld.modifiedTimestamp ?? 0))
                return lt < rt
            }) {
                reservedLegacyIndexByName[name] = best
            }
        }

        var added: [RemoteItem] = []
        var modified: [RemoteItem] = []
        var annotated: [RemoteItem] = []
        var matchedBaselineKeys = Set<String>()

        for (idx, item) in currentItems.enumerated() {
            var copy = item
            let byteKey = Self.makeByteQualifiedEntryKey(name: item.name, rawNameBytes: item.rawNameBytes)
            let matched: (String, SnapshotEntry)?
            if let old = baseline.entries[byteKey], !matchedBaselineKeys.contains(byteKey) {
                matched = (byteKey, old)
            } else if currentNameCounts[item.name] == 1,
                      let old = baseline.entries[item.name],
                      !matchedBaselineKeys.contains(item.name) {
                matched = (item.name, old)
            } else if reservedLegacyIndexByName[item.name] == idx,
                      let old = baseline.entries[item.name],
                      !matchedBaselineKeys.contains(item.name) {
                matched = (item.name, old)
            } else if let found = baseline.entries.first(where: { (bKey, bEntry) in
                !matchedBaselineKeys.contains(bKey) &&
                bEntry.name == item.name &&
                bEntry.rawNameBytes == item.rawNameBytes
            }) {
                matched = (found.key, found.value)
            } else {
                matched = nil
            }

            if let (bKey, old) = matched {
                matchedBaselineKeys.insert(bKey)
                if !item.isDirectory && isItemModified(old: old, new: item) {
                    copy.changeStatus = .modified
                    copy.previousSize = old.size
                    copy.previousModifiedAt = old.modifiedAt
                    modified.append(copy)
                } else {
                    copy.changeStatus = .none
                }
            } else {
                copy.changeStatus = .added
                added.append(copy)
            }
            annotated.append(copy)
        }

        let removed = baseline.entries
            .filter { !matchedBaselineKeys.contains($0.key) }
            .map(\.value)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return DirectoryDiffResult(
            directoryKey: key,
            path: path,
            isFirstVisit: false,
            baselineDate: baseline.lastVisitedAt,
            addedItems: added,
            modifiedItems: modified,
            removedEntries: removed,
            annotatedItems: annotated
        )
    }

    private func isItemModified(old: SnapshotEntry, new: RemoteItem) -> Bool {
        if old.size != new.size { return true }
        if let oldTime = old.modifiedTimestamp, let newDate = new.modifiedAt {
            // Tolerance of 2 minutes avoids false positives from rounding differences in Unix ls -l vs MDTM.
            if abs(newDate.timeIntervalSince1970 - oldTime) > 120 {
                return true
            }
        }
        return false
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode([String: DirectorySnapshot].self, from: data) {
            snapshots = loaded
        }
    }

    private func persistLatestOnIOQueue() {
        lock.lock()
        guard mutationGeneration > persistedGeneration else {
            lock.unlock()
            return
        }
        let copy = snapshots
        let gen = mutationGeneration
        lock.unlock()
        writeSnapshotsToDisk(copy)
        lock.lock()
        if gen > persistedGeneration {
            persistedGeneration = gen
        }
        lock.unlock()
    }

    private func writeSnapshotsToDisk(_ snapshotMap: [String: DirectorySnapshot]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshotMap) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
