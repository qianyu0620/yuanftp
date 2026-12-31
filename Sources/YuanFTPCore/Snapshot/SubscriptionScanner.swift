import Foundation

public struct SubscriptionScanProgress: Sendable {
    public let currentSubscriptionIndex: Int // 1-based
    public let totalSubscriptions: Int
    public let currentSubscriptionPath: String
    public let currentSubscriptionName: String
    public let currentDirectoryPath: String
    public let scannedDirectoriesInCurrent: Int
    public let totalScannedDirectories: Int

    public init(
        currentSubscriptionIndex: Int,
        totalSubscriptions: Int,
        currentSubscriptionPath: String,
        currentSubscriptionName: String,
        currentDirectoryPath: String,
        scannedDirectoriesInCurrent: Int,
        totalScannedDirectories: Int
    ) {
        self.currentSubscriptionIndex = currentSubscriptionIndex
        self.totalSubscriptions = totalSubscriptions
        self.currentSubscriptionPath = currentSubscriptionPath
        self.currentSubscriptionName = currentSubscriptionName
        self.currentDirectoryPath = currentDirectoryPath
        self.scannedDirectoriesInCurrent = scannedDirectoriesInCurrent
        self.totalScannedDirectories = totalScannedDirectories
    }
}

public struct SubscriptionServerScanOutcome: Sendable {
    public let results: [SubscribedFolderCheckResult]
    public let changeCountByFolder: [String: Int]
    public let usedDedicatedWorkers: Bool
    public let usesSharedSingleChannel: Bool
    public let hitSingleSlotLimit: Bool

    public init(
        results: [SubscribedFolderCheckResult],
        changeCountByFolder: [String: Int],
        usedDedicatedWorkers: Bool,
        usesSharedSingleChannel: Bool,
        hitSingleSlotLimit: Bool
    ) {
        self.results = results
        self.changeCountByFolder = changeCountByFolder
        self.usedDedicatedWorkers = usedDedicatedWorkers
        self.usesSharedSingleChannel = usesSharedSingleChannel
        self.hitSingleSlotLimit = hitSingleSlotLimit
    }
}

/// Unified, 1-slot-safe, cycle-safe recursive subscription scanner used by both live connected panes
/// and background launch / cross-server checks. Scans subscriptions strictly one by one and retries
/// any failed child paths serially down to a single connection so no folder is falsely reported clean.
public enum SubscriptionScanner {
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if FTPClientEngine.isConnectionDroppedError(error) { return true }
        guard let yErr = error as? YuanFTPError else { return false }
        switch yErr {
        case .authenticationFailed, .timeout, .connectionFailed, .tlsError:
            return true
        default:
            return false
        }
    }

    private static func classifyRootFailureMessage(
        error: Error?,
        folderMissingMessage: String,
        connectionLimitMessage: String
    ) -> String {
        guard let error else { return folderMissingMessage }
        if isConnectionFailure(error) {
            return connectionLimitMessage
        }
        if case YuanFTPError.protocolError(let code, _) = error, let code {
            if code == 421 || code == 425 || code == 451 || (400...499).contains(code) {
                return connectionLimitMessage
            }
            if (500...599).contains(code) {
                return folderMissingMessage
            }
        }
        return folderMissingMessage
    }

    private static func shouldAbort(_ isCancelled: (@Sendable () async -> Bool)?) async -> Bool {
        if Task.isCancelled { return true }
        if let isCancelled { return await isCancelled() }
        return false
    }

    private static func isValidChildDirectory(_ item: RemoteItem) -> Bool {
        guard item.isDirectory && !item.isSymlink else { return false }
        let n = item.name
        return !n.isEmpty && n != "." && n != ".." && n != ".git"
    }

    private static func minimalCoveringRoots(_ paths: [String]) -> [String] {
        let sorted = Array(Set(paths.map { ListingParser.normalizeRemotePath($0) }))
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count < rhs.count }
                return lhs < rhs
            }
        var roots: [String] = []
        for p in sorted {
            let covered = roots.contains { r in
                r == "/" || p == r || p.hasPrefix(r + "/")
            }
            if !covered {
                roots.append(p)
            }
        }
        return roots
    }

    private static func rollUpChangeCount(_ amount: Int, from dirPath: String, into map: inout [String: Int]) {
        guard amount > 0 else { return }
        var cursor = ListingParser.normalizeRemotePath(dirPath)
        while true {
            map[cursor, default: 0] += amount
            if cursor == "/" { break }
            let parent = ListingParser.parentRemotePath(of: cursor)
            if parent == cursor { break }
            cursor = parent
        }
    }

    /// Evaluates diffs strictly top-down (parent before child) so newly created directories
    /// propagate `parentWasNewlyAdded` reliably to all descendants regardless of parallel fetch order.
    /// Tracks completeness across **all** depths so any failed/truncated child marks the result incomplete.
    private static func evaluateSubscriptionResult(
        sub: SubscribedFolder,
        serverKey: String,
        listingsByPath: [String: [RemoteItem]],
        failedPaths: Set<String>,
        errorByPath: [String: String],
        maxDepth: Int,
        maxDirs: Int,
        baselineOnly: Bool,
        folderMissingMessage: String,
        snapshotStore: DirectorySnapshotStore,
        subscriptionStore: FolderSubscriptionStore,
        countedDirPaths: inout Set<String>,
        changeCountByFolder: inout [String: Int]
    ) -> (result: SubscribedFolderCheckResult, subChangeMap: [String: Int]) {
        let normRoot = ListingParser.normalizeRemotePath(sub.path)
        var queue: [(path: String, name: String, depth: Int, parentWasNew: Bool)] = [
            (normRoot, sub.folderName, 0, false)
        ]
        var visited = Set<String>()
        var newlyAddedDirPaths = Set<String>()
        var subpathDiffs: [SubfolderUpdateSummary] = []
        var rawSnapshots: [String: [RemoteItem]] = [:]
        var rootFirstBaseline = false
        var rootError: String?
        var subFailedPaths: [String] = []
        var isTruncated = false
        var scanned = 0
        var fileCount = 0
        var subChangeMap: [String: Int] = [:]

        while let next = queue.first {
            if scanned >= maxDirs {
                isTruncated = true
                break
            }
            queue.removeFirst()
            guard visited.insert(next.path).inserted else { continue }
            guard let items = listingsByPath[next.path] else {
                subFailedPaths.append(next.path)
                if next.depth == 0 && (failedPaths.contains(next.path) || errorByPath[next.path] != nil) {
                    rootError = errorByPath[next.path] ?? folderMissingMessage
                }
                continue
            }
            scanned += 1
            fileCount += items.reduce(0) { $0 + ($1.isDirectory ? 0 : 1) }
            rawSnapshots[next.path] = items

            let isUnderNewParent = next.parentWasNew || newlyAddedDirPaths.contains(next.path)
            let diff = snapshotStore.inspectSubscribedDiff(
                serverKey: serverKey,
                path: next.path,
                items: items,
                parentWasNewlyAdded: baselineOnly ? false : isUnderNewParent,
                persistFirstBaseline: false
            )

            if next.depth == 0 && diff.isFirstVisit {
                rootFirstBaseline = true
            }
            if !baselineOnly {
                if !diff.isFirstVisit {
                    for addedItem in diff.addedItems where isValidChildDirectory(addedItem) {
                        newlyAddedDirPaths.insert(ListingParser.normalizeRemotePath(addedItem.path))
                    }
                }
                if diff.hasChanges {
                    subpathDiffs.append(SubfolderUpdateSummary(
                        folderName: next.name,
                        folderPath: next.path,
                        isFirstVisit: false,
                        baselineDate: diff.baselineDate,
                        addedItems: diff.addedItems,
                        modifiedItems: diff.modifiedItems,
                        removedEntries: diff.removedEntries
                    ))
                    if countedDirPaths.insert(next.path).inserted {
                        rollUpChangeCount(diff.totalChangeCount, from: next.path, into: &changeCountByFolder)
                    }
                    rollUpChangeCount(diff.totalChangeCount, from: next.path, into: &subChangeMap)
                }
            }

            let validChildren = items.filter(isValidChildDirectory)
            if next.depth < maxDepth {
                for child in validChildren {
                    let childNorm = ListingParser.normalizeRemotePath(child.path)
                    if !visited.contains(childNorm) {
                        let childIsNew = !baselineOnly && (isUnderNewParent || newlyAddedDirPaths.contains(childNorm))
                        queue.append((childNorm, child.name, next.depth + 1, childIsNew))
                    }
                }
            } else if !validChildren.isEmpty {
                isTruncated = true
            }
        }

        if rootError == nil && scanned == 0 && (failedPaths.contains(normRoot) || errorByPath[normRoot] != nil) {
            rootError = errorByPath[normRoot] ?? folderMissingMessage
        }

        let checkedAt = Date()
        let totalChanges = baselineOnly ? 0 : subpathDiffs.reduce(0) { $0 + $1.changeCount }
        let isComplete = (rootError == nil && subFailedPaths.isEmpty && !isTruncated && scanned > 0)
        subscriptionStore.updateCheckMetadata(
            serverKey: serverKey,
            path: normRoot,
            checkedAt: checkedAt,
            changeCount: totalChanges,
            scannedDirectoryCount: scanned,
            scannedFileCount: fileCount,
            isComplete: isComplete,
            persist: false
        )
        var updatedSub = sub
        updatedSub.lastCheckedAt = checkedAt
        updatedSub.lastChangeCount = totalChanges
        updatedSub.lastScannedDirectoryCount = scanned
        updatedSub.lastScannedFileCount = fileCount
        updatedSub.lastCheckWasComplete = isComplete

        let result = SubscribedFolderCheckResult(
            subscription: updatedSub,
            checkedAt: checkedAt,
            isFirstBaseline: rootFirstBaseline,
            errorMessage: rootError,
            subpathDiffs: subpathDiffs.sorted { $0.folderPath.localizedStandardCompare($1.folderPath) == .orderedAscending },
            rawScannedSnapshots: rawSnapshots,
            scannedDirectoryCount: scanned,
            scannedFileCount: fileCount,
            failedPaths: subFailedPaths.sorted(),
            isTruncated: isTruncated
        )
        return (result, subChangeMap)
    }

    // MARK: - Public Entry Point

    public static func scanServer(
        profile: ConnectionProfile,
        workerProfile: ConnectionProfile,
        secret: String,
        subscriptions: [SubscribedFolder],
        existingClient: (any RemoteClient)? = nil,
        canUseMainClient: Bool = false,
        canUseMainClientNow: (@Sendable () async -> Bool)? = nil,
        waitUntilMainIdle: (@Sendable () async -> Bool)? = nil,
        restorePathAfterSharedScan: String? = nil,
        encodingOverride: RemoteEncodingOption,
        timeoutSeconds: Int,
        maxWorkers: Int = 4,
        maxDepth: Int = 64,
        maxDirsPerSubscription: Int = 10_000,
        forceSingleConnection: Bool = false,
        preferSingleConnectionSequential: Bool = false,
        baselineOnly: Bool = false,
        folderMissingMessage: String = "无法访问该目录或文件夹已被移除",
        connectionLimitMessage: String = "连接受限（服务器限制并发连接数），请稍后重试",
        snapshotStore: DirectorySnapshotStore,
        subscriptionStore: FolderSubscriptionStore,
        remoteIndexStore: RemoteSearchIndexStore,
        onDirectoryListed: (@Sendable (String, [RemoteItem]) -> Void)? = nil,
        onProgress: (@Sendable (SubscriptionScanProgress) -> Void)? = nil,
        onSubscriptionCompleted: (@Sendable (SubscribedFolderCheckResult, [String: Int]) -> Void)? = nil,
        onWorkersChanged: (@Sendable ([any RemoteClient]) async -> Void)? = nil,
        isCancelled: (@Sendable () async -> Bool)? = nil,
        seedListings: [String: [RemoteItem]] = [:]
    ) async -> SubscriptionServerScanOutcome {
        guard !subscriptions.isEmpty, profile.protocolType.supportsDirectoryListing else {
            return SubscriptionServerScanOutcome(
                results: [],
                changeCountByFolder: [:],
                usedDedicatedWorkers: false,
                usesSharedSingleChannel: false,
                hitSingleSlotLimit: false
            )
        }

        let serverKey = profile.snapshotServerKey
        let effectiveMaxDepth = max(0, maxDepth)
        let effectiveMaxDirs = max(1, maxDirsPerSubscription)
        let clampedWorkers = (forceSingleConnection || preferSingleConnectionSequential) ? 1 : max(1, min(4, maxWorkers))

        defer {
            snapshotStore.flushAsync()
            subscriptionStore.flushAsync()
            remoteIndexStore.flushAsync(serverKey: serverKey)
        }

        if profile.protocolType == .s3 {
            return await scanS3Server(
                serverKey: serverKey,
                workerProfile: workerProfile,
                secret: secret,
                subscriptions: subscriptions,
                existingClient: existingClient,
                timeoutSeconds: timeoutSeconds,
                maxDepth: effectiveMaxDepth,
                maxDirsPerSubscription: effectiveMaxDirs,
                baselineOnly: baselineOnly,
                folderMissingMessage: folderMissingMessage,
                connectionLimitMessage: connectionLimitMessage,
                snapshotStore: snapshotStore,
                subscriptionStore: subscriptionStore,
                remoteIndexStore: remoteIndexStore,
                onDirectoryListed: onDirectoryListed,
                onProgress: onProgress,
                onSubscriptionCompleted: onSubscriptionCompleted,
                isCancelled: isCancelled
            )
        }

        return await scanTreeServer(
            serverKey: serverKey,
            workerProfile: workerProfile,
            secret: secret,
            subscriptions: subscriptions,
            existingClient: existingClient,
            canUseMainClient: canUseMainClient,
            canUseMainClientNow: canUseMainClientNow,
            waitUntilMainIdle: waitUntilMainIdle,
            restorePathAfterSharedScan: restorePathAfterSharedScan,
            encodingOverride: encodingOverride,
            timeoutSeconds: timeoutSeconds,
            maxWorkers: clampedWorkers,
            forceSingleConnection: forceSingleConnection,
            preferSingleConnectionSequential: preferSingleConnectionSequential,
            maxDepth: effectiveMaxDepth,
            maxDirsPerSubscription: effectiveMaxDirs,
            baselineOnly: baselineOnly,
            folderMissingMessage: folderMissingMessage,
            connectionLimitMessage: connectionLimitMessage,
            snapshotStore: snapshotStore,
            subscriptionStore: subscriptionStore,
            remoteIndexStore: remoteIndexStore,
            onDirectoryListed: onDirectoryListed,
            onProgress: onProgress,
            onSubscriptionCompleted: onSubscriptionCompleted,
            onWorkersChanged: onWorkersChanged,
            isCancelled: isCancelled,
            seedListings: seedListings
        )
    }

    // MARK: - S3 Bulk Sweep Path

    private static func scanS3Server(
        serverKey: String,
        workerProfile: ConnectionProfile,
        secret: String,
        subscriptions: [SubscribedFolder],
        existingClient: (any RemoteClient)?,
        timeoutSeconds: Int,
        maxDepth: Int,
        maxDirsPerSubscription: Int,
        baselineOnly: Bool,
        folderMissingMessage: String,
        connectionLimitMessage: String,
        snapshotStore: DirectorySnapshotStore,
        subscriptionStore: FolderSubscriptionStore,
        remoteIndexStore: RemoteSearchIndexStore,
        onDirectoryListed: (@Sendable (String, [RemoteItem]) -> Void)?,
        onProgress: (@Sendable (SubscriptionScanProgress) -> Void)?,
        onSubscriptionCompleted: (@Sendable (SubscribedFolderCheckResult, [String: Int]) -> Void)?,
        isCancelled: (@Sendable () async -> Bool)?
    ) async -> SubscriptionServerScanOutcome {
        let s3Client: S3ClientEngine
        let ownsClient: Bool
        if let existingS3 = existingClient as? S3ClientEngine {
            s3Client = existingS3
            ownsClient = false
        } else {
            let temp = S3ClientEngine(profile: workerProfile, timeoutSeconds: timeoutSeconds)
            do {
                _ = try await temp.connect(secret: secret) { _, _ in }
            } catch {
                await temp.disconnect()
                let errMsg = classifyRootFailureMessage(
                    error: error,
                    folderMissingMessage: folderMissingMessage,
                    connectionLimitMessage: connectionLimitMessage
                )
                let now = Date()
                let failed = subscriptions.map { sub -> SubscribedFolderCheckResult in
                    var updated = sub
                    updated.lastCheckedAt = now
                    updated.lastCheckWasComplete = false
                    subscriptionStore.updateCheckMetadata(
                        serverKey: serverKey,
                        path: sub.path,
                        checkedAt: now,
                        changeCount: 0,
                        scannedDirectoryCount: 0,
                        scannedFileCount: 0,
                        isComplete: false,
                        persist: false
                    )
                    return SubscribedFolderCheckResult(
                        subscription: updated,
                        checkedAt: now,
                        isFirstBaseline: false,
                        errorMessage: errMsg,
                        scannedDirectoryCount: 0,
                        scannedFileCount: 0,
                        failedPaths: [ListingParser.normalizeRemotePath(sub.path)]
                    )
                }
                return SubscriptionServerScanOutcome(
                    results: failed,
                    changeCountByFolder: [:],
                    usedDedicatedWorkers: false,
                    usesSharedSingleChannel: false,
                    hitSingleSlotLimit: false
                )
            }
            s3Client = temp
            ownsClient = true
        }
        defer {
            if ownsClient {
                Task { await s3Client.disconnect() }
            }
        }

        let collector = S3ListingCollector()
        var failedPrefixes = Set<String>()
        var truncatedPrefixes = Set<String>()
        var errorByPrefix: [String: String] = [:]
        let roots = minimalCoveringRoots(subscriptions.map(\.path))

        for (rIdx, rootPrefix) in roots.enumerated() {
            if await shouldAbort(isCancelled) { break }
            onProgress?(SubscriptionScanProgress(
                currentSubscriptionIndex: min(rIdx + 1, subscriptions.count),
                totalSubscriptions: subscriptions.count,
                currentSubscriptionPath: rootPrefix,
                currentSubscriptionName: rootPrefix == "/" ? "/" : (rootPrefix as NSString).lastPathComponent,
                currentDirectoryPath: rootPrefix,
                scannedDirectoriesInCurrent: 0,
                totalScannedDirectories: 0
            ))
            do {
                let wasTruncated = try await s3Client.crawlAllForIndex(startPrefix: rootPrefix, maxPages: 200) { grouped in
                    collector.merge(grouped)
                }
                if wasTruncated {
                    truncatedPrefixes.insert(rootPrefix)
                }
            } catch {
                if await shouldAbort(isCancelled) { break }
                failedPrefixes.insert(rootPrefix)
                errorByPrefix[rootPrefix] = classifyRootFailureMessage(
                    error: error,
                    folderMissingMessage: folderMissingMessage,
                    connectionLimitMessage: connectionLimitMessage
                )
            }
        }

        let allGrouped = collector.snapshot()
        if await shouldAbort(isCancelled) {
            return SubscriptionServerScanOutcome(
                results: [],
                changeCountByFolder: [:],
                usedDedicatedWorkers: false,
                usesSharedSingleChannel: false,
                hitSingleSlotLimit: false
            )
        }

        for (dirPath, items) in allGrouped {
            remoteIndexStore.updateDirectory(serverKey: serverKey, dirPath: dirPath, items: items, persist: false)
            onDirectoryListed?(dirPath, items)
        }

        var listingsByPath = allGrouped
        var failedPaths = Set<String>()
        var errorByPath: [String: String] = [:]
        for sub in subscriptions {
            let normRoot = ListingParser.normalizeRemotePath(sub.path)
            if listingsByPath[normRoot] == nil {
                if let matchedPfx = failedPrefixes.first(where: { pfx in
                    pfx == "/" || normRoot == pfx || normRoot.hasPrefix(pfx + "/")
                }) {
                    failedPaths.insert(normRoot)
                    errorByPath[normRoot] = errorByPrefix[matchedPfx] ?? folderMissingMessage
                } else {
                    listingsByPath[normRoot] = []
                }
            }
        }

        var results: [SubscribedFolderCheckResult] = []
        var changeCountByFolder: [String: Int] = [:]
        var countedDirPaths = Set<String>()
        var runningDirs = 0
        for (idx, sub) in subscriptions.enumerated() {
            if await shouldAbort(isCancelled) { break }
            let evaluated = evaluateSubscriptionResult(
                sub: sub,
                serverKey: serverKey,
                listingsByPath: listingsByPath,
                failedPaths: failedPaths,
                errorByPath: errorByPath,
                maxDepth: maxDepth,
                maxDirs: maxDirsPerSubscription,
                baselineOnly: baselineOnly,
                folderMissingMessage: folderMissingMessage,
                snapshotStore: snapshotStore,
                subscriptionStore: subscriptionStore,
                countedDirPaths: &countedDirPaths,
                changeCountByFolder: &changeCountByFolder
            )
            var adjustedResult = evaluated.result
            let normSubPath = ListingParser.normalizeRemotePath(sub.path)
            if truncatedPrefixes.contains(where: { $0 == "/" || normSubPath == $0 || normSubPath.hasPrefix($0 + "/") }) {
                adjustedResult.isTruncated = true
                adjustedResult.subpathDiffs = adjustedResult.subpathDiffs.compactMap { diff in
                    if diff.addedItems.isEmpty && diff.modifiedItems.isEmpty { return nil }
                    return SubfolderUpdateSummary(
                        folderName: diff.folderName,
                        folderPath: diff.folderPath,
                        isFirstVisit: diff.isFirstVisit,
                        baselineDate: diff.baselineDate,
                        addedItems: diff.addedItems,
                        modifiedItems: diff.modifiedItems,
                        removedEntries: []
                    )
                }
            }
            runningDirs += adjustedResult.scannedDirectoryCount
            onProgress?(SubscriptionScanProgress(
                currentSubscriptionIndex: idx + 1,
                totalSubscriptions: subscriptions.count,
                currentSubscriptionPath: sub.path,
                currentSubscriptionName: sub.folderName,
                currentDirectoryPath: sub.path,
                scannedDirectoriesInCurrent: adjustedResult.scannedDirectoryCount,
                totalScannedDirectories: runningDirs
            ))
            onSubscriptionCompleted?(adjustedResult, evaluated.subChangeMap)
            results.append(adjustedResult)
        }

        return SubscriptionServerScanOutcome(
            results: results,
            changeCountByFolder: changeCountByFolder,
            usedDedicatedWorkers: false,
            usesSharedSingleChannel: false,
            hitSingleSlotLimit: false
        )
    }

    private final class S3ListingCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var grouped: [String: [RemoteItem]] = [:]
        private var seenByDir: [String: Set<String>] = [:]

        func merge(_ page: [String: [RemoteItem]]) {
            lock.lock()
            defer { lock.unlock() }
            for (rawDir, items) in page {
                let dir = ListingParser.normalizeRemotePath(rawDir)
                var seen = seenByDir[dir] ?? Set<String>()
                var list = grouped[dir] ?? []
                for item in items {
                    if seen.insert(item.id).inserted {
                        list.append(item)
                    }
                }
                seenByDir[dir] = seen
                grouped[dir] = list
            }
        }

        func snapshot() -> [String: [RemoteItem]] {
            lock.lock()
            defer { lock.unlock() }
            return grouped
        }
    }

    // MARK: - Sequential 1-Connection / Parallel Work-Stealing BFS + Serial Recovery (FTP / FTPS / SFTP)

    private struct WorkItem: Sendable {
        let path: String
        let depth: Int
        let attempts: Int
    }

    private enum PopResult: Sendable {
        case item(WorkItem)
        case done
    }

    private actor SubCrawlCoordinator {
        private var listingCache: [String: [RemoteItem]] = [:]
        private var failedPaths = Set<String>()
        private var lastErrorByPath: [String: String] = [:]
        private var failedWorkForSub: [String: WorkItem] = [:]
        private var queue: [WorkItem] = []
        private var queuedOrVisited = Set<String>()
        private var scannedCount = 0
        private var activeWorkers = 0
        private var maxDirs = 10_000
        private var maxDepth = 64
        private var waiters: [CheckedContinuation<PopResult, Never>] = []
        private var aborted = false

        func beginSubscription(rootPath: String, maxDepth: Int, maxDirs: Int) {
            self.maxDepth = maxDepth
            self.maxDirs = maxDirs
            self.queue = [WorkItem(path: rootPath, depth: 0, attempts: 0)]
            self.queuedOrVisited = [rootPath]
            self.failedWorkForSub.removeAll()
            self.scannedCount = 0
            self.activeWorkers = 0
            self.aborted = false
            self.waiters.removeAll()
        }

        func seedCachedListing(path: String, items: [RemoteItem]) {
            listingCache[path] = items
            failedPaths.remove(path)
            lastErrorByPath.removeValue(forKey: path)
            failedWorkForSub.removeValue(forKey: path)
        }

        func cachedListing(for path: String) -> [RemoteItem]? {
            listingCache[path]
        }

        func currentScannedCount() -> Int {
            scannedCount
        }

        func failedWorkForCurrent() -> [WorkItem] {
            Array(failedWorkForSub.values).sorted { $0.path < $1.path }
        }

        func allListings() -> [String: [RemoteItem]] {
            listingCache
        }

        func allFailedPaths() -> Set<String> {
            failedPaths
        }

        func allErrorsByPath() -> [String: String] {
            lastErrorByPath
        }

        func nextWork() async -> PopResult {
            while true {
                if aborted || scannedCount >= maxDirs {
                    let pending = waiters
                    waiters.removeAll()
                    for w in pending { w.resume(returning: .done) }
                    return .done
                }
                if !queue.isEmpty {
                    let item = queue.removeFirst()
                    activeWorkers += 1
                    return .item(item)
                }
                if activeWorkers == 0 {
                    let pending = waiters
                    waiters.removeAll()
                    for w in pending { w.resume(returning: .done) }
                    return .done
                }
                let res = await withCheckedContinuation { (cont: CheckedContinuation<PopResult, Never>) in
                    waiters.append(cont)
                }
                return res
            }
        }

        func finishSuccess(path: String, items: [RemoteItem], depth: Int, isFromCache: Bool) -> Int {
            activeWorkers = max(0, activeWorkers - 1)
            if !isFromCache {
                listingCache[path] = items
                failedPaths.remove(path)
                lastErrorByPath.removeValue(forKey: path)
                failedWorkForSub.removeValue(forKey: path)
            }
            scannedCount += 1
            if scannedCount < maxDirs && depth < maxDepth {
                for child in items where isValidChildDirectory(child) {
                    let childNorm = ListingParser.normalizeRemotePath(child.path)
                    if queuedOrVisited.insert(childNorm).inserted {
                        queue.append(WorkItem(path: childNorm, depth: depth + 1, attempts: 0))
                    }
                }
            }
            wakeWaiters()
            return scannedCount
        }

        func requeue(_ item: WorkItem) {
            activeWorkers = max(0, activeWorkers - 1)
            if !aborted && scannedCount < maxDirs {
                queue.insert(item, at: 0)
            }
            wakeWaiters()
        }

        func finishFailure(_ work: WorkItem, reason: String) {
            activeWorkers = max(0, activeWorkers - 1)
            failedPaths.insert(work.path)
            lastErrorByPath[work.path] = reason
            failedWorkForSub[work.path] = work
            wakeWaiters()
        }

        func recordError(path: String, reason: String) {
            failedPaths.insert(path)
            lastErrorByPath[path] = reason
        }

        func abort() {
            aborted = true
            let pending = waiters
            waiters.removeAll()
            for w in pending { w.resume(returning: .done) }
        }

        private func wakeWaiters() {
            if aborted || scannedCount >= maxDirs || (queue.isEmpty && activeWorkers == 0) {
                let pending = waiters
                waiters.removeAll()
                for w in pending { w.resume(returning: .done) }
                return
            }
            while !queue.isEmpty && !waiters.isEmpty {
                let next = queue.removeFirst()
                let waiter = waiters.removeFirst()
                activeWorkers += 1
                waiter.resume(returning: .item(next))
            }
        }
    }

    private actor LiveWorkerTracker {
        private var clients: [Int: any RemoteClient] = [:]
        private var onChanged: (@Sendable ([any RemoteClient]) async -> Void)?

        init(initial: [any RemoteClient], onChanged: (@Sendable ([any RemoteClient]) async -> Void)?) {
            self.onChanged = onChanged
            for (idx, c) in initial.enumerated() {
                clients[idx] = c
            }
        }

        func set(slot: Int, client: any RemoteClient) async {
            clients[slot] = client
            if let onChanged {
                await onChanged(Array(clients.values))
            }
        }

        func remove(slot: Int) async -> (any RemoteClient)? {
            let removed = clients.removeValue(forKey: slot)
            if let onChanged {
                await onChanged(Array(clients.values))
            }
            return removed
        }

        func count() -> Int {
            clients.count
        }

        func snapshot() -> [any RemoteClient] {
            clients.sorted(by: { $0.key < $1.key }).map(\.value)
        }

        func snapshotAll() -> [any RemoteClient] {
            Array(clients.values)
        }

        func clearAndNotify() async {
            clients.removeAll()
            if let onChanged {
                await onChanged([])
            }
        }

        func drainAll() async -> [any RemoteClient] {
            let all = Array(clients.values)
            clients.removeAll()
            if let onChanged {
                await onChanged([])
            }
            return all
        }
    }

    private static func scanTreeServer(
        serverKey: String,
        workerProfile: ConnectionProfile,
        secret: String,
        subscriptions: [SubscribedFolder],
        existingClient: (any RemoteClient)?,
        canUseMainClient: Bool,
        canUseMainClientNow: (@Sendable () async -> Bool)?,
        waitUntilMainIdle: (@Sendable () async -> Bool)?,
        restorePathAfterSharedScan: String?,
        encodingOverride: RemoteEncodingOption,
        timeoutSeconds: Int,
        maxWorkers: Int,
        forceSingleConnection: Bool,
        preferSingleConnectionSequential: Bool,
        maxDepth: Int,
        maxDirsPerSubscription: Int,
        baselineOnly: Bool,
        folderMissingMessage: String,
        connectionLimitMessage: String,
        snapshotStore: DirectorySnapshotStore,
        subscriptionStore: FolderSubscriptionStore,
        remoteIndexStore: RemoteSearchIndexStore,
        onDirectoryListed: (@Sendable (String, [RemoteItem]) -> Void)?,
        onProgress: (@Sendable (SubscriptionScanProgress) -> Void)?,
        onSubscriptionCompleted: (@Sendable (SubscribedFolderCheckResult, [String: Int]) -> Void)?,
        onWorkersChanged: (@Sendable ([any RemoteClient]) async -> Void)?,
        isCancelled: (@Sendable () async -> Bool)?,
        seedListings: [String: [RemoteItem]] = [:]
    ) async -> SubscriptionServerScanOutcome {
        let strictSequential = forceSingleConnection || preferSingleConnectionSequential || maxWorkers <= 1
        var initialWorkers: [any RemoteClient] = []
        var ownsWorkers = false
        var usedDedicatedWorkers = false
        var usesSharedSingleChannel = false
        var hitSingleSlotLimit = false
        var seed: RemoteWorkerSeed?

        func isMainIdle() async -> Bool {
            if let canUseMainClientNow {
                return await canUseMainClientNow()
            }
            return canUseMainClient
        }

        if let existingClient {
            seed = await existingClient.exportWorkerSeed()
            if forceSingleConnection {
                // Known 1-slot host or multi-pane same-host: DO NOT probe extra connections.
                if let waitUntilMainIdle {
                    if await waitUntilMainIdle() {
                        initialWorkers = [existingClient]
                        ownsWorkers = false
                        usedDedicatedWorkers = false
                        usesSharedSingleChannel = true
                        hitSingleSlotLimit = true
                        if let onWorkersChanged { await onWorkersChanged([]) }
                    } else {
                        return SubscriptionServerScanOutcome(
                            results: [],
                            changeCountByFolder: [:],
                            usedDedicatedWorkers: false,
                            usesSharedSingleChannel: false,
                            hitSingleSlotLimit: true
                        )
                    }
                } else if await isMainIdle() {
                    initialWorkers = [existingClient]
                    ownsWorkers = false
                    usedDedicatedWorkers = false
                    usesSharedSingleChannel = true
                    hitSingleSlotLimit = true
                    if let onWorkersChanged { await onWorkersChanged([]) }
                } else {
                    return SubscriptionServerScanOutcome(
                        results: [],
                        changeCountByFolder: [:],
                        usedDedicatedWorkers: false,
                        usesSharedSingleChannel: false,
                        hitSingleSlotLimit: true
                    )
                }
            } else if strictSequential {
                // FTP/FTPS sequential mode: probe at most 1 dedicated worker respecting slow WAN banners,
                // and only mark `hitSingleSlotLimit` when the server actually returns a session-limit error.
                let probeTimeout = timeoutSeconds <= 5 ? max(2, timeoutSeconds) : max(10, timeoutSeconds)
                let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                let connectedDedicated: Bool
                var probeHitLimit = false
                do {
                    _ = try await candidate.connectAsWorker(secret: secret, seed: seed) { _, _ in }
                    connectedDedicated = true
                } catch {
                    connectedDedicated = false
                    probeHitLimit = RemoteConnectionErrorClassifier.isSessionLimitError(error)
                }
                if await shouldAbort(isCancelled) {
                    await candidate.disconnect()
                    if let onWorkersChanged { await onWorkersChanged([]) }
                    return SubscriptionServerScanOutcome(
                        results: [],
                        changeCountByFolder: [:],
                        usedDedicatedWorkers: false,
                        usesSharedSingleChannel: false,
                        hitSingleSlotLimit: false
                    )
                }
                if connectedDedicated {
                    initialWorkers = [candidate]
                    ownsWorkers = true
                    usedDedicatedWorkers = true
                    usesSharedSingleChannel = false
                    hitSingleSlotLimit = false
                    if let onWorkersChanged {
                        await onWorkersChanged(initialWorkers)
                    }
                } else {
                    await candidate.disconnect()
                    hitSingleSlotLimit = probeHitLimit
                    if let onWorkersChanged { await onWorkersChanged([]) }
                    let mainReady: Bool
                    if let waitUntilMainIdle {
                        mainReady = await waitUntilMainIdle()
                    } else {
                        mainReady = await isMainIdle()
                    }
                    if mainReady {
                        initialWorkers = [existingClient]
                        ownsWorkers = false
                        usedDedicatedWorkers = false
                        usesSharedSingleChannel = true
                    } else {
                        return SubscriptionServerScanOutcome(
                            results: [],
                            changeCountByFolder: [:],
                            usedDedicatedWorkers: false,
                            usesSharedSingleChannel: false,
                            hitSingleSlotLimit: probeHitLimit
                        )
                    }
                }
            } else {
                // Non-FTP (e.g. SFTP): cap dedicated probes at 2 workers.
                let connectedCap = min(2, maxWorkers)
                let probe = await RemoteIndexWorkerPoolProber.acquireWorkers(
                    mode: .manual,
                    manualCount: connectedCap,
                    workerProfile: workerProfile,
                    secret: secret,
                    seed: seed,
                    baseTimeoutSeconds: timeoutSeconds,
                    isCancelled: isCancelled,
                    onWorkerConnected: onWorkersChanged
                )
                if await shouldAbort(isCancelled) {
                    for w in probe.workers { await w.disconnect() }
                    if let onWorkersChanged { await onWorkersChanged([]) }
                    return SubscriptionServerScanOutcome(
                        results: [],
                        changeCountByFolder: [:],
                        usedDedicatedWorkers: false,
                        usesSharedSingleChannel: false,
                        hitSingleSlotLimit: false
                    )
                }
                if !probe.workers.isEmpty {
                    initialWorkers = probe.workers
                    ownsWorkers = true
                    usedDedicatedWorkers = true
                    usesSharedSingleChannel = false
                    hitSingleSlotLimit = probe.serverLimited
                } else {
                    let fallbackReady: Bool
                    if let waitUntilMainIdle {
                        if let onWorkersChanged { await onWorkersChanged([]) }
                        fallbackReady = await waitUntilMainIdle()
                    } else {
                        fallbackReady = await isMainIdle()
                        if fallbackReady, let onWorkersChanged { await onWorkersChanged([]) }
                    }
                    if fallbackReady {
                        initialWorkers = [existingClient]
                        ownsWorkers = false
                        usedDedicatedWorkers = false
                        usesSharedSingleChannel = true
                        hitSingleSlotLimit = probe.serverLimited
                    } else {
                        return SubscriptionServerScanOutcome(
                            results: [],
                            changeCountByFolder: [:],
                            usedDedicatedWorkers: false,
                            usesSharedSingleChannel: false,
                            hitSingleSlotLimit: true
                        )
                    }
                }
            }
        } else {
            // Offline / launch check: connect 1 primary client first.
            // In strict sequential mode (FTP/FTPS or forced 1-slot), reuse that 1 connection for ALL subscriptions.
            let primaryTimeout = max(3, timeoutSeconds)
            let primary = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: primaryTimeout)
            do {
                _ = try await primary.connect(secret: secret) { _, _ in }
            } catch {
                await primary.disconnect()
                let errMsg = classifyRootFailureMessage(
                    error: error,
                    folderMissingMessage: folderMissingMessage,
                    connectionLimitMessage: connectionLimitMessage
                )
                let now = Date()
                let failed = subscriptions.map { sub -> SubscribedFolderCheckResult in
                    var updated = sub
                    updated.lastCheckedAt = now
                    updated.lastCheckWasComplete = false
                    subscriptionStore.updateCheckMetadata(
                        serverKey: serverKey,
                        path: sub.path,
                        checkedAt: now,
                        changeCount: 0,
                        scannedDirectoryCount: 0,
                        scannedFileCount: 0,
                        isComplete: false,
                        persist: false
                    )
                    return SubscribedFolderCheckResult(
                        subscription: updated,
                        checkedAt: now,
                        isFirstBaseline: false,
                        errorMessage: errMsg,
                        scannedDirectoryCount: 0,
                        scannedFileCount: 0,
                        failedPaths: [ListingParser.normalizeRemotePath(sub.path)]
                    )
                }
                return SubscriptionServerScanOutcome(
                    results: failed,
                    changeCountByFolder: [:],
                    usedDedicatedWorkers: false,
                    usesSharedSingleChannel: false,
                    hitSingleSlotLimit: false
                )
            }
            if await shouldAbort(isCancelled) {
                await primary.disconnect()
                if let onWorkersChanged { await onWorkersChanged([]) }
                return SubscriptionServerScanOutcome(
                    results: [],
                    changeCountByFolder: [:],
                    usedDedicatedWorkers: false,
                    usesSharedSingleChannel: false,
                    hitSingleSlotLimit: false
                )
            }
            initialWorkers = [primary]
            ownsWorkers = true
            usedDedicatedWorkers = true
            usesSharedSingleChannel = false
            seed = await primary.exportWorkerSeed()
            if let onWorkersChanged {
                await onWorkersChanged(initialWorkers)
            }
        }

        let coordinator = SubCrawlCoordinator()
        if !seedListings.isEmpty {
            for (rawPath, items) in seedListings {
                let norm = ListingParser.normalizeRemotePath(rawPath)
                await coordinator.seedCachedListing(path: norm, items: items)
            }
        }
        let tracker = LiveWorkerTracker(initial: ownsWorkers ? initialWorkers : [], onChanged: onWorkersChanged)
        var didCalibrateOfflinePool = (existingClient != nil)
        let reconnectTimeout = timeoutSeconds <= 5 ? max(2, timeoutSeconds) : max(10, timeoutSeconds)
        let offlineTotalCap = strictSequential ? 1 : min(3, maxWorkers)

        func cleanupWorkers() async {
            if ownsWorkers {
                let tracked = await tracker.snapshotAll()
                var all = tracked
                for w in initialWorkers {
                    if !all.contains(where: { ($0 as AnyObject) === (w as AnyObject) }) {
                        all.append(w)
                    }
                }
                // Disconnect every socket BEFORE notifying tracker observers so callers never see
                // an empty worker list while TCP sessions are still open on a slot-limited server.
                for w in all {
                    await w.disconnect()
                }
                await tracker.clearAndNotify()
            }
        }

        func connectFreshSingleClient(currentSeed: RemoteWorkerSeed?) async -> (any RemoteClient)? {
            let fresh = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: reconnectTimeout)
            let ok: Bool
            if let currentSeed {
                ok = (try? await fresh.connectAsWorker(secret: secret, seed: currentSeed) { _, _ in }) != nil
            } else {
                ok = (try? await fresh.connect(secret: secret) { _, _ in }) != nil
            }
            if ok { return fresh }
            await fresh.disconnect()
            if currentSeed != nil {
                let fallback = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: reconnectTimeout)
                if (try? await fallback.connect(secret: secret) { _, _ in }) != nil {
                    return fallback
                }
                await fallback.disconnect()
            }
            return nil
        }

        var results: [SubscribedFolderCheckResult] = []
        var changeCountByFolder: [String: Int] = [:]
        var cumulativeDirsCompleted = 0
        var wasAborted = false

        var countedDirPaths = Set<String>()
        for (subIdx, sub) in subscriptions.enumerated() {
            if await shouldAbort(isCancelled) {
                wasAborted = true
                break
            }
            if usesSharedSingleChannel {
                if let waitUntilMainIdle {
                    let idle = await waitUntilMainIdle()
                    if !idle {
                        wasAborted = true
                        break
                    }
                } else if canUseMainClientNow != nil {
                    let idle = await isMainIdle()
                    if !idle {
                        wasAborted = true
                        break
                    }
                }
            }

            let normRoot = ListingParser.normalizeRemotePath(sub.path)
            let baseCumulative = cumulativeDirsCompleted

            onProgress?(SubscriptionScanProgress(
                currentSubscriptionIndex: subIdx + 1,
                totalSubscriptions: subscriptions.count,
                currentSubscriptionPath: normRoot,
                currentSubscriptionName: sub.folderName,
                currentDirectoryPath: normRoot,
                scannedDirectoriesInCurrent: 0,
                totalScannedDirectories: baseCumulative
            ))

            if !didCalibrateOfflinePool, let primary = initialWorkers.first {
                didCalibrateOfflinePool = true
                if let res = try? await primary.listDirectoryForIndex(path: normRoot, encodingOverride: encodingOverride, log: { _, _ in }) {
                    let listedNorm = ListingParser.normalizeRemotePath(res.path)
                    await coordinator.seedCachedListing(path: normRoot, items: res.items)
                    if listedNorm != normRoot {
                        await coordinator.seedCachedListing(path: listedNorm, items: res.items)
                    }
                    remoteIndexStore.updateDirectory(serverKey: serverKey, dirPath: listedNorm, items: res.items, persist: false)
                    onDirectoryListed?(listedNorm, res.items)
                }
                seed = await primary.exportWorkerSeed()
                let abortBeforeExtras = await shouldAbort(isCancelled)
                if offlineTotalCap > 1 && !abortBeforeExtras {
                    let extraCount = offlineTotalCap - 1
                    let extras = await RemoteIndexWorkerPoolProber.acquireWorkers(
                        mode: .manual,
                        manualCount: extraCount,
                        workerProfile: workerProfile,
                        secret: secret,
                        seed: seed,
                        baseTimeoutSeconds: timeoutSeconds,
                        isCancelled: isCancelled
                    )
                    if !extras.workers.isEmpty {
                        for (offset, ew) in extras.workers.enumerated() {
                            let slotIdx = initialWorkers.count + offset
                            await tracker.set(slot: slotIdx, client: ew)
                        }
                        initialWorkers.append(contentsOf: extras.workers)
                    } else if extras.serverLimited {
                        hitSingleSlotLimit = true
                    }
                }
            }

            let preCachedRoot = await coordinator.cachedListing(for: normRoot)
            await coordinator.beginSubscription(rootPath: normRoot, maxDepth: maxDepth, maxDirs: maxDirsPerSubscription)
            if let preCachedRoot {
                let firstPop = await coordinator.nextWork()
                if case .item(let rootItem) = firstPop {
                    let cur = await coordinator.finishSuccess(path: rootItem.path, items: preCachedRoot, depth: 0, isFromCache: true)
                    onProgress?(SubscriptionScanProgress(
                        currentSubscriptionIndex: subIdx + 1,
                        totalSubscriptions: subscriptions.count,
                        currentSubscriptionPath: normRoot,
                        currentSubscriptionName: sub.folderName,
                        currentDirectoryPath: rootItem.path,
                        scannedDirectoriesInCurrent: cur,
                        totalScannedDirectories: baseCumulative + cur
                    ))
                }
            }

            if ownsWorkers && initialWorkers.isEmpty {
                let aborted = await shouldAbort(isCancelled)
                if !aborted {
                    if let fresh = await connectFreshSingleClient(currentSeed: seed) {
                        await tracker.set(slot: 0, client: fresh)
                        initialWorkers = [fresh]
                    } else {
                        await coordinator.recordError(path: normRoot, reason: connectionLimitMessage)
                    }
                }
            }
            let activeSlots = initialWorkers
            let capturedSeed = seed
            let totalSubs = subscriptions.count
            let subName = sub.folderName
            let sharedYieldCheck = usesSharedSingleChannel ? canUseMainClientNow : nil
            let sharedWaitIdle = usesSharedSingleChannel ? waitUntilMainIdle : nil

            await withTaskGroup(of: Void.self) { group in
                for (slotIndex, startWorker) in activeSlots.enumerated() {
                    group.addTask {
                        var currentWorker = startWorker
                        var reconnectAttempts = 0
                        while true {
                            if await shouldAbort(isCancelled) {
                                await coordinator.abort()
                                break
                            }
                            if let sharedWaitIdle {
                                let idle = await sharedWaitIdle()
                                if !idle {
                                    await coordinator.abort()
                                    break
                                }
                            } else if let sharedYieldCheck {
                                let idle = await sharedYieldCheck()
                                if !idle {
                                    await coordinator.abort()
                                    break
                                }
                            }
                            let pop = await coordinator.nextWork()
                            guard case .item(let work) = pop else { break }

                            if let cached = await coordinator.cachedListing(for: work.path) {
                                let cur = await coordinator.finishSuccess(path: work.path, items: cached, depth: work.depth, isFromCache: true)
                                onProgress?(SubscriptionScanProgress(
                                    currentSubscriptionIndex: subIdx + 1,
                                    totalSubscriptions: totalSubs,
                                    currentSubscriptionPath: normRoot,
                                    currentSubscriptionName: subName,
                                    currentDirectoryPath: work.path,
                                    scannedDirectoriesInCurrent: cur,
                                    totalScannedDirectories: baseCumulative + cur
                                ))
                                continue
                            }

                            do {
                                let res: DirectoryListingResult
                                if usesSharedSingleChannel {
                                    res = try await currentWorker.listDirectoryForSharedIndex(
                                        path: work.path,
                                        encodingOverride: encodingOverride,
                                        log: { _, _ in }
                                    )
                                } else {
                                    res = try await currentWorker.listDirectoryForIndex(
                                        path: work.path,
                                        encodingOverride: encodingOverride,
                                        log: { _, _ in }
                                    )
                                }
                                if await shouldAbort(isCancelled) {
                                    await coordinator.abort()
                                    break
                                }
                                reconnectAttempts = 0
                                let listedNorm = ListingParser.normalizeRemotePath(res.path)
                                remoteIndexStore.updateDirectory(serverKey: serverKey, dirPath: listedNorm, items: res.items, persist: false)
                                onDirectoryListed?(listedNorm, res.items)
                                let cur = await coordinator.finishSuccess(path: work.path, items: res.items, depth: work.depth, isFromCache: false)
                                onProgress?(SubscriptionScanProgress(
                                    currentSubscriptionIndex: subIdx + 1,
                                    totalSubscriptions: totalSubs,
                                    currentSubscriptionPath: normRoot,
                                    currentSubscriptionName: subName,
                                    currentDirectoryPath: work.path,
                                    scannedDirectoriesInCurrent: cur,
                                    totalScannedDirectories: baseCumulative + cur
                                ))
                            } catch {
                                if await shouldAbort(isCancelled) {
                                    await coordinator.abort()
                                    break
                                }
                                if error is CancellationError && usesSharedSingleChannel && sharedWaitIdle != nil {
                                    // Soft-yielded for foreground operation: requeue without penalty and pause cleanly at loop top.
                                    await coordinator.requeue(work)
                                    continue
                                }
                                let isConnErr = isConnectionFailure(error)
                                let errReason = classifyRootFailureMessage(
                                    error: error,
                                    folderMissingMessage: folderMissingMessage,
                                    connectionLimitMessage: connectionLimitMessage
                                )
                                if ownsWorkers && isConnErr && reconnectAttempts < 3 {
                                    reconnectAttempts += 1
                                    await currentWorker.disconnect()
                                    _ = await tracker.remove(slot: slotIndex)
                                    try? await Task.sleep(for: .milliseconds(120))
                                    let abortDuringWait = await shouldAbort(isCancelled)
                                    if abortDuringWait {
                                        await coordinator.abort()
                                        break
                                    }

                                    if let fresh = await connectFreshSingleClient(currentSeed: capturedSeed) {
                                        currentWorker = fresh
                                        await tracker.set(slot: slotIndex, client: fresh)
                                        if work.attempts < 3 {
                                            await coordinator.requeue(WorkItem(path: work.path, depth: work.depth, attempts: work.attempts + 1))
                                        } else {
                                            await coordinator.finishFailure(work, reason: errReason)
                                        }
                                        continue
                                    } else {
                                        let aliveCount = await tracker.count()
                                        if aliveCount >= 1 {
                                            if work.attempts < 3 {
                                                await coordinator.requeue(WorkItem(path: work.path, depth: work.depth, attempts: work.attempts + 1))
                                            } else {
                                                await coordinator.finishFailure(work, reason: errReason)
                                            }
                                            break
                                        } else {
                                            try? await Task.sleep(for: .milliseconds(250))
                                            let abortLast = await shouldAbort(isCancelled)
                                            if abortLast {
                                                await coordinator.abort()
                                                break
                                            }
                                            if let recovered = await connectFreshSingleClient(currentSeed: nil) {
                                                currentWorker = recovered
                                                await tracker.set(slot: slotIndex, client: recovered)
                                                if work.attempts < 3 {
                                                    await coordinator.requeue(WorkItem(path: work.path, depth: work.depth, attempts: work.attempts + 1))
                                                } else {
                                                    await coordinator.finishFailure(work, reason: errReason)
                                                }
                                                continue
                                            }
                                        }
                                    }
                                }

                                let isPermanent5xx: Bool = {
                                    if case YuanFTPError.protocolError(let code, _) = error, let code, (500...599).contains(code) {
                                        return true
                                    }
                                    return false
                                }()
                                if work.attempts < 1 && !isConnErr && !isPermanent5xx {
                                    await coordinator.requeue(WorkItem(path: work.path, depth: work.depth, attempts: work.attempts + 1))
                                } else {
                                    await coordinator.finishFailure(work, reason: errReason)
                                }
                                if ownsWorkers && isConnErr {
                                    // Worker was disconnected and could not reconnect; exit loop so dead client is not reused.
                                    break
                                }
                            }
                        }
                    }
                }
            }

            if await shouldAbort(isCancelled) {
                wasAborted = true
                break
            }
            if usesSharedSingleChannel {
                if let sharedWaitIdle {
                    let stillIdle = await sharedWaitIdle()
                    if !stillIdle {
                        wasAborted = true
                        break
                    }
                } else if canUseMainClientNow != nil {
                    let stillIdle = await isMainIdle()
                    if !stillIdle {
                        wasAborted = true
                        break
                    }
                }
            }

            if ownsWorkers {
                initialWorkers = await tracker.snapshot()
            }

            let pendingFailures = await coordinator.failedWorkForCurrent()
            let abortBeforeRecovery = await shouldAbort(isCancelled)
            if !pendingFailures.isEmpty && !abortBeforeRecovery {
                var recoveryWorker: (any RemoteClient)?
                if ownsWorkers {
                    if initialWorkers.count > 1 {
                        hitSingleSlotLimit = true
                        let allLive = await tracker.drainAll()
                        let keep = allLive.first
                        for extra in allLive.dropFirst() {
                            await extra.disconnect()
                        }
                        if let keep {
                            recoveryWorker = keep
                            await tracker.set(slot: 0, client: keep)
                            initialWorkers = [keep]
                        }
                        try? await Task.sleep(for: .milliseconds(150))
                    } else if let only = initialWorkers.first {
                        recoveryWorker = only
                    }
                    if recoveryWorker == nil {
                        if let fresh = await connectFreshSingleClient(currentSeed: seed) {
                            recoveryWorker = fresh
                            await tracker.set(slot: 0, client: fresh)
                            initialWorkers = [fresh]
                        }
                    }
                } else {
                    recoveryWorker = initialWorkers.first
                }

                if var singleClient = recoveryWorker {
                    var recoveryQueue = pendingFailures
                    var recoveryVisited = Set<String>()
                    var recoveryAttemptsByPath: [String: Int] = [:]

                    while let item = recoveryQueue.first {
                        if await shouldAbort(isCancelled) {
                            wasAborted = true
                            break
                        }
                        if let sharedWaitIdle {
                            let idle = await sharedWaitIdle()
                            if !idle {
                                wasAborted = true
                                break
                            }
                        } else if let sharedYieldCheck {
                            let idle = await sharedYieldCheck()
                            if !idle {
                                wasAborted = true
                                break
                            }
                        }
                        recoveryQueue.removeFirst()
                        if await coordinator.cachedListing(for: item.path) != nil {
                            continue
                        }
                        let attemptsSoFar = recoveryAttemptsByPath[item.path, default: 0]
                        if attemptsSoFar == 0 && !recoveryVisited.insert(item.path).inserted {
                            continue
                        }
                        do {
                            let res: DirectoryListingResult
                            if usesSharedSingleChannel {
                                res = try await singleClient.listDirectoryForSharedIndex(
                                    path: item.path,
                                    encodingOverride: encodingOverride,
                                    log: { _, _ in }
                                )
                            } else {
                                res = try await singleClient.listDirectoryForIndex(
                                    path: item.path,
                                    encodingOverride: encodingOverride,
                                    log: { _, _ in }
                                )
                            }
                            let listedNorm = ListingParser.normalizeRemotePath(res.path)
                            await coordinator.seedCachedListing(path: item.path, items: res.items)
                            if listedNorm != item.path {
                                await coordinator.seedCachedListing(path: listedNorm, items: res.items)
                            }
                            remoteIndexStore.updateDirectory(serverKey: serverKey, dirPath: listedNorm, items: res.items, persist: false)
                            onDirectoryListed?(listedNorm, res.items)
                            let curScanned = await coordinator.currentScannedCount()
                            onProgress?(SubscriptionScanProgress(
                                currentSubscriptionIndex: subIdx + 1,
                                totalSubscriptions: totalSubs,
                                currentSubscriptionPath: normRoot,
                                currentSubscriptionName: subName,
                                currentDirectoryPath: item.path,
                                scannedDirectoriesInCurrent: curScanned + 1,
                                totalScannedDirectories: baseCumulative + curScanned + 1
                            ))
                            if item.depth < maxDepth && recoveryVisited.count < maxDirsPerSubscription {
                                for child in res.items where isValidChildDirectory(child) {
                                    let childNorm = ListingParser.normalizeRemotePath(child.path)
                                    if await coordinator.cachedListing(for: childNorm) == nil && !recoveryVisited.contains(childNorm) {
                                        if recoveryVisited.count + recoveryQueue.count >= maxDirsPerSubscription { break }
                                        recoveryQueue.append(WorkItem(path: childNorm, depth: item.depth + 1, attempts: 0))
                                    }
                                }
                            }
                        } catch {
                            if await shouldAbort(isCancelled) {
                                wasAborted = true
                                break
                            }
                            if error is CancellationError && usesSharedSingleChannel && sharedWaitIdle != nil {
                                recoveryQueue.insert(item, at: 0)
                                continue
                            }
                            let reason = classifyRootFailureMessage(
                                error: error,
                                folderMissingMessage: folderMissingMessage,
                                connectionLimitMessage: connectionLimitMessage
                            )
                            await coordinator.recordError(path: item.path, reason: reason)
                            if ownsWorkers && isConnectionFailure(error) && attemptsSoFar < 2 {
                                recoveryAttemptsByPath[item.path] = attemptsSoFar + 1
                                await singleClient.disconnect()
                                _ = await tracker.remove(slot: 0)
                                try? await Task.sleep(for: .milliseconds(150))
                                if let fresh = await connectFreshSingleClient(currentSeed: nil) {
                                    singleClient = fresh
                                    await tracker.set(slot: 0, client: fresh)
                                    initialWorkers = [fresh]
                                    recoveryQueue.insert(item, at: 0)
                                } else {
                                    initialWorkers = []
                                    break
                                }
                            }
                        }
                    }
                }
            }

            let abortAfterRecovery = await shouldAbort(isCancelled)
            if wasAborted || abortAfterRecovery {
                wasAborted = true
                break
            }

            let allListings = await coordinator.allListings()
            let failedPaths = await coordinator.allFailedPaths()
            let errorsByPath = await coordinator.allErrorsByPath()
            let evaluated = evaluateSubscriptionResult(
                sub: sub,
                serverKey: serverKey,
                listingsByPath: allListings,
                failedPaths: failedPaths,
                errorByPath: errorsByPath,
                maxDepth: maxDepth,
                maxDirs: maxDirsPerSubscription,
                baselineOnly: baselineOnly,
                folderMissingMessage: folderMissingMessage,
                snapshotStore: snapshotStore,
                subscriptionStore: subscriptionStore,
                countedDirPaths: &countedDirPaths,
                changeCountByFolder: &changeCountByFolder
            )
            cumulativeDirsCompleted += evaluated.result.scannedDirectoryCount
            onSubscriptionCompleted?(evaluated.result, evaluated.subChangeMap)
            results.append(evaluated.result)
        }

        await cleanupWorkers()

        return SubscriptionServerScanOutcome(
            results: results,
            changeCountByFolder: changeCountByFolder,
            usedDedicatedWorkers: usedDedicatedWorkers,
            usesSharedSingleChannel: usesSharedSingleChannel,
            hitSingleSlotLimit: hitSingleSlotLimit
        )
    }
}
