import Foundation
import SwiftUI
import AppKit
import YuanFTPCore

internal final class TimestampThrottleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime

    init(initial: CFAbsoluteTime = 0) {
        self.lastEmit = initial
    }

    func shouldEmit(minInterval: CFAbsoluteTime) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if now - lastEmit >= minInterval {
            lastEmit = now
            return true
        }
        return false
    }
}

private final class TransferProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime

    init(minInterval: CFAbsoluteTime = 0.065) {
        self.minInterval = minInterval
    }

    func shouldEmit(done: Int64, total: Int64) -> Bool {
        if done == 0 || (total > 0 && done >= total) {
            lock.lock()
            lastEmit = CFAbsoluteTimeGetCurrent()
            lock.unlock()
            return true
        }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if now - lastEmit >= minInterval {
            lastEmit = now
            return true
        }
        return false
    }
}

private final class LiveRemoteIndexQueue: @unchecked Sendable {
    var p1Queue: [RemoteIndexQueueItem]
    var p1Deferred: [RemoteIndexQueueItem]
    var p2Queue: [RemoteIndexQueueItem]
    var p2Deferred: [RemoteIndexQueueItem]
    var visited: Set<String>
    var p2Seen: Set<String>
    var inFlightP1: Set<String> = []
    var inFlightP2: Set<String> = []
    var currentPhase: Int

    init(
        phase: Int,
        p1Queue: [RemoteIndexQueueItem],
        p1Deferred: [RemoteIndexQueueItem] = [],
        p2Queue: [RemoteIndexQueueItem],
        p2Deferred: [RemoteIndexQueueItem] = [],
        visited: Set<String>,
        p2Seen: Set<String>
    ) {
        self.currentPhase = phase
        self.p1Queue = p1Queue
        self.p1Deferred = p1Deferred
        self.p2Queue = p2Queue
        self.p2Deferred = p2Deferred
        self.visited = visited
        self.p2Seen = p2Seen
    }

    /// Moves all queued directories matching `path` or inside `path/` to the very front of `p1Queue`,
    /// and inserts any unvisited direct child directories at index 0 so the user's open folder indexes immediately.
    func promoteSubtree(_ rawPath: String, directChildDirs: [String] = []) {
        let norm = ListingParser.normalizeRemotePath(rawPath)
        let prefix = (norm == "/") ? "/" : norm + "/"
        func matches(_ p: String) -> Bool {
            p == norm || p.hasPrefix(prefix)
        }

        var promoted: [RemoteIndexQueueItem] = []
        p1Queue.removeAll { item in
            if matches(item.path) { promoted.append(item); return true }
            return false
        }
        p1Deferred.removeAll { item in
            if matches(item.path) { promoted.append(item); return true }
            return false
        }
        p2Queue.removeAll { item in
            if matches(item.path) { promoted.append(item); return true }
            return false
        }
        p2Deferred.removeAll { item in
            if matches(item.path) { promoted.append(item); return true }
            return false
        }

        var existingFront = Set(promoted.map(\.path))
        for child in directChildDirs.reversed() {
            let cn = ListingParser.normalizeRemotePath(child)
            if !visited.contains(cn) && !inFlightP1.contains(cn) && !inFlightP2.contains(cn) && existingFront.insert(cn).inserted {
                promoted.insert(RemoteIndexQueueItem(path: cn, depth: 1), at: 0)
            }
        }
        if !promoted.isEmpty {
            p1Queue.insert(contentsOf: promoted, at: 0)
            currentPhase = 1
        }
    }
}

@MainActor
final class RemotePaneSession: ObservableObject, Identifiable {
    let id = UUID()
    weak var workspace: WorkspaceViewModel?

    // Connection State
    @Published var activeProfile: ConnectionProfile?
    @Published var isConnecting = false
    @Published var isConnected = false
    @Published var connectionError: String?

    // Remote Browser
    @Published var remotePath: String = "/"
    @Published var remotePathInput: String = "/"
    @Published private(set) var backHistory: [String] = []
    @Published private(set) var forwardHistory: [String] = []
    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }
    @Published var remoteItems: [RemoteItem] = [] {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var selectedRemoteIDs: Set<String> = []
    @Published var isLoadingRemote = false
    @Published var diagnostics = ServerDiagnostics()
    @Published var encodingOverride: RemoteEncodingOption = .auto
    @Published var remoteSearchQuery: String = "" {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var globalRemoteSearchQuery: String = ""
    @Published private(set) var globalRemoteSearchResults: [RemoteItem] = []
    @Published var isBuildingRemoteIndex: Bool = false
    @Published var remoteIndexPhase: Int = 0
    @Published var remoteIndexProgress: Double = 0.0
    @Published var remoteIndexPhaseDoneDirs: Int = 0
    @Published var remoteIndexPhaseTotalDirs: Int = 0
    @Published var remoteIndexCurrentPath: String = ""
    @Published var remoteIndexCompleted: Bool = false
    @Published var remoteIndexHasResumeCheckpoint: Bool = false
    @Published var remoteIndexPendingDirs: Int = 0
    @Published var remoteIndexRevision: Int = 0
    @Published var remoteIndexDirectoryCount: Int = 0
    @Published var remoteIndexItemCount: Int = 0
    @Published var remoteIndexUpdatedAt: Date?
    @Published var remoteIndexActiveWorkers: Int = 0
    @Published var remoteIndexConcurrencyModeActive: RemoteIndexConcurrencyMode = .autoMaximize
    @Published var remoteIndexRequestedWorkers: Int = 0
    @Published var remoteIndexServerLimited: Bool = false
    @Published var remoteIndexUsesSharedSingleChannel: Bool = false
    @Published var remoteIndexIsS3BulkMode: Bool = false
    @Published var remoteIndexServerLimitNote: String = ""
    @Published var remoteSortField: FileSortField = .defaultOrder {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var remoteSortAscending: Bool = true {
        didSet { invalidateDisplayedRemoteItems() }
    }

    // Cached Recursive Remote Folder Sizes
    @Published var cachedRemoteFolderSizes: [String: Int64] = [:] {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var calculatingRemoteFolderPaths: Set<String> = [] {
        didSet { invalidateDisplayedRemoteItems() }
    }

    // Directory Update Reminder
    @Published var currentDiff: DirectoryDiffResult? {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var showOnlyChanged = false {
        didSet { invalidateDisplayedRemoteItems() }
    }
    @Published var isScanningSubfolders = false
    @Published var isAutoScanning = false
    @Published var subfolderSummaries: [SubfolderUpdateSummary] = []
    @Published var folderUpdateCounts: [String: Int] = [:] {
        didSet { invalidateDisplayedRemoteItems() }
    }

    // Subscribed Folder Updates (checked automatically on every connect)
    @Published var isCheckingSubscriptions = false
    @Published var isManualSubscriptionCheck = false
    @Published var subscriptionResults: [SubscribedFolderCheckResult] = []
    @Published var showSubscriptionPushBanner = false
    @Published var showSubscriptionCleanBanner = false
    @Published var subscriptionScanProgressText: String = ""
    @Published var subscriptionScannedDirCountLive: Int = 0
    @Published var activeScanningSubscriptionID: String? = nil
    @Published var activeScanningSubpath: String = ""
    @Published var activeScanningSubDirCount: Int = 0

    private var cachedDisplayedRemoteItems: [RemoteItem]?

    private func invalidateDisplayedRemoteItems() {
        cachedDisplayedRemoteItems = nil
    }

    // TFTP Direct Inputs
    @Published var tftpRemoteGetName: String = ""
    @Published var tftpRemotePutName: String = ""

    private var client: (any RemoteClient)?
    internal private(set) var isSharedClientLease: Bool = false
    private var backgroundScanTask: Task<Void, Never>?
    private var scanWorkerClients: [any RemoteClient] = []
    private var subscriptionCheckTask: Task<Void, Never>?
    private var subscriptionWorkerClients: [any RemoteClient] = []
    private var subscriptionUsesSharedMainClient = false
    private var needsFollowUpSubscriptionCheck = false
    private var followUpAnnounceWhenClean = false
    private var idleSubscriptionCheckTask: Task<Void, Never>?
    private var pendingIdleSubscriptionCheck = false
    internal private(set) var lastSubscriptionCheckFinishedAt: CFAbsoluteTime = 0
    private var knownSingleSlotForSubscriptions = false
    private var remoteIndexTask: Task<Void, Never>?
    private var indexWorkerClients: [any RemoteClient] = []
    private var remoteIndexUsesDedicatedWorker = false
    internal private(set) var isAutoBackgroundIndexing = false
    private var idleIndexResumeTask: Task<Void, Never>?
    private var autoIndexStartTask: Task<Void, Never>?
    private var remoteAutoIndexDebounceTask: Task<Void, Never>?
    private var folderSizeTask: Task<Void, Never>?
    private var folderSizeWorkerClients: [any RemoteClient] = []
    private var folderSizesRefreshTask: Task<Void, Never>?
    private var isRefreshingFolderSizes: Bool = false
    private var statsRefreshTask: Task<Void, Never>?
    private var completedIndexScopes: Set<String> = []
    private var sessionFreshDirs: [String: CFAbsoluteTime] = [:]
    private var activeIndexQueue: LiveRemoteIndexQueue?
    private var liveWatchTask: Task<Void, Never>?
    private var activeSilentRefreshTask: Task<Void, Never>?
    private var activeDirectoryLoadTask: Task<DirectoryListingResult, Error>?
    private var directoryLoadGeneration: UInt64 = 0
    private var connectionGeneration: UInt64 = 0
    private var subscriptionCheckGeneration: UInt64 = 0
    private var remoteIndexGeneration: UInt64 = 0
    private var backgroundScanGeneration: UInt64 = 0
    private var folderSizeGeneration: UInt64 = 0
    private var activeForegroundOpConnGen: UInt64 = 0
    private var subscriptionAckGenerationByID: [String: UInt64] = [:]
    private var lastForegroundActivityAt: CFAbsoluteTime = 0
    private var activeForegroundOpCount: Int = 0
    private var foregroundIdleDeadline: CFAbsoluteTime = 0
    private var isProbingRemoteIndexWorkers: Bool = false
    private var userStoppedIndexingThisSession = false
    private var wasIndexingBeforeYield = false
    private var yieldedWasAutoBackground = false
    private var isRestartingIndexForSettingChange = false

    // Serial FIFO transfer runner & cancellation tracking per remote session
    private var transferQueue: [(id: UUID, work: @MainActor () async -> Void)] = []
    private var activeTransferID: UUID?
    private var activeTransferRunner: Task<Void, Never>?
    private var activeTransferTask: Task<Void, Never>?
    private var activeMultiEndpointTasks: [UUID: Task<Void, Never>] = [:]
    private var cancelledTaskIDs: Set<UUID> = []

    // Dedicated Finder drag-export queue (reuses one background worker so foreground browsing stays responsive)
    private var finderExportQueue: [(work: () async -> Void, cancel: () -> Void)] = []
    private var finderExportRunner: Task<Void, Never>?
    private var finderExportWorkerClient: (any RemoteClient)?
    private var transferWorkerClient: (any RemoteClient)?
    private var activeFinderPromiseProgressByTaskID: [UUID: Progress] = [:]
    private var globalRemoteSearchTask: Task<Void, Never>?
    private var globalRemoteSearchGeneration: UInt64 = 0
    private var lastLiveSearchDuringIndexAt: CFAbsoluteTime = 0
    private static var didCleanupOldFinderStaging = false

    func liveBackgroundWorkerClients() -> [any RemoteClient] {
        var list: [any RemoteClient] = []
        list.append(contentsOf: indexWorkerClients)
        list.append(contentsOf: subscriptionWorkerClients)
        list.append(contentsOf: scanWorkerClients)
        list.append(contentsOf: folderSizeWorkerClients)
        if let fw = finderExportWorkerClient { list.append(fw) }
        if let tw = transferWorkerClient { list.append(tw) }
        return list
    }

    func applyExternalRemoteIndexState(from source: RemotePaneSession) {
        guard source.id != self.id,
              source.activeProfile?.snapshotServerKey == self.activeProfile?.snapshotServerKey else { return }
        if isBuildingRemoteIndex != source.isBuildingRemoteIndex {
            isBuildingRemoteIndex = source.isBuildingRemoteIndex
        }
        if remoteIndexPhase != source.remoteIndexPhase {
            remoteIndexPhase = source.remoteIndexPhase
        }
        if abs(remoteIndexProgress - source.remoteIndexProgress) >= 0.005 {
            remoteIndexProgress = source.remoteIndexProgress
        }
        remoteIndexPhaseDoneDirs = source.remoteIndexPhaseDoneDirs
        remoteIndexPhaseTotalDirs = source.remoteIndexPhaseTotalDirs
        remoteIndexCurrentPath = source.remoteIndexCurrentPath
        remoteIndexCompleted = source.remoteIndexCompleted
        remoteIndexHasResumeCheckpoint = source.remoteIndexHasResumeCheckpoint
        remoteIndexPendingDirs = source.remoteIndexPendingDirs
        remoteIndexDirectoryCount = source.remoteIndexDirectoryCount
        remoteIndexItemCount = source.remoteIndexItemCount
        remoteIndexUpdatedAt = source.remoteIndexUpdatedAt
        remoteIndexActiveWorkers = source.remoteIndexActiveWorkers
        remoteIndexServerLimited = source.remoteIndexServerLimited
        remoteIndexUsesSharedSingleChannel = source.remoteIndexUsesSharedSingleChannel
        remoteIndexIsS3BulkMode = source.remoteIndexIsS3BulkMode
        remoteIndexServerLimitNote = source.remoteIndexServerLimitNote
        if !globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (source.remoteIndexCompleted || CFAbsoluteTimeGetCurrent() - lastLiveSearchDuringIndexAt >= 1.2) {
            scheduleGlobalRemoteSearchEvaluation(debounceMs: 80)
        }
        if source.remoteIndexCompleted {
            refreshCachedRemoteFolderSizes()
        }
    }

    func takeOverServerBackgroundDutiesIfNeeded() {
        guard isConnected, canListDirectory, let profile = activeProfile else { return }
        if isSharedClientLease {
            promoteFromSharedLease()
            return
        }
        let serverKey = profile.snapshotServerKey
        if settings.autoBuildSearchIndexOnConnect
            && !userStoppedIndexingThisSession
            && !remoteIndexCompleted
            && !hasActiveRemoteIndexTask
            && WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey) == nil {
            scheduleAutoIndexStart(delayMs: 2500)
        }
    }

    private func applyVisibleFolderSizes(from allSizes: [String: Int64]) {
        var nextVisible: [String: Int64] = [:]
        for item in remoteItems where item.isDirectory {
            let norm = ListingParser.normalizeRemotePath(item.path)
            if let sz = allSizes[norm] {
                nextVisible[norm] = sz
            }
        }
        if nextVisible != cachedRemoteFolderSizes {
            cachedRemoteFolderSizes = nextVisible
        }
    }

    private func scheduleGlobalRemoteSearchEvaluation(debounceMs: Int = 60) {
        globalRemoteSearchTask?.cancel()
        let q = globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, isConnected, canListDirectory, let profile = activeProfile else {
            globalRemoteSearchResults = []
            return
        }
        globalRemoteSearchGeneration &+= 1
        let myGen = globalRemoteSearchGeneration
        let serverKey = profile.snapshotServerKey
        let preferredScope = remotePath
        let store = remoteIndexStore
        lastLiveSearchDuringIndexAt = CFAbsoluteTimeGetCurrent()
        globalRemoteSearchTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled else { return }
            let hits = await Task.detached(priority: .userInitiated) {
                store.searchItems(
                    serverKey: serverKey,
                    query: q,
                    preferredScopePrefix: preferredScope,
                    limit: 250
                )
            }.value
            guard let self, !Task.isCancelled, self.globalRemoteSearchGeneration == myGen else { return }
            let liveQ = self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard liveQ == q else { return }
            self.globalRemoteSearchResults = hits
        }
    }

    var hasActiveTransferActivity: Bool {
        activeTransferID != nil
            || !transferQueue.isEmpty
            || !activeMultiEndpointTasks.isEmpty
            || finderExportRunner != nil
            || !activeFinderPromiseProgressByTaskID.isEmpty
    }

    var hasActiveRemoteIndexTask: Bool {
        isBuildingRemoteIndex || remoteIndexTask != nil || isProbingRemoteIndexWorkers
    }

    func syncProfileMetadataFromStore(_ profiles: [ConnectionProfile]) {
        guard let active = activeProfile else { return }
        if let updated = profiles.first(where: { $0.id == active.id }) {
            if active.name != updated.name || active.group != updated.group {
                var copy = active
                copy.name = updated.name
                copy.group = updated.group
                activeProfile = copy
            }
        }
    }

    func registerClosingSocketsForTeardown() {
        guard let profile = activeProfile else { return }
        let serverKey = profile.snapshotServerKey
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey
        let bgWorkers = liveBackgroundWorkerClients()
        indexWorkerClients.removeAll()
        subscriptionWorkerClients.removeAll()
        scanWorkerClients.removeAll()
        folderSizeWorkerClients.removeAll()
        finderExportWorkerClient = nil
        transferWorkerClient = nil
        if !bgWorkers.isEmpty {
            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: bgWorkers)
        }
        if let existing = client {
            client = nil
            _ = WorkspaceRegistry.shared.releaseClientLease(
                serverKey: serverKey,
                hostKey: hostKey,
                client: existing,
                sessionID: id
            )
        }
    }

    func preemptAllBackgroundWorkersForOtherPaneConnect(preserveActiveTransfers: Bool = true) async {
        await cancelBackgroundScanAndWait()
        await cancelSubscriptionCheckAndWait()
        await cancelFolderSizeCalculationAndWait()
        if !preserveActiveTransfers || !hasActiveTransferActivity {
            if let tw = transferWorkerClient {
                transferWorkerClient = nil
                await tw.disconnect()
            }
        }
        if !preserveActiveTransfers || (finderExportRunner == nil && activeFinderPromiseProgressByTaskID.isEmpty) {
            if let fw = finderExportWorkerClient {
                finderExportWorkerClient = nil
                await fw.disconnect()
            }
        }
        if isBuildingRemoteIndex || remoteIndexTask != nil || isProbingRemoteIndexWorkers {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
            await cancelRemoteIndexingAndWait()
        }
    }

    private static func isSingleSlotLimitConnectError(_ error: Error, hasExplicitSecretOverride: Bool) -> Bool {
        if hasExplicitSecretOverride { return false }
        return RemoteConnectionErrorClassifier.isSessionLimitError(error)
    }

    private var settings: AppSettings { workspace?.settings ?? AppSettings.shared }
    private var vault: CredentialVault { workspace?.vault ?? CredentialVault.shared }
    private var snapshotStore: DirectorySnapshotStore { workspace?.snapshotStore ?? DirectorySnapshotStore.shared }
    private var subscriptionStore: FolderSubscriptionStore { workspace?.subscriptionStore ?? FolderSubscriptionStore.shared }
    private var remoteIndexStore: RemoteSearchIndexStore { workspace?.remoteIndexStore ?? RemoteSearchIndexStore.shared }

    init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
        Self.cleanupStaleFinderStagingIfNeeded()
    }

    private static func cleanupStaleFinderStagingIfNeeded() {
        guard !didCleanupOldFinderStaging else { return }
        didCleanupOldFinderStaging = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("YuanFTPFinderDrop", isDirectory: true)
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: []) else { return }
            let cutoff = Date().addingTimeInterval(-3600)
            for child in children {
                let created = (try? child.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                if created < cutoff {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }

    var canListDirectory: Bool {
        activeProfile?.protocolType.supportsDirectoryListing ?? false
    }

    var displayedRemoteItems: [RemoteItem] {
        if let cached = cachedDisplayedRemoteItems {
            return cached
        }
        let q = remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = remoteItems.map { item -> RemoteItem in
            var copy = item
            let normItemPath = ListingParser.normalizeRemotePath(item.path)
            if let cnt = folderUpdateCounts[normItemPath] {
                copy.childUpdateCount = cnt
            }
            if item.isDirectory {
                let norm = ListingParser.normalizeRemotePath(item.path)
                copy.calculatedSize = cachedRemoteFolderSizes[norm]
                copy.isCalculatingSize = calculatingRemoteFolderPaths.contains(norm)
            }
            return copy
        }
        let hasAnyUpdates = (currentDiff?.hasChanges == true) || folderUpdateCounts.values.contains(where: { $0 > 0 })
        if showOnlyChanged && hasAnyUpdates {
            list = list.filter { $0.changeStatus != .none || $0.childUpdateCount > 0 }
        }
        let result: [RemoteItem]
        if let prepared = FuzzyMatcher.prepare(q) {
            var scored: [(item: RemoteItem, score: Int)] = []
            for item in list {
                let py = FuzzyMatcher.pinyinKeys(for: item.name)
                if let s = FuzzyMatcher.score(
                    prepared: prepared,
                    name: item.name,
                    path: item.path,
                    pinyinFull: py.full,
                    pinyinInitials: py.initials
                ) {
                    scored.append((item, s))
                }
            }
            scored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.item.name.localizedStandardCompare(rhs.item.name) == .orderedAscending
            }
            result = scored.map(\.item)
        } else {
            result = RemoteItem.sortRemoteItems(list, field: remoteSortField, ascending: remoteSortAscending)
        }
        cachedDisplayedRemoteItems = result
        return result
    }

    // MARK: - Connection

    func connect(to profile: ConnectionProfile, secretOverride: String? = nil, initialPathOverride: String? = nil) async {
        await disconnect()
        connectionGeneration &+= 1
        let myConnGen = connectionGeneration

        isConnecting = true
        connectionError = nil
        activeProfile = profile
        workspace?.selectedProfileID = profile.id
        encodingOverride = profile.preferredEncoding
        remoteSearchQuery = ""
        showOnlyChanged = false
        folderUpdateCounts.removeAll()
        subscriptionAckGenerationByID.removeAll()
        pendingIdleSubscriptionCheck = false
        needsFollowUpSubscriptionCheck = false
        followUpAnnounceWhenClean = false
        subscriptionUsesSharedMainClient = false
        showSubscriptionCleanBanner = false
        activeScanningSubscriptionID = nil
        activeScanningSubpath = ""
        activeScanningSubDirCount = 0
        subscriptionScanProgressText = ""
        subscriptionScannedDirCountLive = 0
        lastSubscriptionCheckFinishedAt = 0
        knownSingleSlotForSubscriptions = false
        userStoppedIndexingThisSession = false

        let vaultSecret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let secret = secretOverride ?? vaultSecret
        let canReuseExisting = profile.protocolType.supportsDirectoryListing && (secretOverride == nil || secret == vaultSecret)
        await workspace?.preemptGlobalSubscriptionScanForInteractiveConnect(profile: profile)
        guard self.connectionGeneration == myConnGen else { return }

        let serverKey = profile.snapshotServerKey
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey

        await WorkspaceRegistry.shared.withInteractiveConnectGate(hostKey: hostKey) { [self] in
            guard self.connectionGeneration == myConnGen else { return }
            await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey)
            await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
            guard self.connectionGeneration == myConnGen else { return }

            let existingReusableClient = canReuseExisting
                ? WorkspaceRegistry.shared.bestReusableClient(forServerKey: serverKey, excludingSessionID: id)
                : nil
            let hostAtCapacity = WorkspaceRegistry.shared.isHostAtInteractiveCapacity(hostKey: hostKey)

            if let existingReusableClient, hostAtCapacity {
                self.client = existingReusableClient
                self.isSharedClientLease = true
                self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: existingReusableClient, sessionID: id)
                isConnected = true
                isConnecting = false
                let resolvedStart = initialPathOverride ?? ListingParser.normalizeRemotePath(profile.initialPath)
                backHistory.removeAll()
                forwardHistory.removeAll()
                remotePath = resolvedStart
                remotePathInput = resolvedStart
                diagnostics = await existingReusableClient.diagnostics
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                await finishPostConnectSetup(
                    profile: profile,
                    resolvedStart: resolvedStart,
                    isSharedLease: true,
                    expectedConnGen: myConnGen
                )
                workspace?.showToast(settings.t("remote.sharedConnectionToast"))
                return
            }

            let newClient = RemoteClientFactory.makeClient(profile: profile, timeoutSeconds: settings.connectionTimeoutSeconds)
            self.client = newClient
            self.isSharedClientLease = false

            do {
                let startPath: String
                if let existingReusableClient,
                   let seed = await existingReusableClient.exportWorkerSeed() {
                    _ = try await newClient.connectAsWorker(secret: secret, seed: seed) { [weak self] dir, msg in
                        Task { @MainActor in
                            self?.workspace?.appendLog(dir, msg)
                        }
                    }
                    startPath = ListingParser.normalizeRemotePath(profile.initialPath)
                } else {
                    startPath = try await newClient.connect(secret: secret) { [weak self] dir, msg in
                        Task { @MainActor in
                            self?.workspace?.appendLog(dir, msg)
                        }
                    }
                }
                guard self.connectionGeneration == myConnGen else {
                    await newClient.disconnect()
                    return
                }
                WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: newClient, sessionID: id)
                isConnected = true
                isConnecting = false
                let resolvedStart = initialPathOverride ?? startPath
                backHistory.removeAll()
                forwardHistory.removeAll()
                remotePath = resolvedStart
                remotePathInput = resolvedStart
                diagnostics = await newClient.diagnostics
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                await finishPostConnectSetup(
                    profile: profile,
                    resolvedStart: resolvedStart,
                    isSharedLease: false,
                    expectedConnGen: myConnGen
                )
            } catch {
                guard self.connectionGeneration == myConnGen else {
                    await newClient.disconnect()
                    return
                }
                if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                    WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                    await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey)
                    await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
                    guard self.connectionGeneration == myConnGen else {
                        await newClient.disconnect()
                        return
                    }
                    // Re-query live shared leases AFTER await so we never attach to a dead socket.
                    let liveReusableClient = canReuseExisting
                        ? WorkspaceRegistry.shared.bestReusableClient(forServerKey: serverKey, excludingSessionID: id)
                        : nil
                    if let liveReusableClient {
                        await newClient.disconnect()
                        self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                        self.client = liveReusableClient
                        self.isSharedClientLease = true
                        WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: liveReusableClient, sessionID: id)
                        isConnected = true
                        isConnecting = false
                        let resolvedStart = initialPathOverride ?? ListingParser.normalizeRemotePath(profile.initialPath)
                        backHistory.removeAll()
                        forwardHistory.removeAll()
                        remotePath = resolvedStart
                        remotePathInput = resolvedStart
                        diagnostics = await liveReusableClient.diagnostics
                        refreshRemoteIndexStats()
                        refreshCachedRemoteFolderSizes()
                        await finishPostConnectSetup(
                            profile: profile,
                            resolvedStart: resolvedStart,
                            isSharedLease: true,
                            expectedConnGen: myConnGen
                        )
                        workspace?.showToast(settings.t("remote.sharedConnectionToast"))
                        return
                    }
                    // Retry once after tearing down background workers on the same host (e.g. launch scan / index worker).
                    if let retryPath = try? await newClient.connect(secret: secret, log: { [weak self] dir, msg in
                        Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                    }) {
                        guard self.connectionGeneration == myConnGen else {
                            await newClient.disconnect()
                            return
                        }
                        WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: newClient, sessionID: id)
                        isConnected = true
                        isConnecting = false
                        let resolvedStart = initialPathOverride ?? retryPath
                        backHistory.removeAll()
                        forwardHistory.removeAll()
                        remotePath = resolvedStart
                        remotePathInput = resolvedStart
                        diagnostics = await newClient.diagnostics
                        refreshRemoteIndexStats()
                        refreshCachedRemoteFolderSizes()
                        await finishPostConnectSetup(
                            profile: profile,
                            resolvedStart: resolvedStart,
                            isSharedLease: false,
                            expectedConnGen: myConnGen
                        )
                        return
                    }
                }
                await newClient.disconnect()
                isConnecting = false
                isConnected = false
                connectionError = error.localizedDescription
                workspace?.appendLog(.error, error.localizedDescription)
                workspace?.showToast(settings.tf("vm.connectFailed", error.localizedDescription))
            }
        }
    }

    private func finishPostConnectSetup(
        profile: ConnectionProfile,
        resolvedStart: String,
        isSharedLease: Bool,
        expectedConnGen: UInt64
    ) async {
        if let ws = workspace {
            let updatedProfiles = ws.profileStore.updateProfile(id: profile.id) { $0.lastConnectedAt = Date() }
            ws.profiles = updatedProfiles
            NotificationCenter.default.post(name: .yuanFTPProfilesDidChange, object: nil)
        }

        if profile.protocolType.supportsDirectoryListing {
            await loadRemoteDirectory(path: resolvedStart, recordHistory: false)
            guard self.connectionGeneration == expectedConnGen, self.isConnected else { return }
            let serverKey = profile.snapshotServerKey
            let allSubs = subscribedFoldersForCurrentServer
            if let cachedLaunchResults = workspace?.globalSubscriptionResultsByServer[serverKey], !cachedLaunchResults.isEmpty {
                let validIDs = Set(allSubs.map(\.id))
                let filtered = cachedLaunchResults.filter { validIDs.contains($0.id) }
                if !filtered.isEmpty {
                    subscriptionResults = filtered
                    reapplySubscriptionUpdateCounts()
                    showSubscriptionPushBanner = !changedSubscriptionResults.isEmpty
                    showSubscriptionCleanBanner = changedSubscriptionResults.isEmpty && filtered.count == allSubs.count && filtered.allSatisfy(\.isComplete)
                    workspace?.subscriptionRevision &+= 1
                }
            }
            guard !isSharedLease else {
                // Another pane/window already owns background checks & indexing for this shared connection.
                return
            }
            let siblingOwnsIndex = WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey)
            if let siblingOwnsIndex, siblingOwnsIndex.id != id {
                applyExternalRemoteIndexState(from: siblingOwnsIndex)
            }
            let siblingChecksSubs = WorkspaceRegistry.shared.hasSiblingActiveSubscriptionCheck(forServerKey: serverKey, excludingSessionID: id)
            let startPostConnectBackgroundJobs: @MainActor () -> Void = { [weak self] in
                guard let self, self.isConnected else { return }
                let ownerNow = WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey)
                let indexAlreadyOwned = (ownerNow != nil && ownerNow?.id != self.id)
                let willAutoIndex = self.settings.autoBuildSearchIndexOnConnect && !indexAlreadyOwned
                let willAutoScan = !willAutoIndex
                    && !indexAlreadyOwned
                    && self.settings.enableDirectorySnapshots
                    && self.settings.autoScanSubfoldersOnConnect
                    && !self.remoteItems.filter(\.isDirectory).isEmpty
                if willAutoScan {
                    self.startAutoBackgroundScan()
                }
                if willAutoIndex && !self.userStoppedIndexingThisSession {
                    self.scheduleAutoIndexStart(delayMs: 3500)
                }
            }
            let hasSubsToCheck = isConnected
                && settings.enableDirectorySnapshots
                && settings.autoCheckSubscriptionsOnConnect
                && !allSubs.isEmpty
                && !siblingChecksSubs
            if hasSubsToCheck {
                let launchAlreadyVerified = workspace?.hasFreshCompleteGlobalSubscriptionResults(
                    forServerKey: serverKey,
                    expectedSubs: allSubs,
                    maxAgeSeconds: 600
                ) == true
                if launchAlreadyVerified {
                    lastSubscriptionCheckFinishedAt = CFAbsoluteTimeGetCurrent()
                    showSubscriptionCleanBanner = changedSubscriptionResults.isEmpty
                    startPostConnectBackgroundJobs()
                } else {
                    let byID = Dictionary(uniqueKeysWithValues: subscriptionResults.map { ($0.id, $0) })
                    let remainingSubs = allSubs.filter { sub in
                        guard let r = byID[sub.id] else { return true }
                        return r.hasIncompleteWarning
                    }
                    let targets = remainingSubs.isEmpty ? allSubs : remainingSubs
                    checkSubscribedFolders(
                        manual: false,
                        autoOpenSheetOnChanges: false,
                        targetSubscriptions: targets
                    ) {
                        startPostConnectBackgroundJobs()
                    }
                }
            } else {
                startPostConnectBackgroundJobs()
            }
            startLiveWatchLoop()
        } else {
            remoteItems = []
            currentDiff = nil
            workspace?.showToast(settings.t("vm.tftpReady"))
        }
    }

    func promoteFromSharedLease() {
        guard isConnected, isSharedClientLease, let profile = activeProfile else { return }
        isSharedClientLease = false
        guard canListDirectory else { return }
        startLiveWatchLoop()
        let serverKey = profile.snapshotServerKey
        let allSubs = subscribedFoldersForCurrentServer
        let startPostPromoteJobs: @MainActor () -> Void = { [weak self] in
            guard let self, self.isConnected, !self.isSharedClientLease else { return }
            let willAutoIndex = self.settings.autoBuildSearchIndexOnConnect
            let willAutoScan = !willAutoIndex
                && self.settings.enableDirectorySnapshots
                && self.settings.autoScanSubfoldersOnConnect
                && !self.remoteItems.filter(\.isDirectory).isEmpty
            if willAutoScan {
                self.startAutoBackgroundScan()
            }
            if willAutoIndex && !self.userStoppedIndexingThisSession && !self.hasActiveRemoteIndexTask {
                self.scheduleAutoIndexStart(delayMs: 2500)
            }
        }
        let hasSubsToCheck = settings.enableDirectorySnapshots
            && settings.autoCheckSubscriptionsOnConnect
            && !allSubs.isEmpty
        if hasSubsToCheck && workspace?.hasFreshCompleteGlobalSubscriptionResults(forServerKey: serverKey, expectedSubs: allSubs, maxAgeSeconds: 600) != true {
            checkSubscribedFolders(manual: false, autoOpenSheetOnChanges: false, targetSubscriptions: allSubs) {
                startPostPromoteJobs()
            }
        } else {
            startPostPromoteJobs()
        }
    }

    func disconnect() async {
        connectionGeneration &+= 1
        directoryLoadGeneration &+= 1
        subscriptionCheckGeneration &+= 1
        remoteIndexGeneration &+= 1
        backgroundScanGeneration &+= 1
        folderSizeGeneration &+= 1
        activeDirectoryLoadTask?.cancel()
        activeDirectoryLoadTask = nil
        isLoadingRemote = false
        activeSilentRefreshTask?.cancel()
        activeSilentRefreshTask = nil
        liveWatchTask?.cancel()
        liveWatchTask = nil
        lastForegroundActivityAt = 0
        activeForegroundOpCount = 0
        foregroundIdleDeadline = 0
        isProbingRemoteIndexWorkers = false
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = nil
        pendingIdleSubscriptionCheck = false
        needsFollowUpSubscriptionCheck = false
        followUpAnnounceWhenClean = false
        subscriptionUsesSharedMainClient = false
        showSubscriptionCleanBanner = false
        activeScanningSubscriptionID = nil
        activeScanningSubpath = ""
        activeScanningSubDirCount = 0
        subscriptionScanProgressText = ""
        subscriptionScannedDirCountLive = 0
        lastSubscriptionCheckFinishedAt = 0
        knownSingleSlotForSubscriptions = false
        remoteAutoIndexDebounceTask?.cancel()
        remoteAutoIndexDebounceTask = nil
        await cancelBackgroundScanAndWait()
        await cancelSubscriptionCheckAndWait()
        await cancelFolderSizeCalculationAndWait()
        await cancelRemoteIndexingAndWait()
        folderSizesRefreshTask?.cancel()
        folderSizesRefreshTask = nil
        statsRefreshTask?.cancel()
        statsRefreshTask = nil
        let pendingExports = finderExportQueue
        finderExportQueue.removeAll()
        for pending in pendingExports {
            pending.cancel()
        }
        finderExportRunner?.cancel()
        finderExportRunner = nil
        if let fWorker = finderExportWorkerClient {
            finderExportWorkerClient = nil
            await fWorker.disconnect()
        }
        if let tWorker = transferWorkerClient {
            transferWorkerClient = nil
            await tWorker.disconnect()
        }
        globalRemoteSearchTask?.cancel()
        globalRemoteSearchTask = nil
        globalRemoteSearchResults = []
        cancelAllPendingAndActiveTransfers()
        snapshotStore.flushAsync()
        subscriptionStore.flushAsync()
        if let active = activeProfile {
            let otherUsingSameServer = WorkspaceRegistry.shared.hasOtherConnectedPane(
                forServerKey: active.snapshotServerKey,
                excludingSessionID: id
            )
            if !otherUsingSameServer {
                snapshotStore.resetSession(forServerKey: active.snapshotServerKey)
            }
        }
        if let existing = client {
            let shouldCloseSocket: Bool
            if let profile = activeProfile {
                let serverKey = profile.snapshotServerKey
                let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey
                shouldCloseSocket = WorkspaceRegistry.shared.releaseClientLease(
                    serverKey: serverKey,
                    hostKey: hostKey,
                    client: existing,
                    sessionID: id
                )
            } else {
                shouldCloseSocket = true
            }
            if shouldCloseSocket {
                await existing.disconnect()
            }
        }
        client = nil
        isSharedClientLease = false
        isConnected = false
        isConnecting = false
        remoteItems = []
        remoteSearchQuery = ""
        selectedRemoteIDs.removeAll()
        backHistory.removeAll()
        forwardHistory.removeAll()
        cachedRemoteFolderSizes.removeAll()
        calculatingRemoteFolderPaths.removeAll()
        currentDiff = nil
        showOnlyChanged = false
        folderUpdateCounts.removeAll()
        isCheckingSubscriptions = false
        isManualSubscriptionCheck = false
        subscriptionResults.removeAll()
        showSubscriptionPushBanner = false
        completedIndexScopes.removeAll()
        remoteIndexConcurrencyModeActive = .autoMaximize
        remoteIndexRequestedWorkers = 0
        remoteIndexServerLimited = false
        remoteIndexUsesSharedSingleChannel = false
        remoteIndexIsS3BulkMode = false
        remoteIndexServerLimitNote = ""
        wasIndexingBeforeYield = false
        yieldedWasAutoBackground = false
        isRestartingIndexForSettingChange = false
        sessionFreshDirs.removeAll()
        userStoppedIndexingThisSession = false
        isAutoBackgroundIndexing = false
        remoteIndexUsesDedicatedWorker = false
        remoteIndexDirectoryCount = 0
        remoteIndexItemCount = 0
        remoteIndexUpdatedAt = nil
        remoteIndexPhase = 0
        remoteIndexProgress = 0.0
        remoteIndexPhaseDoneDirs = 0
        remoteIndexPhaseTotalDirs = 0
        remoteIndexCurrentPath = ""
        remoteIndexCompleted = false
        remoteIndexHasResumeCheckpoint = false
        remoteIndexPendingDirs = 0
        workspace?.appendLog(.info, settings.t("vm.disconnected"))
        workspace?.flushHistoryPersistence()
    }

    // MARK: - Live Setting Triggers

    func startAutoIndexingFromSettingToggle() {
        guard isConnected, canListDirectory, !hasActiveRemoteIndexTask, !remoteIndexCompleted else { return }
        userStoppedIndexingThisSession = false
        scheduleAutoIndexStart(delayMs: 120)
    }

    func pauseAutoBackgroundIndexing() async {
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        if isAutoBackgroundIndexing {
            await cancelRemoteIndexingAndWait()
        }
    }

    private func scheduleAutoIndexStart(delayMs: Int) {
        autoIndexStartTask?.cancel()
        autoIndexStartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self,
                  !Task.isCancelled,
                  self.isConnected,
                  self.canListDirectory,
                  self.settings.autoBuildSearchIndexOnConnect,
                  !self.hasActiveRemoteIndexTask,
                  !self.userStoppedIndexingThisSession else { return }
            let silent = self.remoteIndexCompleted
            self.buildRemoteSearchIndex(
                priorityRoot: self.remotePath,
                includeGlobalRest: true,
                resumeIfAvailable: !silent,
                forceRestart: false,
                isAutoBackground: true,
                isSilentRefresh: silent
            )
        }
    }

    private func startLiveWatchLoop() {
        liveWatchTask?.cancel()
        liveWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled, self.isConnected, self.canListDirectory else { break }
                // Prioritize foreground UX: only lightly refresh the currently open folder when truly idle (>= 20s).
                // Never run periodic deep subscription crawls or periodic full-server index re-crawls in the background.
                if CFAbsoluteTimeGetCurrent() - self.lastForegroundActivityAt < 20.0 ||
                    self.activeForegroundOpCount > 0 ||
                    self.isLoadingRemote ||
                    self.activeDirectoryLoadTask != nil ||
                    self.hasActiveTransferActivity ||
                    (self.activeProfile.map { WorkspaceRegistry.shared.hasActiveTransfers(onServerKey: $0.snapshotServerKey) } ?? false) ||
                    self.isCheckingSubscriptions ||
                    self.isScanningSubfolders ||
                    self.isAutoScanning {
                    continue
                }
                if self.hasActiveRemoteIndexTask && !self.remoteIndexUsesDedicatedWorker {
                    continue
                }
                let pollTask = Task<Void, Never> { @MainActor [weak self] in
                    guard let self else { return }
                    await self.silentRefreshCurrentDirectory()
                }
                self.activeSilentRefreshTask = pollTask
                await pollTask.value
                if self.activeSilentRefreshTask == pollTask {
                    self.activeSilentRefreshTask = nil
                }
            }
        }
    }

    private func silentRefreshCurrentDirectory() async {
        guard !Task.isCancelled, !isLoadingRemote, activeDirectoryLoadTask == nil else { return }
        guard let client, isConnected, let profile = activeProfile, canListDirectory else { return }
        let pathToCheck = ListingParser.normalizeRemotePath(remotePath)
        let savedSelection = selectedRemoteIDs
        let serverKey = profile.snapshotServerKey
        let indexStore = remoteIndexStore

        do {
            let res = try await client.listDirectoryForSharedIndex(path: pathToCheck, encodingOverride: encodingOverride) { _, _ in }
            guard !Task.isCancelled, !isLoadingRemote, activeDirectoryLoadTask == nil,
                  isConnected, ListingParser.normalizeRemotePath(remotePath) == pathToCheck else { return }
            sessionFreshDirs[ListingParser.normalizeRemotePath(res.path)] = CFAbsoluteTimeGetCurrent()
            let didChange = await Task.detached(priority: .utility) {
                indexStore.updateDirectory(serverKey: serverKey, dirPath: res.path, items: res.items, persist: false)
            }.value

            if didChange {
                remoteIndexStore.flushAsync(serverKey: serverKey)
                refreshRemoteIndexStats()
                let visibleDirs = remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
                if !visibleDirs.isEmpty {
                    let updatedSizes = await remoteIndexStore.visibleFolderSizesAsync(serverKey: serverKey, dirPaths: visibleDirs)
                    if isConnected {
                        applyVisibleFolderSizes(from: updatedSizes)
                    }
                }
                remoteIndexRevision &+= 1
                if settings.enableDirectorySnapshots {
                    if isPathUnderSubscribedFolder(res.path) {
                        let diff = snapshotStore.inspectSubscribedDiff(
                            serverKey: serverKey,
                            path: res.path,
                            items: res.items,
                            persistFirstBaseline: false
                        )
                        snapshotStore.flushAsync()
                        currentDiff = diff
                        remoteItems = diff.annotatedItems
                        syncLiveObservedSubscribedDirectory(path: res.path, items: res.items, diff: diff)
                    } else {
                        let diff = snapshotStore.recordAndDiff(
                            serverKey: serverKey,
                            path: res.path,
                            items: res.items,
                            persist: false
                        )
                        snapshotStore.flushAsync()
                        currentDiff = diff
                        remoteItems = diff.annotatedItems
                    }
                } else {
                    remoteItems = res.items
                }
                let valid = Set(remoteItems.map(\.id))
                selectedRemoteIDs = savedSelection.intersection(valid)
            }
        } catch {
            // Silent poll failures stay quiet so background checks never disturb the user.
        }
    }

    private func scheduleIdleIndexResumeIfNeeded(delayMs: Int = 4500) {
        guard (settings.autoBuildSearchIndexOnConnect || wasIndexingBeforeYield),
              isConnected,
              canListDirectory,
              !remoteIndexCompleted,
              !userStoppedIndexingThisSession else { return }
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self,
                  !Task.isCancelled,
                  self.isConnected,
                  (self.settings.autoBuildSearchIndexOnConnect || self.wasIndexingBeforeYield),
                  !self.hasActiveRemoteIndexTask,
                  !self.remoteIndexCompleted,
                  !self.userStoppedIndexingThisSession else { return }
            if self.activeTransferRunner != nil ||
                !self.activeMultiEndpointTasks.isEmpty ||
                self.finderExportRunner != nil ||
                self.isScanningSubfolders {
                self.scheduleIdleIndexResumeIfNeeded(delayMs: 4500)
                return
            }
            let resumeAuto = self.yieldedWasAutoBackground || self.settings.autoBuildSearchIndexOnConnect
            self.wasIndexingBeforeYield = false
            self.buildRemoteSearchIndex(
                priorityRoot: self.remotePath,
                includeGlobalRest: true,
                resumeIfAvailable: true,
                forceRestart: false,
                isAutoBackground: resumeAuto
            )
        }
    }

    @MainActor
    private func updateRemoteIndexLimitNote() {
        guard remoteIndexServerLimited else {
            remoteIndexServerLimitNote = ""
            return
        }
        if remoteIndexConcurrencyModeActive == .manual {
            if remoteIndexUsesSharedSingleChannel {
                remoteIndexServerLimitNote = settings.tf("search.serverLimitSharedManual", remoteIndexRequestedWorkers)
            } else {
                remoteIndexServerLimitNote = settings.tf("search.serverLimitCappedManual", max(1, remoteIndexActiveWorkers), remoteIndexRequestedWorkers)
            }
        } else {
            if remoteIndexUsesSharedSingleChannel {
                remoteIndexServerLimitNote = settings.t("search.serverLimitSharedAuto")
            } else if remoteIndexActiveWorkers <= 3 {
                remoteIndexServerLimitNote = settings.tf("search.serverLimitLowAuto", max(1, remoteIndexActiveWorkers))
            } else {
                remoteIndexServerLimitNote = settings.tf("search.serverLimitMatchedAuto", remoteIndexActiveWorkers)
            }
        }
    }

    func yieldIndexingForForegroundOperation() async {
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        if hasActiveRemoteIndexTask {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
            await cancelRemoteIndexingAndWait()
        }
    }

    internal func noteExternalForegroundActivity(cooldownSeconds: TimeInterval = 8.0, yieldDedicatedWorkers: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        lastForegroundActivityAt = max(lastForegroundActivityAt, now)
        foregroundIdleDeadline = max(foregroundIdleDeadline, now + cooldownSeconds)
        activeSilentRefreshTask?.cancel()
        activeSilentRefreshTask = nil
        if let client {
            Task { await client.signalBackgroundYield() }
        }
        if yieldDedicatedWorkers {
            yieldDedicatedBackgroundWorkersForTransferIfNeeded()
        }
    }

    @discardableResult
    private func beginForegroundOperation(cooldownSeconds: TimeInterval = 8.0) -> (connGen: UInt64, serverKey: String?, hostKey: String?) {
        activeForegroundOpCount += 1
        activeForegroundOpConnGen = connectionGeneration
        let now = CFAbsoluteTimeGetCurrent()
        lastForegroundActivityAt = now
        foregroundIdleDeadline = max(foregroundIdleDeadline, now + cooldownSeconds)
        let sKey = activeProfile?.snapshotServerKey
        let hKey = activeProfile.map { workspace?.hostCoordinationKey(for: $0) ?? $0.snapshotServerKey }
        if let serverKey = sKey {
            WorkspaceRegistry.shared.beginServerForegroundBusy(serverKey: serverKey, hostKey: hKey ?? "")
            WorkspaceRegistry.shared.notifyForegroundActivity(onServerKey: serverKey, hostKey: hKey ?? "", excludingSessionID: id, cooldownSeconds: cooldownSeconds)
        }
        activeSilentRefreshTask?.cancel()
        activeSilentRefreshTask = nil
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = nil
        if let client {
            Task { await client.signalBackgroundYield() }
        }
        if isProbingRemoteIndexWorkers {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
            remoteIndexTask?.cancel()
            remoteIndexTask = nil
            isProbingRemoteIndexWorkers = false
            isBuildingRemoteIndex = false
            isAutoBackgroundIndexing = false
            if let serverKey = sKey {
                WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
            }
            scheduleIdleIndexResumeIfNeeded(delayMs: 5000)
        }
        return (connectionGeneration, sKey, hKey)
    }

    private func endForegroundOperation(_ token: (connGen: UInt64, serverKey: String?, hostKey: String?), cooldownSeconds: TimeInterval = 8.0) {
        if let sKey = token.serverKey {
            WorkspaceRegistry.shared.endServerForegroundBusy(serverKey: sKey, hostKey: token.hostKey ?? "")
        }
        guard connectionGeneration == token.connGen else { return }
        activeForegroundOpCount = max(0, activeForegroundOpCount - 1)
        let now = CFAbsoluteTimeGetCurrent()
        lastForegroundActivityAt = now
        foregroundIdleDeadline = max(foregroundIdleDeadline, now + cooldownSeconds)
        if let serverKey = token.serverKey {
            WorkspaceRegistry.shared.notifyForegroundActivity(onServerKey: serverKey, hostKey: token.hostKey ?? "", excludingSessionID: id, cooldownSeconds: cooldownSeconds)
        }
    }

    private func yieldDedicatedBackgroundWorkersForTransferIfNeeded() {
        guard let profile = activeProfile else { return }
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        let hasLimitedBudget = profile.protocolType.isFTPFamily
            || remoteIndexServerLimited
            || WorkspaceRegistry.shared.discoveredHostSessionLimit[hostKey] != nil
        if !indexWorkerClients.isEmpty && hasLimitedBudget {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
            let rTask = remoteIndexTask
            remoteIndexTask = nil
            rTask?.cancel()
            let workers = indexWorkerClients
            indexWorkerClients.removeAll()
            isBuildingRemoteIndex = false
            isAutoBackgroundIndexing = false
            remoteIndexUsesDedicatedWorker = false
            remoteIndexActiveWorkers = 0
            remoteIndexPhase = 0
            WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: profile.snapshotServerKey, sessionID: id)
            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: workers)
            scheduleIdleIndexResumeIfNeeded(delayMs: 10_000)
        }
    }

    private func noteForegroundTransferTriggered(cooldownSeconds: TimeInterval = 8.0) {
        let now = CFAbsoluteTimeGetCurrent()
        lastForegroundActivityAt = now
        foregroundIdleDeadline = max(foregroundIdleDeadline, now + cooldownSeconds)
        if let profile = activeProfile {
            let serverKey = profile.snapshotServerKey
            let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey
            WorkspaceRegistry.shared.notifyForegroundActivity(
                onServerKey: serverKey,
                hostKey: hostKey,
                excludingSessionID: id,
                cooldownSeconds: cooldownSeconds,
                yieldDedicatedWorkersForTransfer: true
            )
        }
        activeSilentRefreshTask?.cancel()
        activeSilentRefreshTask = nil
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        if let client {
            Task { await client.signalBackgroundYield() }
        }
        yieldDedicatedBackgroundWorkersForTransferIfNeeded()
        if isProbingRemoteIndexWorkers {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
            remoteIndexTask?.cancel()
            remoteIndexTask = nil
            isProbingRemoteIndexWorkers = false
            isBuildingRemoteIndex = false
            isAutoBackgroundIndexing = false
            if let serverKey = activeProfile?.snapshotServerKey {
                WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
            }
            scheduleIdleIndexResumeIfNeeded(delayMs: 10_000)
        }
    }

    private func waitUntilForegroundIdle(cooldown: TimeInterval) async -> Bool {
        while !Task.isCancelled && isConnected {
            let serverKey = activeProfile?.snapshotServerKey ?? ""
            let hostKey = activeProfile.map { workspace?.hostCoordinationKey(for: $0) ?? serverKey } ?? serverKey
            let transferBusy = hasActiveTransferActivity
                || (!serverKey.isEmpty && WorkspaceRegistry.shared.hasActiveTransfers(onHostKey: hostKey, serverKey: serverKey))
            let serverBusy = !serverKey.isEmpty && WorkspaceRegistry.shared.isHostOrServerBusy(hostKey: hostKey, serverKey: serverKey)
            if activeForegroundOpCount > 0 || isLoadingRemote || activeDirectoryLoadTask != nil || transferBusy || serverBusy {
                try? await Task.sleep(for: .milliseconds(120))
                continue
            }
            if cooldown > 0 {
                let targetDeadline = max(foregroundIdleDeadline, lastForegroundActivityAt + cooldown)
                let remaining = targetDeadline - CFAbsoluteTimeGetCurrent()
                if remaining > 0.01 {
                    let sleepMs = min(Int((remaining * 1000).rounded(.up)) + 15, 250)
                    try? await Task.sleep(for: .milliseconds(sleepMs))
                    continue
                }
            }
            return !Task.isCancelled && isConnected
        }
        return false
    }

    func restartActiveIndexingForConcurrencyChange() async {
        guard isConnected, canListDirectory, isBuildingRemoteIndex, !isRestartingIndexForSettingChange else { return }
        isRestartingIndexForSettingChange = true
        defer { isRestartingIndexForSettingChange = false }
        let wasAuto = isAutoBackgroundIndexing
        let prio = remotePath
        knownSingleSlotForSubscriptions = false
        if let profile = activeProfile {
            let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
            WorkspaceRegistry.shared.resetHostSessionLimit(hostKey: hostKey)
        }
        await cancelRemoteIndexingAndWait()
        try? await Task.sleep(for: .milliseconds(150))
        guard isConnected, !userStoppedIndexingThisSession else { return }
        buildRemoteSearchIndex(
            priorityRoot: prio,
            includeGlobalRest: true,
            resumeIfAvailable: true,
            forceRestart: false,
            isAutoBackground: wasAuto
        )
    }

    private func preemptBackgroundWorkersForForeground() async {
        cancelBackgroundScan()
        let sTask = subscriptionCheckTask
        if sTask != nil {
            pendingIdleSubscriptionCheck = true
        }
        subscriptionCheckTask = nil
        sTask?.cancel()
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = nil
        let fTask = folderSizeTask
        folderSizeTask = nil
        fTask?.cancel()
        let rTask = remoteIndexTask
        if rTask != nil {
            wasIndexingBeforeYield = true
            yieldedWasAutoBackground = isAutoBackgroundIndexing
        }
        remoteIndexTask = nil
        rTask?.cancel()
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        remoteAutoIndexDebounceTask?.cancel()
        remoteAutoIndexDebounceTask = nil

        var workersToClose: [any RemoteClient] = []
        workersToClose.append(contentsOf: subscriptionWorkerClients)
        subscriptionWorkerClients.removeAll()
        workersToClose.append(contentsOf: indexWorkerClients)
        indexWorkerClients.removeAll()
        workersToClose.append(contentsOf: scanWorkerClients)
        scanWorkerClients.removeAll()
        workersToClose.append(contentsOf: folderSizeWorkerClients)
        folderSizeWorkerClients.removeAll()
        calculatingRemoteFolderPaths.removeAll()

        isCheckingSubscriptions = false
        isBuildingRemoteIndex = false
        isAutoBackgroundIndexing = false
        remoteIndexUsesDedicatedWorker = false
        remoteIndexActiveWorkers = 0
        remoteIndexPhase = 0
        isAutoScanning = false

        for w in workersToClose {
            await w.disconnect()
        }
        await sTask?.value
        await fTask?.value
        await rTask?.value
        scheduleIdleIndexResumeIfNeeded(delayMs: 5000)
        if pendingIdleSubscriptionCheck {
            scheduleIdleSubscriptionCheck(delayMs: 1800)
        }
    }

    private func isPathUnderSubscribedFolder(_ rawPath: String) -> Bool {
        guard let profile = activeProfile else { return false }
        let norm = ListingParser.normalizeRemotePath(rawPath)
        let subs = subscriptionStore.subscriptions(for: profile.snapshotServerKey)
        return subs.contains { sub in
            let pfx = ListingParser.normalizeRemotePath(sub.path)
            return pfx == "/" || norm == pfx || norm.hasPrefix(pfx + "/")
        }
    }

    private func scheduleIdleSubscriptionCheck(delayMs: Int = 1800) {
        guard settings.enableDirectorySnapshots,
              isConnected,
              canListDirectory,
              !subscribedFoldersForCurrentServer.isEmpty else {
            pendingIdleSubscriptionCheck = false
            return
        }
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self,
                  !Task.isCancelled,
                  self.isConnected,
                  self.canListDirectory,
                  self.settings.enableDirectorySnapshots,
                  !self.subscribedFoldersForCurrentServer.isEmpty else { return }
            if self.isLoadingRemote ||
                self.activeDirectoryLoadTask != nil ||
                self.activeTransferID != nil ||
                !self.transferQueue.isEmpty ||
                !self.activeMultiEndpointTasks.isEmpty ||
                self.isScanningSubfolders ||
                self.isCheckingSubscriptions {
                self.scheduleIdleSubscriptionCheck(delayMs: 1800)
                return
            }
            self.pendingIdleSubscriptionCheck = false
            self.checkSubscribedFolders(manual: false, autoOpenSheetOnChanges: false, isPeriodicWatch: false)
        }
    }

    // MARK: - Remote Browsing & Encoding Override

    private func recoverHostSlotForForeground(profile: ConnectionProfile) async {
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey)
        await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
    }

    private func recoverSlotAndRetryIfNeeded<T>(
        profile: ConnectionProfile,
        operation: (any RemoteClient) async throws -> T
    ) async throws -> T {
        guard let initialClient = self.client else {
            throw YuanFTPError.connectionFailed("尚未连接到服务器")
        }
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        let serverKey = profile.snapshotServerKey
        do {
            return try await operation(initialClient)
        } catch {
            if error is CancellationError || !isConnected { throw error }
            let isLimit = RemoteConnectionErrorClassifier.isSessionLimitError(error)
            let isDropped = FTPClientEngine.isConnectionDroppedError(error)
            let hasBG = WorkspaceRegistry.shared.activeBackgroundWorkerCount(onHostKey: hostKey) > 0
            guard isLimit || isDropped || hasBG else { throw error }
            if isLimit {
                WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
            }
            await recoverHostSlotForForeground(profile: profile)
            guard isConnected else { throw CancellationError() }
            do {
                return try await operation(initialClient)
            } catch {
                if error is CancellationError || !isConnected { throw error }
                if RemoteConnectionErrorClassifier.isSessionLimitError(error),
                   let sibling = WorkspaceRegistry.shared.bestReusableClient(forServerKey: serverKey, excludingSessionID: id),
                   (sibling as AnyObject) !== (initialClient as AnyObject) {
                    let oldShouldClose = WorkspaceRegistry.shared.releaseClientLease(serverKey: serverKey, client: initialClient, sessionID: id)
                    if oldShouldClose { await initialClient.disconnect() }
                    self.client = sibling
                    self.isSharedClientLease = true
                    WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: sibling, sessionID: id)
                    return try await operation(sibling)
                }
                throw error
            }
        }
    }

    @discardableResult
    func loadRemoteDirectory(path: String, recordHistory: Bool = true) async -> Bool {
        guard let primaryClient = client, isConnected, let profile = activeProfile else { return false }
        guard profile.protocolType.supportsDirectoryListing else { return false }

        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }

        activeDirectoryLoadTask?.cancel()
        activeDirectoryLoadTask = nil

        directoryLoadGeneration &+= 1
        let myGen = directoryLoadGeneration
        let encOverride = encodingOverride
        let serverKey = profile.snapshotServerKey
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey
        isLoadingRemote = true
        defer {
            if directoryLoadGeneration == myGen {
                isLoadingRemote = false
                activeDirectoryLoadTask = nil
            }
        }

        let performList: (any RemoteClient) async throws -> DirectoryListingResult = { [weak self] activeClient in
            let reqTask = Task {
                try await activeClient.listDirectory(path: path, encodingOverride: encOverride) { [weak self] dir, msg in
                    Task { @MainActor in
                        self?.workspace?.appendLog(dir, msg)
                    }
                }
            }
            self?.activeDirectoryLoadTask = reqTask
            return try await reqTask.value
        }

        do {
            let browseClient = WorkspaceRegistry.shared.idleBrowsingClient(forServerKey: serverKey, preferred: primaryClient)
            let res: DirectoryListingResult
            do {
                res = try await performList(browseClient)
            } catch {
                if error is CancellationError || directoryLoadGeneration != myGen || !isConnected {
                    return false
                }
                let isLimit = RemoteConnectionErrorClassifier.isSessionLimitError(error)
                let isDropped = FTPClientEngine.isConnectionDroppedError(error)
                let hasBackgroundWorkers = !indexWorkerClients.isEmpty
                    || !scanWorkerClients.isEmpty
                    || !folderSizeWorkerClients.isEmpty
                    || !subscriptionWorkerClients.isEmpty
                    || WorkspaceRegistry.shared.activeBackgroundWorkerCount(onHostKey: hostKey) > 0
                guard hasBackgroundWorkers || isLimit || isDropped else {
                    throw error
                }
                if isLimit {
                    WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                }
                if hasBackgroundWorkers {
                    workspace?.appendLog(.info, "前台浏览优先：已暂停后台任务释放连接槽位并重试")
                }
                await preemptBackgroundWorkersForForeground()
                await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey)
                await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
                guard directoryLoadGeneration == myGen, isConnected else { return false }
                do {
                    res = try await performList(self.client ?? browseClient)
                } catch {
                    if error is CancellationError || directoryLoadGeneration != myGen || !isConnected {
                        return false
                    }
                    if RemoteConnectionErrorClassifier.isSessionLimitError(error),
                       let sibling = WorkspaceRegistry.shared.bestReusableClient(forServerKey: serverKey, excludingSessionID: id),
                       let cur = self.client,
                       (sibling as AnyObject) !== (cur as AnyObject) {
                        let shouldClose = WorkspaceRegistry.shared.releaseClientLease(serverKey: serverKey, client: cur, sessionID: id)
                        if shouldClose { await cur.disconnect() }
                        self.client = sibling
                        self.isSharedClientLease = true
                        WorkspaceRegistry.shared.registerClientLease(serverKey: serverKey, hostKey: hostKey, client: sibling, sessionID: id)
                        res = try await performList(sibling)
                    } else {
                        throw error
                    }
                }
            }

            guard directoryLoadGeneration == myGen, isConnected else { return false }
            lastForegroundActivityAt = CFAbsoluteTimeGetCurrent()
            let previousPath = remotePath
            if recordHistory && !previousPath.isEmpty && res.path != previousPath && !(backHistory.isEmpty && previousPath == "/" && res.path == "/") {
                backHistory.append(previousPath)
                if backHistory.count > 40 {
                    backHistory.removeFirst(backHistory.count - 40)
                }
                forwardHistory.removeAll()
            }
            if res.path != remotePath {
                remoteSearchQuery = ""
            }
            remotePath = res.path
            remotePathInput = res.path
            diagnostics = res.diagnostics
            selectedRemoteIDs.removeAll()
            let normResPath = ListingParser.normalizeRemotePath(res.path)
            sessionFreshDirs[normResPath] = CFAbsoluteTimeGetCurrent()
            let childDirs = res.items.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
            activeIndexQueue?.promoteSubtree(normResPath, directChildDirs: childDirs)
            let indexStore = remoteIndexStore
            let itemsForIndex = res.items
            Task.detached(priority: .utility) {
                indexStore.updateDirectory(serverKey: serverKey, dirPath: normResPath, items: itemsForIndex, persist: false)
                indexStore.flushAsync(serverKey: serverKey)
            }
            refreshRemoteIndexStats()
            remoteIndexRevision &+= 1

            if settings.enableDirectorySnapshots {
                if isPathUnderSubscribedFolder(res.path) {
                    // Never overwrite an unread subscribed disk baseline just by browsing inside the folder.
                    let diff = snapshotStore.inspectSubscribedDiff(
                        serverKey: profile.snapshotServerKey,
                        path: res.path,
                        items: res.items,
                        persistFirstBaseline: false
                    )
                    snapshotStore.flushAsync()
                    currentDiff = diff
                    remoteItems = diff.annotatedItems
                    if !diff.hasChanges {
                        showOnlyChanged = false
                    }
                    syncLiveObservedSubscribedDirectory(path: res.path, items: res.items, diff: diff)
                } else {
                    let diff = snapshotStore.recordAndDiff(
                        serverKey: profile.snapshotServerKey,
                        path: res.path,
                        items: res.items,
                        persist: false
                    )
                    snapshotStore.flushAsync()
                    currentDiff = diff
                    remoteItems = diff.annotatedItems
                    if !diff.hasChanges {
                        showOnlyChanged = false
                    }
                }
            } else {
                currentDiff = nil
                remoteItems = res.items
                showOnlyChanged = false
            }
            refreshCachedRemoteFolderSizes()
            if !globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scheduleGlobalRemoteSearchEvaluation(debounceMs: 60)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard directoryLoadGeneration == myGen else { return false }
            workspace?.appendLog(.error, settings.tf("vm.openDirFailed", error.localizedDescription))
            workspace?.showToast(settings.tf("vm.openDirFailed", error.localizedDescription))
            return false
        }
    }

    func refreshRemote() async {
        guard isConnected, canListDirectory else { return }
        await loadRemoteDirectory(path: remotePath)
    }

    func navigateUpRemote() async {
        guard isConnected, canListDirectory else { return }
        let parent = ListingParser.parentRemotePath(of: remotePath)
        await loadRemoteDirectory(path: parent)
    }

    func navigateBackRemote() async {
        guard isConnected, canListDirectory, let target = backHistory.last else { return }
        let current = remotePath
        guard await loadRemoteDirectory(path: target, recordHistory: false) else { return }
        _ = backHistory.popLast()
        forwardHistory.append(current)
    }

    func navigateForwardRemote() async {
        guard isConnected, canListDirectory, let target = forwardHistory.last else { return }
        let current = remotePath
        guard await loadRemoteDirectory(path: target, recordHistory: false) else { return }
        _ = forwardHistory.popLast()
        backHistory.append(current)
    }

    func enterRemoteItem(_ item: RemoteItem) async {
        if item.isDirectory {
            await loadRemoteDirectory(path: item.path)
        } else {
            await openPreviewOrEdit(item: item)
        }
    }

    func setEncodingOverride(_ newOption: RemoteEncodingOption) {
        encodingOverride = newOption
        if let active = activeProfile, let ws = workspace {
            let updatedProfiles = ws.profileStore.updateProfile(id: active.id) { $0.preferredEncoding = newOption }
            ws.profiles = updatedProfiles
            NotificationCenter.default.post(name: .yuanFTPProfilesDidChange, object: nil)
        }
        Task { await refreshRemote() }
    }

    // MARK: - Update Reminder Actions

    func acknowledgeCurrentDirectoryUpdates() {
        guard let profile = activeProfile else { return }
        let normRemote = ListingParser.normalizeRemotePath(remotePath)
        let removedCount = currentDiff?.totalChangeCount ?? 0
        if removedCount > 0 {
            var cursor = normRemote
            while true {
                if let existing = folderUpdateCounts[cursor] {
                    let next = existing - removedCount
                    if next > 0 {
                        folderUpdateCounts[cursor] = next
                    } else {
                        folderUpdateCounts.removeValue(forKey: cursor)
                    }
                }
                if cursor == "/" { break }
                let parent = ListingParser.parentRemotePath(of: cursor)
                if parent == cursor { break }
                cursor = parent
            }
        }
        let updated = snapshotStore.acknowledge(
            serverKey: profile.snapshotServerKey,
            path: normRemote,
            currentItems: remoteItems,
            persist: false
        )
        snapshotStore.flushAsync()
        currentDiff = updated
        remoteItems = updated.annotatedItems
        showOnlyChanged = false
        syncAcknowledgedSubpathInSubscriptions(path: normRemote, updatedItems: remoteItems, persistMetadata: true)
        reapplySubscriptionUpdateCounts()
        workspace?.syncAcknowledgedPathsAcrossPanes(
            serverKey: profile.snapshotServerKey,
            acknowledgedItemsByPath: [normRemote: remoteItems],
            acknowledgedSubscriptionID: nil,
            originPaneID: id
        )
        workspace?.showToast(settings.t("vm.baselineSaved"))
    }

    // MARK: - Subscribed Folder Updates

    var subscribedFoldersForCurrentServer: [SubscribedFolder] {
        let _ = workspace?.subscriptionRevision
        guard let profile = activeProfile else { return [] }
        return subscriptionStore.subscriptions(for: profile.snapshotServerKey)
    }

    var changedSubscriptionResults: [SubscribedFolderCheckResult] {
        subscriptionResults.filter(\.hasNotableAlert)
    }

    var totalSubscriptionUpdateCount: Int {
        changedSubscriptionResults.reduce(0) { $0 + $1.totalChangeCount }
    }

    var allSubscriptionChangedFiles: [RemoteItem] {
        var seen = Set<String>()
        var files: [RemoteItem] = []
        for res in changedSubscriptionResults {
            for f in res.changedFiles where seen.insert(f.id).inserted {
                files.append(f)
            }
        }
        return files
    }

    func isFolderSubscribed(_ path: String) -> Bool {
        let _ = workspace?.subscriptionRevision
        guard let profile = activeProfile else { return false }
        return subscriptionStore.isSubscribed(serverKey: profile.snapshotServerKey, path: path)
    }

    func toggleFolderSubscription(item: RemoteItem) {
        guard item.isDirectory else { return }
        let currentlySubscribed = isFolderSubscribed(item.path)
        setFoldersSubscribed([item], subscribed: !currentlySubscribed)
    }

    func setFoldersSubscribed(_ items: [RemoteItem], subscribed: Bool) {
        guard let profile = activeProfile else { return }
        let dirs = items.filter(\.isDirectory)
        guard !dirs.isEmpty else { return }
        let serverKey = profile.snapshotServerKey
        let displayName = profile.displayTitle

        if subscribed {
            var newlySubscribed: [SubscribedFolder] = []
            for item in dirs {
                let norm = ListingParser.normalizeRemotePath(item.path)
                let sub = subscriptionStore.subscribe(
                    serverKey: serverKey,
                    serverDisplayName: displayName,
                    path: norm,
                    folderName: item.name
                )
                newlySubscribed.append(sub)
            }
            workspace?.subscriptionRevision &+= 1
            if dirs.count == 1, let single = dirs.first {
                workspace?.showToast(settings.tf("sub.toastSubscribed", single.name))
            } else {
                workspace?.showToast(settings.tf("sub.toastBaselineReady", dirs.count))
            }
            // Only scan the newly subscribed folder(s) instead of re-crawling already verified subscriptions.
            if isConnected && !newlySubscribed.isEmpty {
                checkSubscribedFolders(
                    manual: false,
                    autoOpenSheetOnChanges: false,
                    isPeriodicWatch: false,
                    targetSubscriptions: newlySubscribed
                )
            }
        } else {
            for item in dirs {
                unsubscribePath(item.path, showToast: false)
            }
            if dirs.count == 1, let single = dirs.first {
                workspace?.showToast(settings.tf("sub.toastUnsubscribed", single.name))
            }
        }
    }

    func unsubscribePath(_ rawPath: String, showToast: Bool = true) {
        guard let profile = activeProfile else { return }
        let norm = ListingParser.normalizeRemotePath(rawPath)
        subscriptionStore.unsubscribe(serverKey: profile.snapshotServerKey, path: norm)
        subscriptionResults.removeAll { ListingParser.normalizeRemotePath($0.subscription.path) == norm }
        folderUpdateCounts.removeAll()
        reapplySubscriptionUpdateCounts()
        if changedSubscriptionResults.isEmpty {
            showSubscriptionPushBanner = false
        }
        WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: profile.snapshotServerKey, results: subscriptionResults)
        workspace?.subscriptionRevision &+= 1
        NotificationCenter.default.post(name: .yuanFTPSubscriptionsDidChange, object: nil)
        if showToast {
            let name = norm == "/" ? "/" : (norm as NSString).lastPathComponent
            workspace?.showToast(settings.tf("sub.toastUnsubscribed", name))
        }
    }

    private func cancelSubscriptionCheckAndWait() async {
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = nil
        let task = subscriptionCheckTask
        subscriptionCheckTask = nil
        task?.cancel()
        let workers = subscriptionWorkerClients
        subscriptionWorkerClients.removeAll()
        for w in workers {
            await w.disconnect()
        }
        if let task {
            await task.value
        }
        isCheckingSubscriptions = false
        isManualSubscriptionCheck = false
        subscriptionUsesSharedMainClient = false
        activeScanningSubscriptionID = nil
        activeScanningSubpath = ""
        activeScanningSubDirCount = 0
        subscriptionScanProgressText = ""
        subscriptionScannedDirCountLive = 0
    }

    func checkSubscribedFolders(
        manual: Bool = false,
        autoOpenSheetOnChanges: Bool = false,
        isPeriodicWatch: Bool = false,
        targetSubscriptions: [SubscribedFolder]? = nil,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        guard isConnected, canListDirectory, let mainClient = client, let profile = activeProfile else {
            if manual {
                workspace?.openSubscriptionSheet(paneID: id)
            }
            onComplete?()
            return
        }
        let allServerSubs = subscribedFoldersForCurrentServer
        guard !allServerSubs.isEmpty else {
            subscriptionResults = []
            showSubscriptionPushBanner = false
            if manual {
                workspace?.openSubscriptionSheet(paneID: id)
            }
            onComplete?()
            return
        }
        let subs = manual ? allServerSubs : (targetSubscriptions ?? allServerSubs)
        guard !subs.isEmpty else {
            onComplete?()
            return
        }

        // If a non-manual check arrives while one is already running, queue a follow-up instead of
        // cancelling/restarting mid-folder and colliding on 1-slot servers.
        if isCheckingSubscriptions && !manual {
            needsFollowUpSubscriptionCheck = true
            if !isPeriodicWatch {
                followUpAnnounceWhenClean = true
            }
            if let onComplete, let existingTask = subscriptionCheckTask {
                Task { @MainActor in
                    _ = await existingTask.value
                    onComplete()
                }
            } else {
                onComplete?()
            }
            return
        }

        subscriptionCheckTask?.cancel()
        if !subscriptionWorkerClients.isEmpty {
            let oldWorkers = subscriptionWorkerClients
            subscriptionWorkerClients.removeAll()
            if let profile = activeProfile {
                let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
                WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: oldWorkers)
            } else {
                Task {
                    for w in oldWorkers { await w.disconnect() }
                }
            }
        }
        subscriptionCheckGeneration &+= 1
        let mySubGen = subscriptionCheckGeneration
        idleSubscriptionCheckTask?.cancel()
        idleSubscriptionCheckTask = nil
        pendingIdleSubscriptionCheck = false
        needsFollowUpSubscriptionCheck = false
        followUpAnnounceWhenClean = false
        isCheckingSubscriptions = true
        isManualSubscriptionCheck = manual
        subscriptionScannedDirCountLive = 0
        subscriptionScanProgressText = settings.tf("sub.progressLiveFormat", 1, subs.count, subs[0].folderName, 0)
        if manual {
            workspace?.openSubscriptionSheet(paneID: id)
        }

        let serverKey = profile.snapshotServerKey
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? serverKey
        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds
        let maxDepth = max(settings.subfolderScanDepth, 64)
        let maxDirsPerSub = 10_000
        let knownSingleOnHost = knownSingleSlotForSubscriptions || (workspace?.knownSingleSlotHosts.contains(hostKey) == true)
        let forceSingle = knownSingleOnHost || ((workspace?.connectedPaneCountOnSameHost(as: profile) ?? 0) > 1)
        let preferSeq = profile.protocolType.isFTPFamily
        let maxWorkers = (forceSingle || preferSeq) ? 1 : min(4, max(2, settings.targetRemoteIndexWorkers))
        let originPath = ListingParser.normalizeRemotePath(remotePath)
        let ackGenAtStart = subscriptionAckGenerationByID
        let prevAlertByID = Dictionary(uniqueKeysWithValues: subscriptionResults.map { ($0.id, $0.totalChangeCount) })
        let prevChangedPaths = Set(subscriptionResults.flatMap { $0.subpathDiffs.map { ListingParser.normalizeRemotePath($0.folderPath) } })
        let missingMsg = settings.t("sub.errFolderMissing")
        let connectLimitMsg = settings.t("sub.errConnectLimited")
        let snapStore = snapshotStore
        let subStore = subscriptionStore
        let idxStore = remoteIndexStore
        let idleCooldown: TimeInterval = manual ? 1.5 : 8.0
        var freshSeedListings: [String: [RemoteItem]] = [:]
        if !manual {
            let now = CFAbsoluteTimeGetCurrent()
            for (dirPath, ts) in sessionFreshDirs where (now - ts) < 180.0 {
                if let cached = remoteIndexStore.cachedItemsIfLoaded(serverKey: serverKey, dirPath: dirPath) {
                    freshSeedListings[ListingParser.normalizeRemotePath(dirPath)] = cached
                }
            }
        }
        let subProgressThrottle = TimestampThrottleBox(initial: CFAbsoluteTimeGetCurrent() - 1.0)

        subscriptionCheckTask = Task { [weak self] in
            var didInvokeComplete = false
            let finishComplete: @MainActor () -> Void = {
                guard !didInvokeComplete else { return }
                didInvokeComplete = true
                onComplete?()
            }
            defer {
                if !didInvokeComplete {
                    didInvokeComplete = true
                    onComplete?()
                }
            }
            guard let self else { return }
            var yieldedIndexForSubCheck = false
            defer {
                if self.subscriptionCheckGeneration == mySubGen {
                    self.subscriptionWorkerClients.removeAll()
                    self.subscriptionUsesSharedMainClient = false
                    self.isCheckingSubscriptions = false
                    self.isManualSubscriptionCheck = false
                    self.activeScanningSubscriptionID = nil
                    self.activeScanningSubpath = ""
                    self.activeScanningSubDirCount = 0
                    self.subscriptionScanProgressText = ""
                    self.subscriptionCheckTask = nil
                }
                if yieldedIndexForSubCheck && self.isConnected {
                    self.scheduleIdleIndexResumeIfNeeded(delayMs: 3000)
                }
            }

            // Wait for any active auto-scan or in-flight directory load before touching connections.
            if self.isAutoScanning {
                await self.cancelBackgroundScanAndWait()
            }
            if let pendingLoad = self.activeDirectoryLoadTask {
                _ = try? await pendingLoad.value
            }

            // Wait for any in-flight launch/global scan on this exact server instead of competing for connection slots.
            if let existingScan = self.workspace?.inFlightServerSubscriptionScan[serverKey] {
                let sharedResults = await existingScan.value
                guard !Task.isCancelled, self.isConnected else {
                    finishComplete()
                    return
                }
                self.lastSubscriptionCheckFinishedAt = CFAbsoluteTimeGetCurrent()
                if !sharedResults.isEmpty {
                    self.applyExternalSubscriptionResults(sharedResults)
                    let changedResults = sharedResults.filter(\.hasChanges)
                    let incompleteResults = sharedResults.filter(\.hasIncompleteWarning)
                    let totalDirs = sharedResults.reduce(0) { $0 + $1.scannedDirectoryCount }
                    if !changedResults.isEmpty {
                        self.showSubscriptionCleanBanner = false
                        let newCount = changedResults.reduce(0) { $0 + $1.totalChangeCount }
                        let prevCount = prevAlertByID.values.reduce(0, +)
                        if !isPeriodicWatch || newCount > prevCount {
                            self.showSubscriptionPushBanner = true
                            self.workspace?.showToast(self.settings.tf("sub.toastPushUpdates", changedResults.count))
                            if autoOpenSheetOnChanges && !manual {
                                self.workspace?.openSubscriptionSheet(paneID: self.id)
                            }
                        }
                    } else if !incompleteResults.isEmpty {
                        self.showSubscriptionCleanBanner = false
                        self.showSubscriptionPushBanner = true
                        self.workspace?.showToast(self.settings.tf("sub.toastIncomplete", incompleteResults.count))
                    } else {
                        self.showSubscriptionPushBanner = false
                        if !isPeriodicWatch {
                            self.showSubscriptionCleanBanner = true
                            self.workspace?.showToast(self.settings.tf("sub.toastAllCleanVerified", sharedResults.count, totalDirs))
                        }
                    }
                }
                finishComplete()
                return
            }

            // Yield remote indexing if it shares the main channel or we know the server is slot-constrained.
            if self.hasActiveRemoteIndexTask && (!self.remoteIndexUsesDedicatedWorker || knownSingleOnHost) {
                yieldedIndexForSubCheck = true
                await self.yieldIndexingForForegroundOperation()
            }

            let makeScan: (Bool) async -> SubscriptionServerScanOutcome = { [weak self] forceSingleFlag in
                guard let self else {
                    return SubscriptionServerScanOutcome(
                        results: [],
                        changeCountByFolder: [:],
                        usedDedicatedWorkers: false,
                        usesSharedSingleChannel: false,
                        hitSingleSlotLimit: false
                    )
                }
                let canShareMain = !self.isLoadingRemote
                    && self.activeDirectoryLoadTask == nil
                    && self.activeTransferID == nil
                    && self.transferQueue.isEmpty
                    && self.activeMultiEndpointTasks.isEmpty
                    && (!self.isBuildingRemoteIndex || self.remoteIndexUsesDedicatedWorker)
                self.subscriptionUsesSharedMainClient = (forceSingleFlag && canShareMain)
                return await SubscriptionScanner.scanServer(
                    profile: profile,
                    workerProfile: workerProfile,
                    secret: secret,
                    subscriptions: subs,
                    existingClient: mainClient,
                    canUseMainClient: canShareMain,
                    canUseMainClientNow: { [weak self] in
                        guard let self else { return false }
                        return await MainActor.run {
                            self.isConnected
                                && !self.isLoadingRemote
                                && self.activeDirectoryLoadTask == nil
                                && self.activeTransferID == nil
                                && self.transferQueue.isEmpty
                                && self.activeMultiEndpointTasks.isEmpty
                        }
                    },
                    waitUntilMainIdle: { [weak self] in
                        guard let self else { return false }
                        return await self.waitUntilForegroundIdle(cooldown: idleCooldown)
                    },
                    restorePathAfterSharedScan: originPath,
                    encodingOverride: encOverride,
                    timeoutSeconds: timeoutSec,
                    maxWorkers: (forceSingleFlag || preferSeq) ? 1 : maxWorkers,
                    maxDepth: maxDepth,
                    maxDirsPerSubscription: maxDirsPerSub,
                    forceSingleConnection: forceSingleFlag,
                    preferSingleConnectionSequential: preferSeq,
                    baselineOnly: false,
                    folderMissingMessage: missingMsg,
                    connectionLimitMessage: connectLimitMsg,
                    snapshotStore: snapStore,
                    subscriptionStore: subStore,
                    remoteIndexStore: idxStore,
                    onDirectoryListed: { [weak self] dirPath, _ in
                        Task { @MainActor [weak self] in
                            self?.sessionFreshDirs[dirPath] = CFAbsoluteTimeGetCurrent()
                        }
                    },
                    onProgress: { [weak self] prog in
                        guard subProgressThrottle.shouldEmit(minInterval: 0.15) else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.subscriptionCheckGeneration == mySubGen else { return }
                            self.subscriptionScannedDirCountLive = prog.totalScannedDirectories
                            self.activeScanningSubscriptionID = DirectorySnapshotStore.makeKey(
                                serverKey: serverKey,
                                path: prog.currentSubscriptionPath
                            )
                            self.activeScanningSubpath = prog.currentDirectoryPath
                            self.activeScanningSubDirCount = prog.scannedDirectoriesInCurrent
                            self.subscriptionScanProgressText = self.settings.tf(
                                "sub.progressLiveFormat",
                                prog.currentSubscriptionIndex,
                                prog.totalSubscriptions,
                                prog.currentSubscriptionName,
                                prog.scannedDirectoriesInCurrent
                            )
                        }
                    },
                    onSubscriptionCompleted: { [weak self] completedResult, subChangeMap in
                        Task { @MainActor [weak self] in
                            guard let self, self.isConnected, self.subscriptionCheckGeneration == mySubGen else { return }
                            var merged = completedResult
                            let startedGen = ackGenAtStart[merged.id, default: 0]
                            if self.subscriptionAckGenerationByID[merged.id, default: 0] != startedGen {
                                merged.subpathDiffs = []
                                if completedResult.isComplete {
                                    merged.errorMessage = nil
                                }
                                merged.isAcknowledged = true
                                merged.subscription.lastChangeCount = 0
                            } else {
                                for (pathKey, count) in subChangeMap where count > 0 {
                                    if self.folderUpdateCounts[pathKey, default: 0] < count {
                                        self.folderUpdateCounts[pathKey] = count
                                    }
                                }
                            }
                            if let idx = self.subscriptionResults.firstIndex(where: { $0.id == merged.id }) {
                                self.subscriptionResults[idx] = merged
                            } else {
                                self.subscriptionResults.append(merged)
                            }
                            self.reapplySubscriptionUpdateCounts()
                            WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: self.subscriptionResults)
                            self.workspace?.subscriptionRevision &+= 1
                        }
                    },
                    onWorkersChanged: { [weak self] liveWorkers in
                        await MainActor.run { [weak self] in
                            guard let self, self.subscriptionCheckGeneration == mySubGen else { return }
                            self.subscriptionWorkerClients = liveWorkers
                            self.subscriptionUsesSharedMainClient = liveWorkers.isEmpty
                        }
                    },
                    isCancelled: { [weak self] in
                        if Task.isCancelled { return true }
                        guard let self else { return true }
                        return await MainActor.run { !self.isConnected || self.subscriptionCheckGeneration != mySubGen }
                    },
                    seedListings: freshSeedListings
                )
            }

            var outcome = await makeScan(forceSingle)

            // If indexing workers were occupying the server's sole/second slot, yield indexing and retry serially!
            if !Task.isCancelled && self.isConnected && outcome.results.isEmpty && outcome.hitSingleSlotLimit && self.hasActiveRemoteIndexTask {
                WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                yieldedIndexForSubCheck = true
                await self.yieldIndexingForForegroundOperation()
                await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
                if !Task.isCancelled && self.isConnected {
                    outcome = await makeScan(true)
                }
            }

            guard !Task.isCancelled, self.isConnected, self.subscriptionCheckGeneration == mySubGen else {
                finishComplete()
                return
            }

            if outcome.hitSingleSlotLimit {
                WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
            }
            if outcome.results.isEmpty && outcome.hitSingleSlotLimit {
                self.pendingIdleSubscriptionCheck = true
                self.scheduleIdleSubscriptionCheck(delayMs: 1600)
                finishComplete()
                return
            }

            self.lastSubscriptionCheckFinishedAt = CFAbsoluteTimeGetCurrent()

            // Respect any `已知晓` clicks that happened while this background check was in flight,
            // and merge results by ID so partial/preempted runs never wipe already-completed folders.
            let validSubIDs = Set(allServerSubs.map(\.id))
            var mergedByID: [String: SubscribedFolderCheckResult] = [:]
            for existing in self.subscriptionResults where validSubIDs.contains(existing.id) {
                mergedByID[existing.id] = existing
            }
            var skippedChangeCountsByFolder: [String: Int] = [:]
            for var r in outcome.results {
                let startedGen = ackGenAtStart[r.id, default: 0]
                let currentGen = self.subscriptionAckGenerationByID[r.id, default: 0]
                if currentGen != startedGen {
                    for subDiff in r.subpathDiffs where subDiff.changeCount > 0 {
                        var cursor = ListingParser.normalizeRemotePath(subDiff.folderPath)
                        while true {
                            skippedChangeCountsByFolder[cursor, default: 0] += subDiff.changeCount
                            if cursor == "/" { break }
                            let parent = ListingParser.parentRemotePath(of: cursor)
                            if parent == cursor { break }
                            cursor = parent
                        }
                    }
                    r.subpathDiffs = []
                    r.errorMessage = nil
                    r.failedPaths = []
                    r.isTruncated = false
                    r.isAcknowledged = true
                    r.subscription.lastChangeCount = 0
                }
                mergedByID[r.id] = r
            }
            let finalizedResults = allServerSubs.compactMap { mergedByID[$0.id] }

            for (pathKey, count) in outcome.changeCountByFolder {
                let adjusted = count - skippedChangeCountsByFolder[pathKey, default: 0]
                if adjusted > 0, self.folderUpdateCounts[pathKey, default: 0] < adjusted {
                    self.folderUpdateCounts[pathKey] = adjusted
                }
            }
            self.subscriptionResults = finalizedResults
            self.reapplySubscriptionUpdateCounts()
            WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: finalizedResults)
            self.workspace?.subscriptionRevision &+= 1

            let changedResults = finalizedResults.filter(\.hasChanges)
            let incompleteResults = finalizedResults.filter(\.hasIncompleteWarning)
            let totalDirs = finalizedResults.reduce(0) { $0 + $1.scannedDirectoryCount }

            if !changedResults.isEmpty {
                self.showSubscriptionCleanBanner = false
                let newPaths = Set(finalizedResults.flatMap { $0.subpathDiffs.map { ListingParser.normalizeRemotePath($0.folderPath) } })
                let hasNewDiff = changedResults.contains { r in
                    r.totalChangeCount > prevAlertByID[r.id, default: 0]
                } || !newPaths.isSubset(of: prevChangedPaths)
                self.showSubscriptionPushBanner = true
                if !isPeriodicWatch || hasNewDiff {
                    self.workspace?.showToast(self.settings.tf("sub.toastPushUpdates", changedResults.count))
                    if autoOpenSheetOnChanges && !manual && hasNewDiff {
                        self.workspace?.openSubscriptionSheet(paneID: self.id)
                    }
                }
            } else if !incompleteResults.isEmpty {
                self.showSubscriptionCleanBanner = false
                self.showSubscriptionPushBanner = true
                self.workspace?.showToast(self.settings.tf("sub.toastIncomplete", incompleteResults.count))
            } else {
                self.showSubscriptionPushBanner = false
                if !isPeriodicWatch {
                    self.showSubscriptionCleanBanner = true
                    let allFirstBaseline = !finalizedResults.isEmpty && finalizedResults.allSatisfy(\.isFirstBaseline)
                    if allFirstBaseline {
                        self.workspace?.showToast(self.settings.tf("sub.toastBaselineReadyVerified", finalizedResults.count, totalDirs))
                    } else {
                        self.workspace?.showToast(self.settings.tf("sub.toastAllCleanVerified", finalizedResults.count, totalDirs))
                    }
                }
            }

            let shouldFollowUp = self.needsFollowUpSubscriptionCheck
            let followUpAnnounce = self.followUpAnnounceWhenClean
            self.needsFollowUpSubscriptionCheck = false
            self.followUpAnnounceWhenClean = false
            finishComplete()
            if shouldFollowUp && self.isConnected {
                Task { @MainActor [weak self] in
                    self?.checkSubscribedFolders(manual: false, autoOpenSheetOnChanges: false, isPeriodicWatch: !followUpAnnounce)
                }
            }
        }
    }

    func acknowledgeSubscriptionResult(_ id: String, showToast: Bool = true) {
        guard let profile = activeProfile,
              let idx = subscriptionResults.firstIndex(where: { $0.id == id }) else { return }
        subscriptionAckGenerationByID[id, default: 0] &+= 1
        let target = subscriptionResults[idx]
        let serverKey = profile.snapshotServerKey
        let normSub = ListingParser.normalizeRemotePath(target.subscription.path)
        let normRemote = ListingParser.normalizeRemotePath(remotePath)

        var snapshotsToAck = target.rawScannedSnapshots
        if !isLoadingRemote && !remoteItems.isEmpty && (snapshotsToAck[normRemote] != nil || normRemote == normSub) {
            snapshotsToAck[normRemote] = remoteItems
        }

        for (path, items) in snapshotsToAck {
            let cleanDiff = snapshotStore.acknowledge(serverKey: serverKey, path: path, currentItems: items, persist: false)
            if ListingParser.normalizeRemotePath(path) == normRemote {
                currentDiff = cleanDiff
                remoteItems = cleanDiff.annotatedItems
                showOnlyChanged = false
            }
        }
        snapshotStore.flushAsync()

        // Subtract each changed subpath's count up to root, then clear any residual descendant badges
        // not owned by another unacknowledged subscription.
        for subDiff in target.subpathDiffs where subDiff.changeCount > 0 {
            var cursor = ListingParser.normalizeRemotePath(subDiff.folderPath)
            while true {
                if let existing = folderUpdateCounts[cursor] {
                    let next = existing - subDiff.changeCount
                    if next > 0 {
                        folderUpdateCounts[cursor] = next
                    } else {
                        folderUpdateCounts.removeValue(forKey: cursor)
                    }
                }
                if cursor == "/" { break }
                let parent = ListingParser.parentRemotePath(of: cursor)
                if parent == cursor { break }
                cursor = parent
            }
        }
        let otherActiveSubpaths = Set(
            subscriptionResults.enumerated()
                .filter { $0.offset != idx }
                .flatMap { $0.element.subpathDiffs.map { ListingParser.normalizeRemotePath($0.folderPath) } }
        )
        let subPrefix = (normSub == "/") ? "/" : (normSub + "/")
        for key in Array(folderUpdateCounts.keys) where key == normSub || key.hasPrefix(subPrefix) {
            if !otherActiveSubpaths.contains(key) {
                folderUpdateCounts.removeValue(forKey: key)
            }
        }

        subscriptionStore.updateCheckMetadata(
            serverKey: serverKey,
            path: target.subscription.path,
            checkedAt: Date(),
            changeCount: 0,
            persist: true
        )
        subscriptionResults[idx].rawScannedSnapshots = snapshotsToAck
        subscriptionResults[idx].subpathDiffs = []
        if target.isComplete {
            subscriptionResults[idx].errorMessage = nil
            subscriptionResults[idx].failedPaths = []
            subscriptionResults[idx].isTruncated = false
        }
        subscriptionResults[idx].isAcknowledged = true
        subscriptionResults[idx].subscription.lastChangeCount = 0
        if changedSubscriptionResults.isEmpty {
            showSubscriptionPushBanner = false
        }
        WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: subscriptionResults)
        workspace?.subscriptionRevision &+= 1
        NotificationCenter.default.post(name: .yuanFTPSubscriptionsDidChange, object: nil)
        workspace?.syncAcknowledgedPathsAcrossPanes(
            serverKey: serverKey,
            acknowledgedItemsByPath: snapshotsToAck,
            acknowledgedSubscriptionID: id,
            originPaneID: self.id
        )
        if showToast {
            workspace?.showToast(settings.t("vm.baselineSaved"))
        }
    }

    func acknowledgeAllSubscriptionResults() {
        let ids = changedSubscriptionResults.map(\.id)
        for id in ids {
            acknowledgeSubscriptionResult(id, showToast: false)
        }
        showSubscriptionPushBanner = false
        workspace?.showToast(settings.t("vm.baselineSaved"))
    }

    private func syncLiveObservedSubscribedDirectory(
        path: String,
        items: [RemoteItem],
        diff: DirectoryDiffResult
    ) {
        guard let serverKey = activeProfile?.snapshotServerKey else { return }
        let norm = ListingParser.normalizeRemotePath(path)
        if !diff.hasChanges {
            if !diff.isFirstVisit {
                syncAcknowledgedSubpathInSubscriptions(path: norm, updatedItems: items, persistMetadata: false)
            }
            return
        }

        var didMutate = false
        for i in subscriptionResults.indices {
            let subRoot = ListingParser.normalizeRemotePath(subscriptionResults[i].subscription.path)
            guard subRoot == "/" || norm == subRoot || norm.hasPrefix(subRoot + "/") else { continue }
            subscriptionResults[i].rawScannedSnapshots[norm] = items
            let summary = SubfolderUpdateSummary(
                folderName: norm == "/" ? "/" : (norm as NSString).lastPathComponent,
                folderPath: norm,
                isFirstVisit: false,
                baselineDate: diff.baselineDate,
                addedItems: diff.addedItems,
                modifiedItems: diff.modifiedItems,
                removedEntries: diff.removedEntries
            )
            if let existingIdx = subscriptionResults[i].subpathDiffs.firstIndex(where: { ListingParser.normalizeRemotePath($0.folderPath) == norm }) {
                subscriptionResults[i].subpathDiffs[existingIdx] = summary
            } else {
                subscriptionResults[i].subpathDiffs.append(summary)
                subscriptionResults[i].subpathDiffs.sort {
                    $0.folderPath.localizedStandardCompare($1.folderPath) == .orderedAscending
                }
            }
            subscriptionResults[i].subscription.lastChangeCount = subscriptionResults[i].totalChangeCount
            didMutate = true
        }
        if didMutate {
            reapplySubscriptionUpdateCounts()
            showSubscriptionPushBanner = !changedSubscriptionResults.isEmpty
            showSubscriptionCleanBanner = false
            WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: subscriptionResults)
            workspace?.subscriptionRevision &+= 1
        } else {
            var cursor = norm
            while true {
                if folderUpdateCounts[cursor, default: 0] < diff.totalChangeCount {
                    folderUpdateCounts[cursor] = diff.totalChangeCount
                }
                if cursor == "/" { break }
                let parent = ListingParser.parentRemotePath(of: cursor)
                if parent == cursor { break }
                cursor = parent
            }
        }
    }

    private func syncAcknowledgedSubpathInSubscriptions(
        path: String,
        updatedItems: [RemoteItem]? = nil,
        persistMetadata: Bool = false
    ) {
        let norm = ListingParser.normalizeRemotePath(path)
        let serverKey = activeProfile?.snapshotServerKey
        var didChange = false
        for i in subscriptionResults.indices {
            if let updatedItems, subscriptionResults[i].rawScannedSnapshots[norm] != nil {
                subscriptionResults[i].rawScannedSnapshots[norm] = updatedItems
            }
            let before = subscriptionResults[i].subpathDiffs.count
            subscriptionResults[i].subpathDiffs.removeAll {
                ListingParser.normalizeRemotePath($0.folderPath) == norm
            }
            let remaining = subscriptionResults[i].totalChangeCount
            let countChanged = subscriptionResults[i].subscription.lastChangeCount != remaining
            if subscriptionResults[i].subpathDiffs.count != before || countChanged {
                subscriptionResults[i].subscription.lastChangeCount = remaining
                didChange = true
                if remaining == 0 {
                    subscriptionAckGenerationByID[subscriptionResults[i].id, default: 0] &+= 1
                }
                if (persistMetadata || didChange), let serverKey {
                    subscriptionStore.updateCheckMetadata(
                        serverKey: serverKey,
                        path: subscriptionResults[i].subscription.path,
                        checkedAt: Date(),
                        changeCount: remaining,
                        persist: true
                    )
                }
            }
        }
        if didChange {
            folderUpdateCounts.removeAll()
            reapplySubscriptionUpdateCounts()
            if changedSubscriptionResults.isEmpty {
                showSubscriptionPushBanner = false
            }
            workspace?.subscriptionRevision &+= 1
        }
    }

    func applyExternalAcknowledgement(
        acknowledgedItemsByPath: [String: [RemoteItem]],
        acknowledgedSubscriptionID: String?
    ) {
        let normRemote = ListingParser.normalizeRemotePath(remotePath)
        if let items = acknowledgedItemsByPath[normRemote] {
            let cleanItems = items.map { item -> RemoteItem in
                var copy = item
                copy.changeStatus = .none
                copy.previousSize = nil
                copy.previousModifiedAt = nil
                return copy
            }
            let now = Date()
            let key = activeProfile.map { DirectorySnapshotStore.makeKey(serverKey: $0.snapshotServerKey, path: normRemote) } ?? normRemote
            currentDiff = DirectoryDiffResult(
                directoryKey: key,
                path: normRemote,
                isFirstVisit: false,
                baselineDate: now,
                addedItems: [],
                modifiedItems: [],
                removedEntries: [],
                annotatedItems: cleanItems
            )
            remoteItems = cleanItems
            showOnlyChanged = false
            folderUpdateCounts.removeValue(forKey: normRemote)
        }
        if let subID = acknowledgedSubscriptionID,
           let idx = subscriptionResults.firstIndex(where: { $0.id == subID }) {
            subscriptionAckGenerationByID[subID, default: 0] &+= 1
            for (path, items) in acknowledgedItemsByPath {
                subscriptionResults[idx].rawScannedSnapshots[ListingParser.normalizeRemotePath(path)] = items
            }
            subscriptionResults[idx].subpathDiffs = []
            subscriptionResults[idx].errorMessage = nil
            subscriptionResults[idx].failedPaths = []
            subscriptionResults[idx].isTruncated = false
            subscriptionResults[idx].isAcknowledged = true
            subscriptionResults[idx].subscription.lastChangeCount = 0
        }
        for (path, items) in acknowledgedItemsByPath {
            syncAcknowledgedSubpathInSubscriptions(path: path, updatedItems: items, persistMetadata: false)
        }
        if changedSubscriptionResults.isEmpty {
            showSubscriptionPushBanner = false
        }
    }

    func downloadAllChangedInCurrentDir() {
        guard let diff = currentDiff else { return }
        let targets = (diff.addedItems + diff.modifiedItems).filter { !$0.isDirectory }
        guard !targets.isEmpty else {
            workspace?.showToast(settings.t("vm.noChangedFiles"))
            return
        }
        requestDownloads(items: targets)
    }

    // MARK: - Remote Folder Size Cache & On-Demand Calculation

    func refreshCachedRemoteFolderSizes() {
        guard let profile = activeProfile else {
            cachedRemoteFolderSizes = [:]
            return
        }
        let serverKey = profile.snapshotServerKey
        let visibleDirs = remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
        guard !visibleDirs.isEmpty else {
            cachedRemoteFolderSizes = [:]
            return
        }
        if let ready = remoteIndexStore.peekVisibleFolderSizes(serverKey: serverKey, dirPaths: visibleDirs) {
            applyVisibleFolderSizes(from: ready)
            return
        }
        guard !isRefreshingFolderSizes else { return }
        isRefreshingFolderSizes = true
        let store = remoteIndexStore
        folderSizesRefreshTask?.cancel()
        folderSizesRefreshTask = Task { [weak self] in
            let sizes = await store.visibleFolderSizesAsync(serverKey: serverKey, dirPaths: visibleDirs)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingFolderSizes = false
                self.folderSizesRefreshTask = nil
                guard self.activeProfile?.snapshotServerKey == serverKey else { return }
                self.applyVisibleFolderSizes(from: sizes)
            }
        }
    }

    func calculateRemoteFolderSizes(items: [RemoteItem]? = nil) {
        guard isConnected, canListDirectory, let mainClient = client, let profile = activeProfile else { return }
        let targets = (items ?? remoteItems).filter { $0.isDirectory && !$0.isSymlink }
        guard !targets.isEmpty else { return }

        folderSizeTask?.cancel()
        folderSizeGeneration &+= 1
        let mySizeGen = folderSizeGeneration
        if !folderSizeWorkerClients.isEmpty {
            let oldWorkers = folderSizeWorkerClients
            folderSizeWorkerClients.removeAll()
            let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: oldWorkers)
        }

        let targetPaths = targets.map { ListingParser.normalizeRemotePath($0.path) }
        for p in targetPaths {
            calculatingRemoteFolderPaths.insert(p)
        }

        let serverKey = profile.snapshotServerKey
        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds

        folderSizeTask = Task { [weak self] in
            guard let self else { return }
            if self.isBuildingRemoteIndex && (profile.protocolType.isFTPFamily || self.remoteIndexServerLimited) {
                await self.yieldIndexingForForegroundOperation()
            }
            var dedicatedWorkers: [any RemoteClient] = []
            let activeWorkers: [any RemoteClient]
            let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? serverKey
            let baseDesiredWorkers = (profile.protocolType == .s3) ? 4 : ((profile.protocolType == .sftp) ? 2 : 1)
            let desiredWorkers = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                forHostKey: hostKey,
                requested: baseDesiredWorkers,
                isFTPFamily: profile.protocolType.isFTPFamily
            )
            let probeTimeout = timeoutSec <= 5 ? max(2, timeoutSec) : max(10, timeoutSec)
            let workerSeed = await mainClient.exportWorkerSeed()

            if desiredWorkers > 0 {
                for i in 0..<desiredWorkers {
                    if Task.isCancelled || !self.isConnected { break }
                    if i > 0 {
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                    let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                    let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: candidate)
                    do {
                        _ = try await candidate.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                        WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                        if Task.isCancelled || !self.isConnected {
                            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [candidate])
                            break
                        }
                        dedicatedWorkers.append(candidate)
                        self.folderSizeWorkerClients = dedicatedWorkers
                    } catch {
                        WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                        await candidate.disconnect()
                        if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                            WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                            self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                        }
                        break
                    }
                }
            }

            if !dedicatedWorkers.isEmpty {
                activeWorkers = dedicatedWorkers
            } else {
                guard !Task.isCancelled, self.isConnected else {
                    for p in targetPaths { self.calculatingRemoteFolderPaths.remove(p) }
                    return
                }
                await self.cancelBackgroundScanAndWait()
                await self.pauseSharedClientIndexingIfNeeded()
                activeWorkers = [mainClient]
            }

            defer {
                self.remoteIndexStore.flushAsync(serverKey: serverKey, debounceSeconds: 1.0)
                self.refreshCachedRemoteFolderSizes()
                self.refreshRemoteIndexStats()
                self.remoteIndexRevision &+= 1
                if self.folderSizeGeneration == mySizeGen {
                    for p in targetPaths {
                        self.calculatingRemoteFolderPaths.remove(p)
                    }
                    self.folderSizeTask = nil
                }
                if !dedicatedWorkers.isEmpty {
                    let toClose = dedicatedWorkers
                    if self.folderSizeGeneration == mySizeGen {
                        self.folderSizeWorkerClients.removeAll()
                    }
                    WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: toClose)
                }
            }

            let maxDepth = 32
            let maxDirs = 50_000
            var visited = Set<String>()
            var inFlight = Set<String>()
            var queue: [(path: String, depth: Int)] = targetPaths.map { ($0, 0) }
            var crawled = 0
            var lastRefresh = CFAbsoluteTimeGetCurrent()
            var workersFailedEarly = false

            await withTaskGroup(of: Void.self) { group in
                for worker in activeWorkers {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        while !Task.isCancelled && self.isConnected && crawled < maxDirs {
                            if dedicatedWorkers.isEmpty {
                                guard await self.waitUntilForegroundIdle(cooldown: 10.0) else { return }
                            }
                            guard let current = queue.first else {
                                if !inFlight.isEmpty {
                                    try? await Task.sleep(for: .milliseconds(25))
                                    continue
                                }
                                break
                            }
                            queue.removeFirst()
                            let norm = ListingParser.normalizeRemotePath(current.path)
                            guard visited.insert(norm).inserted else { continue }
                            inFlight.insert(norm)

                            do {
                                let res: DirectoryListingResult
                                if dedicatedWorkers.isEmpty {
                                    res = try await worker.listDirectoryForSharedIndex(path: norm, encodingOverride: encOverride) { _, _ in }
                                } else {
                                    res = try await worker.listDirectoryForIndex(path: norm, encodingOverride: encOverride) { _, _ in }
                                }
                                inFlight.remove(norm)
                                if Task.isCancelled || !self.isConnected { return }
                                self.remoteIndexStore.updateDirectory(serverKey: serverKey, dirPath: res.path, items: res.items, persist: false)
                                crawled += 1
                                if current.depth < maxDepth {
                                    for child in res.items where child.isDirectory && !child.isSymlink {
                                        if child.name == ".git" { continue }
                                        let childNorm = ListingParser.normalizeRemotePath(child.path)
                                        if !visited.contains(childNorm) {
                                            queue.append((childNorm, current.depth + 1))
                                        }
                                    }
                                }
                                let now = CFAbsoluteTimeGetCurrent()
                                if now - lastRefresh >= 0.4 {
                                    lastRefresh = now
                                    self.refreshCachedRemoteFolderSizes()
                                    self.remoteIndexRevision &+= 1
                                }
                            } catch {
                                inFlight.remove(norm)
                                if Task.isCancelled || !self.isConnected { return }
                                if error is CancellationError && dedicatedWorkers.isEmpty {
                                    visited.remove(norm)
                                    queue.insert((norm, current.depth), at: 0)
                                    continue
                                }
                                if !dedicatedWorkers.isEmpty && Self.isWorkerConnectionFailure(error) {
                                    visited.remove(norm)
                                    queue.insert((norm, current.depth), at: 0)
                                    workersFailedEarly = true
                                    await worker.disconnect()
                                    return
                                }
                            }
                        }
                    }
                }
            }
            if workersFailedEarly && !queue.isEmpty {
                // Incomplete crawl due to dropped worker(s): flush won't publish partial totals as complete.
                return
            }
        }
    }

    private func cancelFolderSizeCalculationAndWait() async {
        let task = folderSizeTask
        folderSizeTask = nil
        task?.cancel()
        if !folderSizeWorkerClients.isEmpty {
            let workers = folderSizeWorkerClients
            folderSizeWorkerClients.removeAll()
            for w in workers { await w.disconnect() }
        }
        await task?.value
        calculatingRemoteFolderPaths.removeAll()
    }

    // MARK: - Background Tasks & Resumable Search Index

    private func makeWorkerProfile(from profile: ConnectionProfile) -> ConnectionProfile {
        var workerProfile = profile
        if encodingOverride != .auto {
            workerProfile.preferredEncoding = encodingOverride
        } else if workerProfile.preferredEncoding == .auto && !diagnostics.isEncodingTentativeASCII {
            workerProfile.preferredEncoding = diagnostics.activeEncoding
        }
        return workerProfile
    }

    private static func isWorkerConnectionFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if FTPClientEngine.isConnectionDroppedError(error) { return true }
        guard let yErr = error as? YuanFTPError else { return false }
        switch yErr {
        case .authenticationFailed, .timeout, .connectionFailed:
            return true
        default:
            return false
        }
    }

    private static func isTransientIndexError(_ error: Error) -> Bool {
        if isWorkerConnectionFailure(error) { return true }
        guard let yErr = error as? YuanFTPError else { return false }
        switch yErr {
        case .protocolError(let code, _):
            if let code, (400...499).contains(code) { return true }
            return false
        case .ioError:
            return true
        default:
            return false
        }
    }

    private func cancelBackgroundScan() {
        if let task = backgroundScanTask {
            task.cancel()
            backgroundScanTask = nil
        }
        if !scanWorkerClients.isEmpty {
            let toClose = scanWorkerClients
            scanWorkerClients.removeAll()
            Task {
                for w in toClose { await w.disconnect() }
            }
        }
        isAutoScanning = false
    }

    private func cancelBackgroundScanAndWait() async {
        let task = backgroundScanTask
        backgroundScanTask = nil
        isAutoScanning = false
        task?.cancel()
        if !scanWorkerClients.isEmpty {
            let toClose = scanWorkerClients
            scanWorkerClients.removeAll()
            for w in toClose { await w.disconnect() }
        }
        await task?.value
    }

    private func pauseSharedClientIndexingIfNeeded() async {
        guard isBuildingRemoteIndex && !remoteIndexUsesDedicatedWorker else { return }
        await cancelRemoteIndexingAndWait()
        scheduleIdleIndexResumeIfNeeded()
    }

    private func pauseSharedClientIndexingSync() {
        guard isBuildingRemoteIndex && !remoteIndexUsesDedicatedWorker else { return }
        cancelRemoteIndexing()
        scheduleIdleIndexResumeIfNeeded()
    }

    private func cancelRemoteIndexing() {
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        remoteAutoIndexDebounceTask?.cancel()
        remoteAutoIndexDebounceTask = nil
        if let task = remoteIndexTask {
            task.cancel()
            remoteIndexTask = nil
        }
        if !indexWorkerClients.isEmpty {
            let workers = indexWorkerClients
            indexWorkerClients.removeAll()
            if let profile = activeProfile {
                let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
                WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: workers)
            } else {
                Task {
                    for w in workers {
                        await w.disconnect()
                    }
                }
            }
        }
        if let serverKey = activeProfile?.snapshotServerKey {
            WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
        }
        isBuildingRemoteIndex = false
        isProbingRemoteIndexWorkers = false
        isAutoBackgroundIndexing = false
        remoteIndexUsesDedicatedWorker = false
        remoteIndexActiveWorkers = 0
        remoteIndexPhase = 0
    }

    private func cancelRemoteIndexingAndWait() async {
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        autoIndexStartTask?.cancel()
        autoIndexStartTask = nil
        remoteAutoIndexDebounceTask?.cancel()
        remoteAutoIndexDebounceTask = nil
        let task = remoteIndexTask
        remoteIndexTask = nil
        task?.cancel()
        if !indexWorkerClients.isEmpty {
            let workers = indexWorkerClients
            indexWorkerClients.removeAll()
            for w in workers {
                await w.disconnect()
            }
        }
        await task?.value
        if let serverKey = activeProfile?.snapshotServerKey {
            WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
        }
        isBuildingRemoteIndex = false
        isProbingRemoteIndexWorkers = false
        isAutoBackgroundIndexing = false
        remoteIndexUsesDedicatedWorker = false
        remoteIndexActiveWorkers = 0
        remoteIndexPhase = 0
    }

    func stopRemoteIndexing() {
        userStoppedIndexingThisSession = true
        wasIndexingBeforeYield = false
        cancelRemoteIndexing()
    }

    func refreshRemoteIndexStats() {
        guard let profile = activeProfile else {
            remoteIndexDirectoryCount = 0
            remoteIndexItemCount = 0
            remoteIndexUpdatedAt = nil
            remoteIndexHasResumeCheckpoint = false
            remoteIndexPendingDirs = 0
            return
        }
        let serverKey = profile.snapshotServerKey
        if remoteIndexStore.isLoadedInMemory(serverKey: serverKey) {
            applyRemoteIndexStats(remoteIndexStore.stats(for: serverKey))
            return
        }
        statsRefreshTask?.cancel()
        let store = remoteIndexStore
        statsRefreshTask = Task { [weak self] in
            let st = await store.statsAsync(for: serverKey)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.activeProfile?.snapshotServerKey == serverKey else { return }
                self.statsRefreshTask = nil
                self.applyRemoteIndexStats(st)
                self.refreshCachedRemoteFolderSizes()
            }
        }
    }

    private func applyRemoteIndexStats(_ st: RemoteIndexStats) {
        remoteIndexDirectoryCount = st.directoryCount
        remoteIndexItemCount = st.itemCount
        remoteIndexUpdatedAt = st.updatedAt
        remoteIndexHasResumeCheckpoint = st.hasResumableCheckpoint
        remoteIndexPendingDirs = st.pendingDirectoryCount
        remoteIndexCompleted = st.isCompleted
        if !isBuildingRemoteIndex {
            if st.isCompleted {
                remoteIndexProgress = 1.0
            } else if st.hasResumableCheckpoint {
                let ratio = Double(st.directoryCount) / Double(max(1, st.directoryCount + st.pendingDirectoryCount))
                remoteIndexProgress = max(0.05, min(0.95, ratio))
            }
        }
    }

    func onGlobalRemoteSearchQueryChanged() {
        remoteAutoIndexDebounceTask?.cancel()
        remoteAutoIndexDebounceTask = nil

        guard isConnected, canListDirectory, let profile = activeProfile else {
            globalRemoteSearchResults = []
            return
        }
        let q = globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            globalRemoteSearchTask?.cancel()
            globalRemoteSearchResults = []
            return
        }
        scheduleGlobalRemoteSearchEvaluation(debounceMs: 60)
        let normCurrent = ListingParser.normalizeRemotePath(remotePath)
        let currentChildren = remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
        activeIndexQueue?.promoteSubtree(normCurrent, directChildDirs: currentChildren)
        if hasActiveRemoteIndexTask || userStoppedIndexingThisSession { return }
        let serverKey = profile.snapshotServerKey
        if let owner = WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey), owner.id != id {
            applyExternalRemoteIndexState(from: owner)
            return
        }
        let allKey = "\(serverKey)|__ALL__"
        let currentKey = "\(serverKey)|\(normCurrent)"

        if remoteIndexCompleted || completedIndexScopes.contains(allKey) {
            remoteIndexCompleted = true
            remoteIndexProgress = 1.0
            let staleSec = remoteIndexUpdatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if staleSec > 30 {
                remoteAutoIndexDebounceTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, !Task.isCancelled, self.isConnected, !self.hasActiveRemoteIndexTask, !self.userStoppedIndexingThisSession else { return }
                    self.buildRemoteSearchIndex(
                        priorityRoot: normCurrent,
                        includeGlobalRest: true,
                        resumeIfAvailable: false,
                        forceRestart: false,
                        isAutoBackground: true,
                        isSilentRefresh: true
                    )
                }
            }
            return
        }
        if completedIndexScopes.contains(currentKey) && !remoteIndexHasResumeCheckpoint {
            return
        }

        let capturedRoot = normCurrent
        let hasResume = remoteIndexHasResumeCheckpoint
        remoteAutoIndexDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, self.isConnected, !self.userStoppedIndexingThisSession else { return }
            let stillNonEmpty = !self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard stillNonEmpty, !self.hasActiveRemoteIndexTask else { return }
            if hasResume {
                self.buildRemoteSearchIndex(resumeIfAvailable: true, forceRestart: false, isAutoBackground: false)
            } else {
                self.buildRemoteSearchIndex(priorityRoot: capturedRoot, includeGlobalRest: true, resumeIfAvailable: true, forceRestart: false, isAutoBackground: false)
            }
        }
    }

    func buildRemoteSearchIndex(
        priorityRoot: String? = nil,
        includeGlobalRest: Bool = true,
        resumeIfAvailable: Bool = true,
        forceRestart: Bool = false,
        isAutoBackground: Bool = false,
        isSilentRefresh: Bool = false
    ) {
        guard isConnected, canListDirectory, let mainClient = client, let profile = activeProfile else { return }
        let serverKey = profile.snapshotServerKey
        if !forceRestart {
            if !WorkspaceRegistry.shared.claimRemoteIndexOwnership(serverKey: serverKey, sessionID: id) {
                if let owner = WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey) {
                    applyExternalRemoteIndexState(from: owner)
                }
                return
            }
        } else if let owner = WorkspaceRegistry.shared.activeIndexOwnerPane(forServerKey: serverKey), owner.id != id {
            owner.stopRemoteIndexing()
            _ = WorkspaceRegistry.shared.claimRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
        } else {
            _ = WorkspaceRegistry.shared.claimRemoteIndexOwnership(serverKey: serverKey, sessionID: id)
        }

        userStoppedIndexingThisSession = false
        idleIndexResumeTask?.cancel()
        idleIndexResumeTask = nil
        cancelRemoteIndexing()
        _ = WorkspaceRegistry.shared.claimRemoteIndexOwnership(serverKey: serverKey, sessionID: id)

        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds
        let scanDepthCap = settings.subfolderScanDepth
        let enableSnapshots = settings.enableDirectorySnapshots
        let defaultStartRoot = ListingParser.normalizeRemotePath(priorityRoot ?? remotePath)

        if forceRestart {
            let prefix = "\(serverKey)|"
            completedIndexScopes = completedIndexScopes.filter { !$0.hasPrefix(prefix) }
            sessionFreshDirs.removeAll()
            remoteIndexStore.saveCheckpoint(nil, for: serverKey, persist: false)
            remoteIndexStore.saveCheckpointAsync(nil, for: serverKey, debounceSeconds: 0.3)
        }

        let chosenMode = settings.remoteIndexConcurrencyMode
        let manualCount = settings.remoteIndexManualConcurrency

        if !isSilentRefresh {
            isBuildingRemoteIndex = true
            remoteIndexCompleted = false
            remoteIndexPhase = 1
            remoteIndexProgress = max(0.02, remoteIndexProgress)
            remoteIndexCurrentPath = defaultStartRoot
        }
        isAutoBackgroundIndexing = isAutoBackground
        remoteIndexUsesDedicatedWorker = false
        remoteIndexUsesSharedSingleChannel = false
        remoteIndexIsS3BulkMode = false
        remoteIndexServerLimited = false
        remoteIndexServerLimitNote = ""
        remoteIndexConcurrencyModeActive = chosenMode
        remoteIndexRequestedWorkers = (chosenMode == .autoMaximize)
            ? AppSettings.autoMaximizeWorkerCeiling
            : max(1, min(AppSettings.maxManualIndexConcurrency, manualCount))
        remoteIndexActiveWorkers = 0

        remoteIndexGeneration &+= 1
        let myIndexGen = remoteIndexGeneration
        remoteIndexTask = Task { [weak self] in
            guard let self else { return }

            // Load lightweight checkpoint metadata & bulk YRI2 cache OFF @MainActor so UI never stalls.
            let loadedState = await Task.detached(priority: .utility) { [store = self.remoteIndexStore] () -> (RemoteIndexCheckpoint?, Bool) in
                var cp: RemoteIndexCheckpoint?
                var upgraded = false
                if !isSilentRefresh && resumeIfAvailable && !forceRestart,
                   let found = store.loadCheckpoint(for: serverKey),
                   !found.isCompleted {
                    cp = found
                    upgraded = (found.schemaVersion ?? 1) < RemoteSearchIndexStore.currentCheckpointVersion
                }
                return (cp, upgraded)
            }.value
            await self.remoteIndexStore.preloadAsync(serverKey: serverKey)

            guard !Task.isCancelled, self.isConnected, self.remoteIndexGeneration == myIndexGen else {
                if self.remoteIndexGeneration == myIndexGen {
                    WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: self.id)
                    if !isSilentRefresh { self.isBuildingRemoteIndex = false }
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexTask = nil
                }
                return
            }

            let restoredCP = loadedState.0
            let upgradedFromTruncatedV1 = loadedState.1
            let startRoot = restoredCP?.priorityRoot ?? defaultStartRoot
            let resetQueuesForV1Upgrade = upgradedFromTruncatedV1
                && (restoredCP?.phase1Queue.isEmpty ?? true)
                && (restoredCP?.phase2Queue.isEmpty ?? true)

            let startPhase = (isSilentRefresh || resetQueuesForV1Upgrade) ? 1 : (restoredCP?.phase ?? 1)
            let initialP1Queue = (isSilentRefresh || resetQueuesForV1Upgrade)
                ? [RemoteIndexQueueItem(path: startRoot, depth: 0)]
                : (restoredCP?.phase1Queue ?? [RemoteIndexQueueItem(path: startRoot, depth: 0)])
            let initialP2Queue = (isSilentRefresh || resetQueuesForV1Upgrade) ? [] : (restoredCP?.phase2Queue ?? [])
            let initialVisited = (isSilentRefresh || resetQueuesForV1Upgrade) ? Set<String>() : Set(restoredCP?.visitedDirs ?? [])
            let initialP2Seen = (isSilentRefresh || resetQueuesForV1Upgrade) ? Set<String>() : Set(restoredCP?.phase2SeenDirs ?? [])
            let initialP1Done = (isSilentRefresh || resetQueuesForV1Upgrade) ? 0 : (restoredCP?.phase1Done ?? 0)
            let initialP2Done = (isSilentRefresh || resetQueuesForV1Upgrade) ? 0 : (restoredCP?.phase2Done ?? 0)

            if !isSilentRefresh {
                if let restoredCP {
                    let rem = initialP1Queue.count + initialP2Queue.count
                    if resetQueuesForV1Upgrade {
                        self.workspace?.appendLog(.info, "检测到旧版截断索引，正在保留缓存并自动补全扫描")
                    } else {
                        self.workspace?.appendLog(.info, "从缓存断点继续后台索引（已索引 \(restoredCP.visitedDirs.count) 目录，剩余 \(rem) 待扫）")
                    }
                } else if isAutoBackground {
                    self.workspace?.appendLog(.info, "已在后台启动全站文件索引与文件夹大小计算")
                }
                self.remoteIndexPhase = startPhase
                self.remoteIndexProgress = restoredCP != nil ? max(0.05, self.remoteIndexProgress) : 0.02
                self.remoteIndexPhaseDoneDirs = startPhase == 2 ? initialP2Done : initialP1Done
                self.remoteIndexPhaseTotalDirs = max(1, (startPhase == 2 ? initialP2Done + initialP2Queue.count : initialP1Done + initialP1Queue.count))
                self.remoteIndexCurrentPath = (startPhase == 2 ? initialP2Queue.first?.path : initialP1Queue.first?.path) ?? startRoot
            }

            // Fast bulk flat ListObjectsV2 path for S3 (1,000 objects per HTTP request).
            if let s3Client = mainClient as? S3ClientEngine {
                self.remoteIndexUsesDedicatedWorker = true
                self.remoteIndexIsS3BulkMode = true
                self.remoteIndexActiveWorkers = 1
                self.remoteIndexServerLimited = false
                self.remoteIndexServerLimitNote = ""
                let indexStore = self.remoteIndexStore
                do {
                    _ = try await s3Client.crawlAllForIndex(startPrefix: "/") { [weak self] grouped in
                        var changedAny = false
                        for (dirPath, items) in grouped {
                            let c = indexStore.updateDirectory(serverKey: serverKey, dirPath: dirPath, items: items, persist: false)
                            if c { changedAny = true }
                        }
                        if changedAny {
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.refreshRemoteIndexStats()
                                self.refreshCachedRemoteFolderSizes()
                                self.remoteIndexRevision &+= 1
                            }
                        }
                    }
                    guard !Task.isCancelled, self.isConnected else { return }
                    let cp = RemoteIndexCheckpoint(
                        schemaVersion: RemoteSearchIndexStore.currentCheckpointVersion,
                        priorityRoot: startRoot,
                        phase: 2,
                        phase1Queue: [],
                        phase2Queue: [],
                        visitedDirs: [],
                        phase2SeenDirs: [],
                        phase1Done: 0,
                        phase2Done: 0,
                        isCompleted: true
                    )
                    self.remoteIndexStore.saveCheckpointAsync(cp, for: serverKey, debounceSeconds: 0.3)
                    self.remoteIndexStore.flushAsync(serverKey: serverKey, debounceSeconds: 1.5)
                    self.completedIndexScopes.insert("\(serverKey)|__ALL__")
                    self.remoteIndexProgress = 1.0
                    self.remoteIndexCompleted = true
                    self.remoteIndexHasResumeCheckpoint = false
                    self.remoteIndexPendingDirs = 0
                    self.remoteIndexCurrentPath = ""
                    self.refreshRemoteIndexStats()
                    self.refreshCachedRemoteFolderSizes()
                    self.remoteIndexRevision &+= 1
                    self.isBuildingRemoteIndex = false
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexUsesDedicatedWorker = false
                    self.remoteIndexIsS3BulkMode = false
                    self.remoteIndexActiveWorkers = 0
                    self.remoteIndexPhase = 0
                    self.remoteIndexTask = nil
                    WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: self.id)
                    WorkspaceRegistry.shared.syncRemoteIndexStateToSiblingPanes(serverKey: serverKey, from: self)
                    if !self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.scheduleGlobalRemoteSearchEvaluation(debounceMs: 60)
                    }
                    return
                } catch {
                    self.remoteIndexIsS3BulkMode = false
                    if Task.isCancelled { return }
                    // Fall through to normal directory crawler if bulk listing fails.
                }
            }

            let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? serverKey
            await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
            let allowedWorkers = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                forHostKey: hostKey,
                requested: self.remoteIndexRequestedWorkers,
                isFTPFamily: profile.protocolType.isFTPFamily
            )
            let workerSeed = await mainClient.exportWorkerSeed()
            let probe: RemoteIndexProbeOutcome
            if allowedWorkers == 0 {
                probe = RemoteIndexProbeOutcome(
                    workers: [],
                    mode: chosenMode,
                    requestedWorkers: self.remoteIndexRequestedWorkers,
                    effectiveWorkers: 1,
                    serverLimited: true,
                    usesSharedSingleChannel: true,
                    hitSessionLimit: true
                )
            } else {
                self.isProbingRemoteIndexWorkers = true
                probe = await RemoteIndexWorkerPoolProber.acquireWorkers(
                    mode: chosenMode,
                    manualCount: manualCount,
                    workerProfile: workerProfile,
                    secret: secret,
                    seed: workerSeed,
                    baseTimeoutSeconds: timeoutSec,
                    maxAllowedWorkers: allowedWorkers,
                    isCancelled: { [weak self] in
                        await MainActor.run { [weak self] in
                            guard let self else { return true }
                            return !self.isConnected
                        }
                    },
                    onWorkerConnected: { [weak self] list in
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.indexWorkerClients = list
                            self.remoteIndexUsesDedicatedWorker = true
                            self.remoteIndexActiveWorkers = list.count
                        }
                    }
                )
                self.isProbingRemoteIndexWorkers = false
                if probe.hitSessionLimit {
                    WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey, extraConnectingWorkers: 0)
                    self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                }
            }
            let dedicatedWorkers = probe.workers

            if Task.isCancelled || !self.isConnected {
                for w in dedicatedWorkers { await w.disconnect() }
                if self.remoteIndexGeneration == myIndexGen {
                    self.indexWorkerClients.removeAll()
                    if !isSilentRefresh {
                        self.isBuildingRemoteIndex = false
                    }
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexUsesDedicatedWorker = false
                    self.remoteIndexActiveWorkers = 0
                    self.remoteIndexPhase = 0
                    self.remoteIndexTask = nil
                }
                return
            }

            self.remoteIndexConcurrencyModeActive = probe.mode
            self.remoteIndexRequestedWorkers = probe.requestedWorkers
            self.remoteIndexServerLimited = probe.serverLimited
            self.remoteIndexUsesSharedSingleChannel = probe.usesSharedSingleChannel
            self.remoteIndexActiveWorkers = probe.effectiveWorkers
            self.updateRemoteIndexLimitNote()

            if !isSilentRefresh {
                if !self.remoteIndexServerLimitNote.isEmpty {
                    self.workspace?.appendLog(.info, self.remoteIndexServerLimitNote)
                } else {
                    let modeLabel = (probe.mode == .autoMaximize) ? "自动最大化" : "手动设置"
                    self.workspace?.appendLog(.info, "远程索引已启动（\(modeLabel)：\(probe.effectiveWorkers) 路并发连接）")
                }
            }

            if dedicatedWorkers.isEmpty {
                if isAutoBackground && (CFAbsoluteTimeGetCurrent() - self.lastForegroundActivityAt < 8.0) {
                    if !isSilentRefresh {
                        self.isBuildingRemoteIndex = false
                    }
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexUsesDedicatedWorker = false
                    self.remoteIndexActiveWorkers = 0
                    self.remoteIndexPhase = 0
                    self.remoteIndexTask = nil
                    self.scheduleIdleIndexResumeIfNeeded(delayMs: 8000)
                    return
                }
                if let bgScan = self.backgroundScanTask {
                    await bgScan.value
                }
                guard !Task.isCancelled, self.isConnected else {
                    if !isSilentRefresh {
                        self.isBuildingRemoteIndex = false
                    }
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexUsesDedicatedWorker = false
                    self.remoteIndexActiveWorkers = 0
                    self.remoteIndexPhase = 0
                    self.remoteIndexTask = nil
                    return
                }
                self.remoteIndexUsesDedicatedWorker = false
                self.remoteIndexActiveWorkers = 1
            }

            let maxDepth = 32
            let maxTotalDirs = 250_000
            let hasPhase2 = includeGlobalRest && startRoot != "/"
            let skippedDirNames: Set<String> = [".git"]
            let deferredDirNames: Set<String> = [
                "node_modules", "__pycache__", ".venv", "venv", "DerivedData", ".build", "Pods"
            ]
            func shouldDeferDir(name: String, depth: Int) -> Bool {
                if deferredDirNames.contains(name) { return true }
                if depth >= 3 && (name.contains("作业") || name.contains("实验报告") || name.contains("提交")) {
                    return true
                }
                return false
            }

            let liveQ = LiveRemoteIndexQueue(
                phase: startPhase,
                p1Queue: initialP1Queue,
                p2Queue: initialP2Queue,
                visited: initialVisited,
                p2Seen: initialP2Seen
            )
            self.activeIndexQueue = liveQ
            var p1Done = initialP1Done
            var p2Done = initialP2Done
            var phase2RootListed = false
            var totalScanned = liveQ.visited.count
            var lastFlushScanned = totalScanned
            var lastUIUpdate = CFAbsoluteTimeGetCurrent()
            var lastSizeRefresh = CFAbsoluteTimeGetCurrent()
            var finishedCleanly = false
            var hitHardCap = false
            var anyDirFailed = false
            var anySilentChange = false
            var dirRetryCounts: [String: Int] = [:]
            let indexStore = self.remoteIndexStore

            var checkpoint = RemoteIndexCheckpoint(
                schemaVersion: RemoteSearchIndexStore.currentCheckpointVersion,
                priorityRoot: startRoot,
                phase: liveQ.currentPhase,
                phase1Queue: liveQ.p1Queue + liveQ.p1Deferred,
                phase2Queue: liveQ.p2Queue + liveQ.p2Deferred,
                visitedDirs: Array(liveQ.visited),
                phase2SeenDirs: Array(liveQ.p2Seen),
                phase1Done: p1Done,
                phase2Done: p2Done,
                isCompleted: isSilentRefresh
            )

            @MainActor func syncCheckpoint(flushNow: Bool, asyncFlush: Bool = false) {
                if isSilentRefresh && !finishedCleanly { return }
                checkpoint.schemaVersion = RemoteSearchIndexStore.currentCheckpointVersion
                checkpoint.phase = liveQ.currentPhase
                if finishedCleanly {
                    checkpoint.phase1Queue = []
                    checkpoint.phase2Queue = []
                    checkpoint.visitedDirs = []
                    checkpoint.phase2SeenDirs = []
                } else {
                    checkpoint.phase1Queue = liveQ.p1Queue + liveQ.p1Deferred
                    checkpoint.phase2Queue = liveQ.p2Queue + liveQ.p2Deferred
                    checkpoint.visitedDirs = Array(liveQ.visited)
                    checkpoint.phase2SeenDirs = Array(liveQ.p2Seen)
                }
                checkpoint.phase1Done = p1Done
                checkpoint.phase2Done = p2Done
                checkpoint.isCompleted = finishedCleanly
                if flushNow || finishedCleanly {
                    self.remoteIndexStore.saveCheckpoint(checkpoint, for: serverKey, persist: false)
                    self.remoteIndexStore.saveCheckpointAsync(checkpoint, for: serverKey, debounceSeconds: 0.3)
                    self.remoteIndexStore.flushAsync(serverKey: serverKey, debounceSeconds: 1.5)
                } else if asyncFlush {
                    self.remoteIndexStore.saveCheckpointAsync(checkpoint, for: serverKey, debounceSeconds: 6.0)
                    self.remoteIndexStore.flushAsync(serverKey: serverKey, debounceSeconds: 20.0)
                } else {
                    self.remoteIndexStore.saveCheckpoint(checkpoint, for: serverKey, persist: false)
                }
            }

            defer {
                if self.activeIndexQueue === liveQ {
                    self.activeIndexQueue = nil
                }
                syncCheckpoint(flushNow: false, asyncFlush: true)
                self.snapshotStore.flushAsync()
                self.refreshRemoteIndexStats()
                if !isSilentRefresh || anySilentChange {
                    let visibleDirs = self.remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
                    if !visibleDirs.isEmpty {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let sizes = await indexStore.visibleFolderSizesAsync(serverKey: serverKey, dirPaths: visibleDirs)
                            if self.isConnected {
                                self.applyVisibleFolderSizes(from: sizes)
                                self.remoteIndexRevision &+= 1
                            }
                        }
                    }
                }
                var seenWorkers = Set<ObjectIdentifier>()
                var toClose: [any RemoteClient] = []
                for w in dedicatedWorkers {
                    if seenWorkers.insert(ObjectIdentifier(w as AnyObject)).inserted {
                        toClose.append(w)
                    }
                }
                if self.remoteIndexGeneration == myIndexGen {
                    for w in self.indexWorkerClients {
                        if seenWorkers.insert(ObjectIdentifier(w as AnyObject)).inserted {
                            toClose.append(w)
                        }
                    }
                    self.indexWorkerClients.removeAll()
                }
                if !toClose.isEmpty {
                    WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: toClose)
                }
                if self.remoteIndexGeneration == myIndexGen {
                    if !isSilentRefresh {
                        self.isBuildingRemoteIndex = false
                    }
                    self.isProbingRemoteIndexWorkers = false
                    self.isAutoBackgroundIndexing = false
                    self.remoteIndexUsesDedicatedWorker = false
                    self.remoteIndexIsS3BulkMode = false
                    self.remoteIndexActiveWorkers = 0
                    self.remoteIndexPhase = 0
                    self.remoteIndexTask = nil
                    WorkspaceRegistry.shared.releaseRemoteIndexOwnership(serverKey: serverKey, sessionID: self.id)
                    WorkspaceRegistry.shared.syncRemoteIndexStateToSiblingPanes(serverKey: serverKey, from: self)
                    if !self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.scheduleGlobalRemoteSearchEvaluation(debounceMs: 60)
                    }
                }
            }

            @MainActor func maybePublishProgress(currentPath: String, force: Bool = false) {
                let now = CFAbsoluteTimeGetCurrent()
                if !isSilentRefresh && (force || now - lastUIUpdate >= 0.25) {
                    lastUIUpdate = now
                    let nextProgress: Double
                    let nextDone: Int
                    let nextTotal: Int
                    if liveQ.currentPhase == 1 {
                        nextTotal = max(1, p1Done + liveQ.p1Queue.count + liveQ.p1Deferred.count + liveQ.inFlightP1.count)
                        nextDone = p1Done
                        let p1Ratio = Double(p1Done) / Double(nextTotal)
                        nextProgress = hasPhase2 ? (0.02 + p1Ratio * 0.63) : (0.02 + p1Ratio * 0.96)
                    } else {
                        nextTotal = max(1, p2Done + liveQ.p2Queue.count + liveQ.p2Deferred.count + liveQ.inFlightP2.count)
                        nextDone = p2Done
                        let p2Ratio = Double(p2Done) / Double(nextTotal)
                        nextProgress = 0.65 + p2Ratio * 0.33
                    }
                    if self.workspace?.showRemoteGlobalSearch == true || force {
                        self.remoteIndexCurrentPath = currentPath
                        self.remoteIndexPhaseDoneDirs = nextDone
                        self.remoteIndexPhaseTotalDirs = nextTotal
                        self.remoteIndexProgress = nextProgress
                        self.remoteIndexRevision &+= 1
                        self.refreshRemoteIndexStats()
                        if !self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                            (force || now - self.lastLiveSearchDuringIndexAt >= 1.2) {
                            self.scheduleGlobalRemoteSearchEvaluation(debounceMs: 80)
                        }
                    } else if Int((nextProgress * 100).rounded()) != Int((self.remoteIndexProgress * 100).rounded()) {
                        self.remoteIndexProgress = nextProgress
                    }
                    WorkspaceRegistry.shared.syncRemoteIndexStateToSiblingPanes(serverKey: serverKey, from: self)
                }
                if (!isSilentRefresh || anySilentChange) && now - lastSizeRefresh >= 2.0 && !self.isRefreshingFolderSizes {
                    let visibleDirs = self.remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
                    if !visibleDirs.isEmpty {
                        lastSizeRefresh = now
                        self.isRefreshingFolderSizes = true
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let sizes = await indexStore.visibleFolderSizesAsync(serverKey: serverKey, dirPaths: visibleDirs)
                            self.isRefreshingFolderSizes = false
                            if self.isConnected && self.activeProfile?.snapshotServerKey == serverKey {
                                self.applyVisibleFolderSizes(from: sizes)
                                if isSilentRefresh {
                                    self.remoteIndexRevision &+= 1
                                    self.refreshRemoteIndexStats()
                                }
                            }
                        }
                    }
                }
                if totalScanned - lastFlushScanned >= 500 {
                    lastFlushScanned = totalScanned
                    syncCheckpoint(flushNow: false, asyncFlush: true)
                }
            }

            @MainActor func recordSnapshotIfWithinDepth(dirPath: String, items: [RemoteItem], depth: Int) {
                guard enableSnapshots else { return }
                let normDir = ListingParser.normalizeRemotePath(dirPath)
                let isUnderSub = self.isPathUnderSubscribedFolder(normDir)
                guard isUnderSub || (depth >= 1 && depth <= scanDepthCap) else { return }
                if isUnderSub {
                    let diff = self.snapshotStore.inspectSubscribedDiff(
                        serverKey: serverKey,
                        path: normDir,
                        items: items,
                        persistFirstBaseline: false
                    )
                    if diff.hasChanges {
                        var cursor = normDir
                        while true {
                            if self.folderUpdateCounts[cursor, default: 0] < diff.totalChangeCount {
                                self.folderUpdateCounts[cursor] = diff.totalChangeCount
                            }
                            if cursor == "/" { break }
                            let parent = ListingParser.parentRemotePath(of: cursor)
                            if parent == cursor { break }
                            cursor = parent
                        }
                    }
                } else {
                    let diff = self.snapshotStore.recordAndDiff(serverKey: serverKey, path: normDir, items: items, persist: false)
                    if diff.hasChanges && ListingParser.normalizeRemotePath(self.remotePath) == startRoot {
                        var cursor = normDir
                        while cursor != startRoot {
                            self.folderUpdateCounts[cursor, default: 0] += diff.totalChangeCount
                            let parent = ListingParser.parentRemotePath(of: cursor)
                            if parent == cursor { break }
                            cursor = parent
                        }
                    }
                }
            }

            // Keep `mainClient` 100% exclusive to foreground browsing whenever dedicated workers exist.
            let isSharedMainChannel = dedicatedWorkers.isEmpty
            let workerSlots: [any RemoteClient] = !isSharedMainChannel ? dedicatedWorkers : [mainClient]

            await withTaskGroup(of: Void.self) { group in
                for initialWorker in workerSlots {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        var worker: any RemoteClient = initialWorker
                        while !Task.isCancelled && self.isConnected {
                            if isSharedMainChannel {
                                guard await self.waitUntilForegroundIdle(cooldown: 10.0) else { return }
                            } else if profile.protocolType.isFTPFamily || self.remoteIndexServerLimited {
                                guard await self.waitUntilForegroundIdle(cooldown: 2.0) else { return }
                            } else {
                                guard await self.waitUntilForegroundIdle(cooldown: 0.0) else { return }
                            }
                            if totalScanned >= maxTotalDirs {
                                hitHardCap = true
                                break
                            }

                            if liveQ.currentPhase == 1 {
                                let popped: RemoteIndexQueueItem?
                                if !liveQ.p1Queue.isEmpty {
                                    popped = liveQ.p1Queue.removeFirst()
                                } else if !liveQ.p1Deferred.isEmpty {
                                    popped = liveQ.p1Deferred.removeFirst()
                                } else {
                                    popped = nil
                                }

                                guard let current = popped else {
                                    if !liveQ.inFlightP1.isEmpty {
                                        try? await Task.sleep(for: .milliseconds(20))
                                        continue
                                    }
                                    self.completedIndexScopes.insert("\(serverKey)|\(startRoot)")
                                    if hasPhase2 {
                                        liveQ.currentPhase = 2
                                        if !isSilentRefresh { self.remoteIndexPhase = 2 }
                                        if liveQ.p2Queue.isEmpty && liveQ.p2Deferred.isEmpty && !liveQ.p2Seen.contains("/") {
                                            liveQ.p2Queue = [RemoteIndexQueueItem(path: "/", depth: 0)]
                                        }
                                        syncCheckpoint(flushNow: false, asyncFlush: true)
                                        continue
                                    } else {
                                        break
                                    }
                                }

                                let normPath = ListingParser.normalizeRemotePath(current.path)
                                guard liveQ.visited.insert(normPath).inserted else { continue }

                                if !forceRestart && !isSilentRefresh,
                                   let freshAt = self.sessionFreshDirs[normPath],
                                   CFAbsoluteTimeGetCurrent() - freshAt < 300,
                                   let cached = indexStore.cachedItems(serverKey: serverKey, dirPath: normPath) {
                                    p1Done += 1
                                    totalScanned += 1
                                    if current.depth < maxDepth {
                                        for item in cached where item.isDirectory && !item.isSymlink {
                                            if skippedDirNames.contains(item.name) { continue }
                                            let child = ListingParser.normalizeRemotePath(item.path)
                                            if !liveQ.visited.contains(child) {
                                                let entry = RemoteIndexQueueItem(path: child, depth: current.depth + 1)
                                                if shouldDeferDir(name: item.name, depth: current.depth + 1) {
                                                    liveQ.p1Deferred.append(entry)
                                                } else {
                                                    liveQ.p1Queue.append(entry)
                                                }
                                            }
                                        }
                                    }
                                    maybePublishProgress(currentPath: normPath)
                                    continue
                                }

                                liveQ.inFlightP1.insert(normPath)
                                maybePublishProgress(currentPath: normPath)

                                do {
                                    let res: DirectoryListingResult
                                    if isSharedMainChannel {
                                        res = try await worker.listDirectoryForSharedIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                    } else {
                                        res = try await worker.listDirectoryForIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                    }
                                    liveQ.inFlightP1.remove(normPath)
                                    if Task.isCancelled || !self.isConnected {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p1Queue.insert(current, at: 0)
                                        return
                                    }
                                    self.sessionFreshDirs[ListingParser.normalizeRemotePath(res.path)] = CFAbsoluteTimeGetCurrent()
                                    let resPath = res.path
                                    let resItems = res.items
                                    let changed = await Task.detached(priority: .utility) {
                                        indexStore.updateDirectory(serverKey: serverKey, dirPath: resPath, items: resItems, persist: false)
                                    }.value
                                    if changed { anySilentChange = true }
                                    recordSnapshotIfWithinDepth(dirPath: resPath, items: resItems, depth: current.depth)
                                    p1Done += 1
                                    totalScanned += 1

                                    if current.depth < maxDepth {
                                        for item in resItems where item.isDirectory && !item.isSymlink {
                                            if skippedDirNames.contains(item.name) { continue }
                                            let child = ListingParser.normalizeRemotePath(item.path)
                                            if !liveQ.visited.contains(child) {
                                                let entry = RemoteIndexQueueItem(path: child, depth: current.depth + 1)
                                                if shouldDeferDir(name: item.name, depth: current.depth + 1) {
                                                    liveQ.p1Deferred.append(entry)
                                                } else {
                                                    liveQ.p1Queue.append(entry)
                                                }
                                            }
                                        }
                                    }
                                    maybePublishProgress(currentPath: normPath)
                                    if isSharedMainChannel {
                                        try? await Task.sleep(for: .milliseconds(15))
                                    }
                                } catch {
                                    liveQ.inFlightP1.remove(normPath)
                                    if Task.isCancelled || !self.isConnected {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p1Queue.insert(current, at: 0)
                                        return
                                    }
                                    if error is CancellationError && isSharedMainChannel {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p1Queue.insert(current, at: 0)
                                        continue
                                    }
                                    if Self.isTransientIndexError(error) {
                                        let tries = (dirRetryCounts[normPath] ?? 0) + 1
                                        dirRetryCounts[normPath] = tries
                                        if tries <= 2 {
                                            liveQ.visited.remove(normPath)
                                            liveQ.p1Queue.insert(current, at: 0)
                                            try? await Task.sleep(for: .milliseconds(250))
                                            continue
                                        }
                                    }
                                    if !dedicatedWorkers.isEmpty && Self.isWorkerConnectionFailure(error) {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p1Queue.insert(current, at: 0)
                                        if self.indexWorkerClients.count > 1 {
                                            self.indexWorkerClients.removeAll { ($0 as AnyObject) === (worker as AnyObject) }
                                            self.remoteIndexActiveWorkers = max(1, self.indexWorkerClients.count)
                                            self.remoteIndexServerLimited = true
                                            self.updateRemoteIndexLimitNote()
                                            await worker.disconnect()
                                            maybePublishProgress(currentPath: normPath)
                                            return
                                        }
                                        self.indexWorkerClients.removeAll { ($0 as AnyObject) === (worker as AnyObject) }
                                        self.remoteIndexActiveWorkers = max(0, self.indexWorkerClients.count)
                                        await worker.disconnect()
                                        try? await Task.sleep(for: .milliseconds(250))
                                        if !Task.isCancelled && self.isConnected &&
                                            WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                                                forHostKey: hostKey,
                                                requested: 1,
                                                isFTPFamily: profile.protocolType.isFTPFamily
                                            ) >= 1 {
                                            let probeTimeout = timeoutSec <= 5 ? max(3, timeoutSec) : max(10, timeoutSec)
                                            let fresh = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                                            let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: fresh)
                                            let ok: Bool
                                            do {
                                                _ = try await fresh.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                                                ok = true
                                            } catch {
                                                if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                                                    WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                                                    self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                                                }
                                                ok = false
                                            }
                                            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                                            if ok && !Task.isCancelled && self.isConnected {
                                                worker = fresh
                                                self.indexWorkerClients = [fresh]
                                                self.remoteIndexActiveWorkers = 1
                                                continue
                                            } else {
                                                await fresh.disconnect()
                                            }
                                        }
                                        maybePublishProgress(currentPath: normPath)
                                        return
                                    }
                                    p1Done += 1
                                    anyDirFailed = true
                                    if !isSilentRefresh {
                                        self.workspace?.appendLog(.error, "索引目录 \(normPath) 失败：\(error.localizedDescription)")
                                    }
                                    maybePublishProgress(currentPath: normPath)
                                }
                            } else {
                                let popped: RemoteIndexQueueItem?
                                if !liveQ.p2Queue.isEmpty {
                                    popped = liveQ.p2Queue.removeFirst()
                                } else if !liveQ.p2Deferred.isEmpty {
                                    popped = liveQ.p2Deferred.removeFirst()
                                } else {
                                    popped = nil
                                }

                                guard let current = popped else {
                                    if !liveQ.inFlightP2.isEmpty {
                                        try? await Task.sleep(for: .milliseconds(20))
                                        continue
                                    }
                                    break
                                }

                                let normPath = ListingParser.normalizeRemotePath(current.path)
                                guard liveQ.p2Seen.insert(normPath).inserted else { continue }

                                if liveQ.visited.contains(normPath) {
                                    if normPath == "/" && !phase2RootListed {
                                        phase2RootListed = true
                                        if let cachedRoot = indexStore.cachedItems(serverKey: serverKey, dirPath: "/"),
                                           let freshAt = self.sessionFreshDirs["/"],
                                           CFAbsoluteTimeGetCurrent() - freshAt < 300 {
                                            for item in cachedRoot where item.isDirectory && !item.isSymlink {
                                                if skippedDirNames.contains(item.name) { continue }
                                                let child = ListingParser.normalizeRemotePath(item.path)
                                                if !liveQ.visited.contains(child) && !liveQ.p2Seen.contains(child) {
                                                    let entry = RemoteIndexQueueItem(path: child, depth: 1)
                                                    if shouldDeferDir(name: item.name, depth: 1) { liveQ.p2Deferred.append(entry) } else { liveQ.p2Queue.append(entry) }
                                                }
                                            }
                                            continue
                                        }
                                        liveQ.inFlightP2.insert(normPath)
                                        do {
                                            let rootRes: DirectoryListingResult
                                            if isSharedMainChannel {
                                                rootRes = try await worker.listDirectoryForSharedIndex(path: "/", encodingOverride: encOverride) { _, _ in }
                                            } else {
                                                rootRes = try await worker.listDirectoryForIndex(path: "/", encodingOverride: encOverride) { _, _ in }
                                            }
                                            liveQ.inFlightP2.remove(normPath)
                                            if Task.isCancelled || !self.isConnected {
                                                liveQ.p2Seen.remove(normPath)
                                                phase2RootListed = false
                                                liveQ.p2Queue.insert(current, at: 0)
                                                return
                                            }
                                            self.sessionFreshDirs["/"] = CFAbsoluteTimeGetCurrent()
                                            let rItems = rootRes.items
                                            let changed = await Task.detached(priority: .utility) {
                                                indexStore.updateDirectory(serverKey: serverKey, dirPath: "/", items: rItems, persist: false)
                                            }.value
                                            if changed { anySilentChange = true }
                                            for item in rItems where item.isDirectory && !item.isSymlink {
                                                if skippedDirNames.contains(item.name) { continue }
                                                let child = ListingParser.normalizeRemotePath(item.path)
                                                if !liveQ.visited.contains(child) && !liveQ.p2Seen.contains(child) {
                                                    let entry = RemoteIndexQueueItem(path: child, depth: 1)
                                                    if shouldDeferDir(name: item.name, depth: 1) {
                                                        liveQ.p2Deferred.append(entry)
                                                    } else {
                                                        liveQ.p2Queue.append(entry)
                                                    }
                                                }
                                            }
                                            maybePublishProgress(currentPath: normPath)
                                        } catch {
                                            liveQ.inFlightP2.remove(normPath)
                                            if Task.isCancelled || !self.isConnected {
                                                liveQ.p2Seen.remove(normPath)
                                                phase2RootListed = false
                                                liveQ.p2Queue.insert(current, at: 0)
                                                return
                                            }
                                            if error is CancellationError && isSharedMainChannel {
                                                liveQ.p2Seen.remove(normPath)
                                                phase2RootListed = false
                                                liveQ.p2Queue.insert(current, at: 0)
                                                continue
                                            }
                                            anyDirFailed = true
                                        }
                                    }
                                    continue
                                }

                                liveQ.visited.insert(normPath)
                                liveQ.inFlightP2.insert(normPath)
                                maybePublishProgress(currentPath: normPath)

                                do {
                                    let res: DirectoryListingResult
                                    if isSharedMainChannel {
                                        res = try await worker.listDirectoryForSharedIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                    } else {
                                        res = try await worker.listDirectoryForIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                    }
                                    liveQ.inFlightP2.remove(normPath)
                                    if Task.isCancelled || !self.isConnected {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p2Seen.remove(normPath)
                                        liveQ.p2Queue.insert(current, at: 0)
                                        return
                                    }
                                    self.sessionFreshDirs[ListingParser.normalizeRemotePath(res.path)] = CFAbsoluteTimeGetCurrent()
                                    let resPath = res.path
                                    let resItems = res.items
                                    let changed = await Task.detached(priority: .utility) {
                                        indexStore.updateDirectory(serverKey: serverKey, dirPath: resPath, items: resItems, persist: false)
                                    }.value
                                    if changed { anySilentChange = true }
                                    p2Done += 1
                                    totalScanned += 1

                                    if current.depth < maxDepth {
                                        for item in resItems where item.isDirectory && !item.isSymlink {
                                            if skippedDirNames.contains(item.name) { continue }
                                            let child = ListingParser.normalizeRemotePath(item.path)
                                            if !liveQ.visited.contains(child) && !liveQ.p2Seen.contains(child) {
                                                let entry = RemoteIndexQueueItem(path: child, depth: current.depth + 1)
                                                if shouldDeferDir(name: item.name, depth: current.depth + 1) {
                                                    liveQ.p2Deferred.append(entry)
                                                } else {
                                                    liveQ.p2Queue.append(entry)
                                                }
                                            }
                                        }
                                    }
                                    maybePublishProgress(currentPath: normPath)
                                    if isSharedMainChannel {
                                        try? await Task.sleep(for: .milliseconds(15))
                                    }
                                } catch {
                                    liveQ.inFlightP2.remove(normPath)
                                    if Task.isCancelled || !self.isConnected {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p2Seen.remove(normPath)
                                        liveQ.p2Queue.insert(current, at: 0)
                                        return
                                    }
                                    if error is CancellationError && isSharedMainChannel {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p2Seen.remove(normPath)
                                        liveQ.p2Queue.insert(current, at: 0)
                                        continue
                                    }
                                    if Self.isTransientIndexError(error) {
                                        let tries = (dirRetryCounts[normPath] ?? 0) + 1
                                        dirRetryCounts[normPath] = tries
                                        if tries <= 2 {
                                            liveQ.visited.remove(normPath)
                                            liveQ.p2Seen.remove(normPath)
                                            liveQ.p2Queue.insert(current, at: 0)
                                            try? await Task.sleep(for: .milliseconds(250))
                                            continue
                                        }
                                    }
                                    if !dedicatedWorkers.isEmpty && Self.isWorkerConnectionFailure(error) {
                                        liveQ.visited.remove(normPath)
                                        liveQ.p2Seen.remove(normPath)
                                        liveQ.p2Queue.insert(current, at: 0)
                                        if self.indexWorkerClients.count > 1 {
                                            self.indexWorkerClients.removeAll { ($0 as AnyObject) === (worker as AnyObject) }
                                            self.remoteIndexActiveWorkers = max(1, self.indexWorkerClients.count)
                                            self.remoteIndexServerLimited = true
                                            self.updateRemoteIndexLimitNote()
                                            await worker.disconnect()
                                            maybePublishProgress(currentPath: normPath)
                                            return
                                        }
                                        self.indexWorkerClients.removeAll { ($0 as AnyObject) === (worker as AnyObject) }
                                        self.remoteIndexActiveWorkers = max(0, self.indexWorkerClients.count)
                                        await worker.disconnect()
                                        try? await Task.sleep(for: .milliseconds(250))
                                        if !Task.isCancelled && self.isConnected &&
                                            WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                                                forHostKey: hostKey,
                                                requested: 1,
                                                isFTPFamily: profile.protocolType.isFTPFamily
                                            ) >= 1 {
                                            let probeTimeout = timeoutSec <= 5 ? max(3, timeoutSec) : max(10, timeoutSec)
                                            let fresh = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                                            let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: fresh)
                                            let ok: Bool
                                            do {
                                                _ = try await fresh.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                                                ok = true
                                            } catch {
                                                if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                                                    WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                                                    self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                                                }
                                                ok = false
                                            }
                                            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                                            if ok && !Task.isCancelled && self.isConnected {
                                                worker = fresh
                                                self.indexWorkerClients = [fresh]
                                                self.remoteIndexActiveWorkers = 1
                                                continue
                                            } else {
                                                await fresh.disconnect()
                                            }
                                        }
                                        maybePublishProgress(currentPath: normPath)
                                        return
                                    }
                                    p2Done += 1
                                    anyDirFailed = true
                                    if !isSilentRefresh {
                                        self.workspace?.appendLog(.error, "索引目录 \(normPath) 失败：\(error.localizedDescription)")
                                    }
                                    maybePublishProgress(currentPath: normPath)
                                }
                            }
                        }
                    }
                }
            }

            guard !Task.isCancelled, self.isConnected else { return }
            let allQueuesEmpty = liveQ.p1Queue.isEmpty && liveQ.p1Deferred.isEmpty && liveQ.inFlightP1.isEmpty
                && (!hasPhase2 || (liveQ.p2Queue.isEmpty && liveQ.p2Deferred.isEmpty && liveQ.inFlightP2.isEmpty))
            if allQueuesEmpty && !hitHardCap && !anyDirFailed {
                finishedCleanly = true
                self.completedIndexScopes.insert("\(serverKey)|__ALL__")
                if !isSilentRefresh || anySilentChange {
                    self.remoteIndexRevision &+= 1
                    let visibleDirs = self.remoteItems.filter { $0.isDirectory && !$0.isSymlink }.map(\.path)
                    if !visibleDirs.isEmpty {
                        let sizes = await indexStore.visibleFolderSizesAsync(serverKey: serverKey, dirPaths: visibleDirs)
                        if self.isConnected {
                            self.applyVisibleFolderSizes(from: sizes)
                        }
                    }
                }
                self.remoteIndexProgress = 1.0
                self.remoteIndexCompleted = true
                self.remoteIndexHasResumeCheckpoint = false
                self.remoteIndexPendingDirs = 0
                self.remoteIndexCurrentPath = ""
                WorkspaceRegistry.shared.syncRemoteIndexStateToSiblingPanes(serverKey: serverKey, from: self)
                if !self.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.scheduleGlobalRemoteSearchEvaluation(debounceMs: 60)
                }
                if !isAutoBackground && !isSilentRefresh {
                    self.workspace?.showToast(self.settings.tf("search.indexDone", self.remoteIndexDirectoryCount, self.remoteIndexItemCount))
                }
            } else {
                maybePublishProgress(currentPath: "", force: true)
            }
        }
    }

    func jumpToRemoteParent(of item: RemoteItem) async {
        let parent = ListingParser.parentRemotePath(of: item.path)
        remoteSearchQuery = ""
        await loadRemoteDirectory(path: parent)
        selectedRemoteIDs = [item.id]
    }

    func applyExternalSubscriptionResults(_ results: [SubscribedFolderCheckResult]) {
        subscriptionResults = results
        reapplySubscriptionUpdateCounts()
        showSubscriptionPushBanner = !changedSubscriptionResults.isEmpty
        workspace?.subscriptionRevision &+= 1
    }

    func reapplySubscriptionUpdateCounts() {
        for result in subscriptionResults where result.hasChanges {
            for subDiff in result.subpathDiffs where subDiff.changeCount > 0 {
                var cursor = ListingParser.normalizeRemotePath(subDiff.folderPath)
                while true {
                    if folderUpdateCounts[cursor, default: 0] < subDiff.changeCount {
                        folderUpdateCounts[cursor] = subDiff.changeCount
                    }
                    if cursor == "/" { break }
                    let parent = ListingParser.parentRemotePath(of: cursor)
                    if parent == cursor { break }
                    cursor = parent
                }
            }
        }
        // Also roll up cumulative child counts strictly for each subscription's totalChangeCount.
        var totalsByAncestor: [String: Int] = [:]
        for result in subscriptionResults where result.hasChanges {
            for subDiff in result.subpathDiffs where subDiff.changeCount > 0 {
                var cursor = ListingParser.normalizeRemotePath(subDiff.folderPath)
                while true {
                    totalsByAncestor[cursor, default: 0] += subDiff.changeCount
                    if cursor == "/" { break }
                    let parent = ListingParser.parentRemotePath(of: cursor)
                    if parent == cursor { break }
                    cursor = parent
                }
            }
        }
        for (path, total) in totalsByAncestor where folderUpdateCounts[path, default: 0] < total {
            folderUpdateCounts[path] = total
        }
    }

    private func startAutoBackgroundScan() {
        guard isConnected, canListDirectory, let client, let profile = activeProfile else { return }
        let childFolders = remoteItems.filter { $0.isDirectory && !$0.isSymlink }
        guard !childFolders.isEmpty else { return }
        let serverKey = profile.snapshotServerKey
        guard WorkspaceRegistry.shared.claimAutoScanOwnership(serverKey: serverKey, sessionID: id) else { return }

        cancelBackgroundScan()
        backgroundScanGeneration &+= 1
        let myScanGen = backgroundScanGeneration
        folderUpdateCounts.removeAll()
        reapplySubscriptionUpdateCounts()
        isAutoScanning = true
        subfolderSummaries = []
        let originalPath = ListingParser.normalizeRemotePath(remotePath)
        let maxDepth = settings.subfolderScanDepth
        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds

        backgroundScanTask = Task { [weak self] in
            guard let self else { return }
            let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? serverKey
            var dedicatedWorkers: [any RemoteClient] = []
            defer {
                self.snapshotStore.flushAsync()
                self.remoteIndexStore.flushAsync(serverKey: serverKey)
                self.refreshCachedRemoteFolderSizes()
                if !dedicatedWorkers.isEmpty {
                    let toClose = dedicatedWorkers
                    if self.backgroundScanGeneration == myScanGen {
                        self.scanWorkerClients.removeAll()
                    }
                    WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: toClose)
                }
                WorkspaceRegistry.shared.releaseAutoScanOwnership(serverKey: serverKey, sessionID: self.id)
                if self.backgroundScanGeneration == myScanGen {
                    self.isAutoScanning = false
                    self.backgroundScanTask = nil
                }
            }
            guard await self.waitUntilForegroundIdle(cooldown: 2.5) else { return }
            await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
            let baseDesiredScan = (profile.protocolType == .s3) ? 4 : ((profile.protocolType == .sftp) ? 2 : 1)
            let desiredScanWorkers = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                forHostKey: hostKey,
                requested: baseDesiredScan,
                isFTPFamily: profile.protocolType.isFTPFamily
            )
            let probeTimeout = timeoutSec <= 5 ? max(2, timeoutSec) : max(10, timeoutSec)
            let workerSeed = await client.exportWorkerSeed()
            if desiredScanWorkers > 0 {
                for i in 0..<desiredScanWorkers {
                    if Task.isCancelled || !self.isConnected { break }
                    if i > 0 { try? await Task.sleep(for: .milliseconds(40)) }
                    let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                    let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: candidate)
                    do {
                        _ = try await candidate.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                        WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                        if Task.isCancelled || !self.isConnected {
                            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [candidate])
                            break
                        }
                        dedicatedWorkers.append(candidate)
                        self.scanWorkerClients = dedicatedWorkers
                    } catch {
                        WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                        await candidate.disconnect()
                        if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                            WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                            self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                        }
                        break
                    }
                }
            }

            let activeWorkers = dedicatedWorkers.isEmpty ? [client] : dedicatedWorkers
            await self.scanSubfoldersBFS(
                workers: activeWorkers,
                usesDedicatedWorkers: !dedicatedWorkers.isEmpty,
                profile: profile,
                originPath: originalPath,
                initialFolders: childFolders,
                maxDepth: maxDepth,
                encOverride: encOverride,
                emitProtocolLogs: false
            )
            self.reapplySubscriptionUpdateCounts()
            guard !Task.isCancelled, self.isConnected, self.remotePath == originalPath else { return }
            let changedCount = self.subfolderSummaries.filter { !$0.isFirstVisit && $0.changeCount > 0 }.count
            let firstVisitCount = self.subfolderSummaries.filter(\.isFirstVisit).count
            if changedCount > 0 {
                self.workspace?.showToast(self.settings.tf("vm.autoScanFoundUpdates", changedCount))
            } else if firstVisitCount > 0 {
                self.workspace?.showToast(self.settings.tf("vm.autoScanBaselineReady", firstVisitCount))
            }
        }
    }

    func scanSubfolderUpdates() async {
        guard let client, let profile = activeProfile, isConnected, canListDirectory else { return }
        let childFolders = remoteItems.filter { $0.isDirectory && !$0.isSymlink }
        guard !childFolders.isEmpty else {
            workspace?.showToast(settings.t("vm.noSubfolders"))
            return
        }

        await cancelBackgroundScanAndWait()
        await yieldIndexingForForegroundOperation()
        folderUpdateCounts.removeAll()
        reapplySubscriptionUpdateCounts()
        isScanningSubfolders = true
        subfolderSummaries = []
        workspace?.subfolderSheetRemotePaneID = id
        workspace?.showSubfolderSheet = true
        let originalPath = ListingParser.normalizeRemotePath(remotePath)
        let maxDepth = settings.subfolderScanDepth
        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds

        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        let baseDesiredScan = (profile.protocolType == .s3) ? 4 : ((profile.protocolType == .sftp) ? 2 : 1)
        let desiredScanWorkers = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
            forHostKey: hostKey,
            requested: baseDesiredScan,
            isFTPFamily: profile.protocolType.isFTPFamily
        )
        let probeTimeout = timeoutSec <= 5 ? max(2, timeoutSec) : max(10, timeoutSec)
        let workerSeed = await client.exportWorkerSeed()
        var dedicatedWorkers: [any RemoteClient] = []
        if desiredScanWorkers > 0 {
            for i in 0..<desiredScanWorkers {
                if Task.isCancelled || !isConnected { break }
                if i > 0 { try? await Task.sleep(for: .milliseconds(40)) }
                let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: probeTimeout)
                let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: candidate)
                do {
                    _ = try await candidate.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                    WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                    if Task.isCancelled || !isConnected {
                        WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [candidate])
                        break
                    }
                    dedicatedWorkers.append(candidate)
                    scanWorkerClients = dedicatedWorkers
                } catch {
                    WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                    await candidate.disconnect()
                    if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                        WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                        knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                    }
                    break
                }
            }
        }

        let activeWorkers = dedicatedWorkers.isEmpty ? [client] : dedicatedWorkers
        await scanSubfoldersBFS(
            workers: activeWorkers,
            usesDedicatedWorkers: !dedicatedWorkers.isEmpty,
            profile: profile,
            originPath: originalPath,
            initialFolders: childFolders,
            maxDepth: maxDepth,
            encOverride: encOverride,
            emitProtocolLogs: true
        )

        if !dedicatedWorkers.isEmpty {
            let toClose = dedicatedWorkers
            scanWorkerClients.removeAll()
            WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: toClose)
        }
        snapshotStore.flushAsync()
        remoteIndexStore.flushAsync(serverKey: profile.snapshotServerKey)
        refreshCachedRemoteFolderSizes()
        if dedicatedWorkers.isEmpty {
            _ = try? await client.listDirectory(path: originalPath, encodingOverride: encOverride) { _, _ in }
        }
        isScanningSubfolders = false
    }

    private func scanSubfoldersBFS(
        workers: [any RemoteClient],
        usesDedicatedWorkers: Bool,
        profile: ConnectionProfile,
        originPath: String,
        initialFolders: [RemoteItem],
        maxDepth: Int,
        encOverride: RemoteEncodingOption,
        emitProtocolLogs: Bool
    ) async {
        let maxDirs = 2_500
        let serverKey = profile.snapshotServerKey
        let subscribedPrefixes = subscribedFoldersForCurrentServer.map { ListingParser.normalizeRemotePath($0.path) }
        let normOrigin = ListingParser.normalizeRemotePath(originPath)
        var visited = Set<String>()
        var inFlight = Set<String>()
        var queue: [(item: RemoteItem, depth: Int)] = initialFolders.map { ($0, 1) }
        var scannedCount = 0

        await withTaskGroup(of: Void.self) { group in
            for worker in workers {
                group.addTask { @MainActor [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && self.isConnected && scannedCount < maxDirs {
                        if !usesDedicatedWorkers {
                            guard await self.waitUntilForegroundIdle(cooldown: 10.0) else { return }
                        }
                        guard let next = queue.first else {
                            if !inFlight.isEmpty {
                                try? await Task.sleep(for: .milliseconds(25))
                                continue
                            }
                            break
                        }
                        queue.removeFirst()
                        let normPath = ListingParser.normalizeRemotePath(next.item.path)
                        guard visited.insert(normPath).inserted else { continue }
                        inFlight.insert(normPath)

                        do {
                            let res: DirectoryListingResult
                            if emitProtocolLogs {
                                if !usesDedicatedWorkers {
                                    res = try await worker.listDirectoryForSharedIndex(path: normPath, encodingOverride: encOverride) { [weak self] dir, msg in
                                        Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                                    }
                                } else {
                                    res = try await worker.listDirectoryForIndex(path: normPath, encodingOverride: encOverride) { [weak self] dir, msg in
                                        Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                                    }
                                }
                            } else {
                                if !usesDedicatedWorkers {
                                    res = try await worker.listDirectoryForSharedIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                } else {
                                    res = try await worker.listDirectoryForIndex(path: normPath, encodingOverride: encOverride) { _, _ in }
                                }
                            }
                            inFlight.remove(normPath)
                            if Task.isCancelled || !self.isConnected { return }

                            scannedCount += 1
                            self.sessionFreshDirs[ListingParser.normalizeRemotePath(res.path)] = CFAbsoluteTimeGetCurrent()
                            let idxStore = self.remoteIndexStore
                            let resPath = res.path
                            let resItems = res.items
                            await Task.detached(priority: .utility) {
                                _ = idxStore.updateDirectory(serverKey: serverKey, dirPath: resPath, items: resItems, persist: false)
                            }.value
                            self.refreshRemoteIndexStats()
                            let listedNorm = ListingParser.normalizeRemotePath(res.path)
                            let isUnderSub = subscribedPrefixes.contains { pfx in
                                pfx == "/" || listedNorm == pfx || listedNorm.hasPrefix(pfx + "/")
                            }
                            let diff = isUnderSub
                                ? self.snapshotStore.inspectSubscribedDiff(
                                    serverKey: serverKey,
                                    path: res.path,
                                    items: res.items,
                                    persistFirstBaseline: false
                                )
                                : self.snapshotStore.recordAndDiff(
                                    serverKey: serverKey,
                                    path: res.path,
                                    items: res.items,
                                    persist: false
                                )
                            if diff.hasChanges {
                                // Propagate update counts across the folder itself AND every ancestor below originPath.
                                var cursor = ListingParser.normalizeRemotePath(res.path)
                                while cursor != normOrigin {
                                    self.folderUpdateCounts[cursor, default: 0] += diff.totalChangeCount
                                    let parent = ListingParser.parentRemotePath(of: cursor)
                                    if parent == cursor { break }
                                    cursor = parent
                                }
                            }
                            let summary = SubfolderUpdateSummary(
                                folderName: next.item.name,
                                folderPath: res.path,
                                isFirstVisit: diff.isFirstVisit,
                                baselineDate: diff.baselineDate,
                                addedItems: diff.addedItems,
                                modifiedItems: diff.modifiedItems,
                                removedEntries: diff.removedEntries
                            )
                            if diff.hasChanges || diff.isFirstVisit {
                                self.subfolderSummaries.append(summary)
                            }

                            if next.depth < maxDepth {
                                for child in res.items where child.isDirectory && !child.isSymlink {
                                    if child.name == ".git" { continue }
                                    let childNorm = ListingParser.normalizeRemotePath(child.path)
                                    if !visited.contains(childNorm) {
                                        queue.append((child, next.depth + 1))
                                    }
                                }
                            }
                        } catch {
                            inFlight.remove(normPath)
                            if Task.isCancelled { return }
                            if error is CancellationError && !usesDedicatedWorkers {
                                visited.remove(normPath)
                                queue.insert(next, at: 0)
                                continue
                            }
                            if usesDedicatedWorkers && Self.isWorkerConnectionFailure(error) {
                                visited.remove(normPath)
                                queue.insert(next, at: 0)
                                await worker.disconnect()
                                return
                            }
                            self.workspace?.appendLog(.error, "扫描子目录 \(normPath) 失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Transfers

    func activateRemoteFiles(ids: Set<String>) {
        let targets = displayedRemoteItems.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        if targets.count == 1, let item = targets.first {
            if item.isDirectory {
                Task { await loadRemoteDirectory(path: item.path) }
                return
            }
            if AppSettings.knownTextPreviewExtensions.contains(item.fileExtension) && item.size <= 512 * 1024 {
                Task { await openPreviewOrEdit(item: item) }
            } else {
                requestDownloads(items: [item])
            }
        } else {
            requestDownloads(items: targets)
        }
    }

    func requestDownloads(items: [RemoteItem], openWhenDone: Bool = false, explicitDestination: URL? = nil, useMultiEndpoint: Bool? = nil) {
        guard isConnected, !items.isEmpty, let ws = workspace else { return }
        let multiFlag = useMultiEndpoint ?? settings.multiEndpointEnabled
        if let explicitDestination {
            enqueueDownloads(items: items, destinationDir: explicitDestination, openWhenDone: openWhenDone, useMultiEndpoint: multiFlag)
            ws.showToast(settings.tf("vm.queuedDownloadTo", items.count, explicitDestination.lastPathComponent))
            return
        }
        if ws.localPanes.count <= 1 {
            let dest = ws.localPanes.first?.directoryURL ?? ws.primaryLocalDirectoryURL
            enqueueDownloads(items: items, destinationDir: dest, openWhenDone: openWhenDone, useMultiEndpoint: multiFlag)
            ws.showToast(settings.tf("vm.queuedDownload", items.count))
            return
        }
        let targetIdx = settings.multiPaneDownloadTarget
        if targetIdx >= 0 && targetIdx < ws.localPanes.count {
            let dest = ws.localPanes[targetIdx].directoryURL
            enqueueDownloads(items: items, destinationDir: dest, openWhenDone: openWhenDone, useMultiEndpoint: multiFlag)
            ws.showToast(settings.tf("vm.queuedDownloadTo", items.count, ws.paneDisplayLabel(at: targetIdx)))
        } else {
            ws.pendingDownloadPrompt = PendingDownloadPrompt(
                sourceRemotePaneID: id,
                items: items,
                openWhenDone: openWhenDone,
                useMultiEndpoint: multiFlag
            )
        }
    }

    private func enqueueSerialOp(id: UUID, _ op: @escaping @MainActor () async -> Void) {
        transferQueue.append((id: id, work: op))
        startTransferRunnerIfNeeded()
    }

    private func startTransferRunnerIfNeeded() {
        guard activeTransferRunner == nil else { return }
        activeTransferRunner = Task { [weak self] in
            guard let self else { return }
            while !self.transferQueue.isEmpty {
                let next = self.transferQueue.removeFirst()
                if self.cancelledTaskIDs.remove(next.id) != nil {
                    self.workspace?.updateTask(next.id) { $0.status = .cancelled }
                    continue
                }
                self.activeTransferID = next.id
                let opTask = Task { @MainActor in
                    await next.work()
                }
                self.activeTransferTask = opTask
                await opTask.value
                self.activeTransferTask = nil
                self.activeTransferID = nil
            }
            if let tw = self.transferWorkerClient {
                self.transferWorkerClient = nil
                if let profile = self.activeProfile {
                    let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
                    WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [tw])
                } else {
                    await tw.disconnect()
                }
            }
            self.activeTransferRunner = nil
            self.scheduleIdleIndexResumeIfNeeded(delayMs: 5000)
        }
    }

    private func acquireTransferClient(fallback: any RemoteClient) async -> (client: any RemoteClient, isDedicated: Bool) {
        guard let profile = activeProfile else { return (fallback, false) }
        if let existing = transferWorkerClient {
            return (existing, true)
        }
        guard profile.protocolType != .tftp && profile.protocolType != .s3 else {
            return (fallback, false)
        }
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
        var available = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
            forHostKey: hostKey,
            requested: 1,
            isFTPFamily: profile.protocolType.isFTPFamily
        )
        if available == 0 {
            await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey, preserveActiveTransfers: true)
            await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
            available = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                forHostKey: hostKey,
                requested: 1,
                isFTPFamily: profile.protocolType.isFTPFamily
            )
        }
        guard available >= 1 else {
            return (fallback, false)
        }
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let seed = await fallback.exportWorkerSeed()
        let timeoutSec = settings.connectionTimeoutSeconds
        let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: timeoutSec)
        let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: candidate)
        do {
            _ = try await candidate.connectAsWorker(secret: secret, seed: seed) { _, _ in }
            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
            if Task.isCancelled || !isConnected {
                WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [candidate])
                return (fallback, false)
            }
            transferWorkerClient = candidate
            return (candidate, true)
        } catch {
            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
            await candidate.disconnect()
            if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
            }
            return (fallback, false)
        }
    }

    // MARK: - Finder Drag-Promise Export (Real File & Folder Download)

    func fulfillFinderPromiseDownload(
        item: RemoteItem,
        progress: Progress,
        completion: @escaping @Sendable (URL?, Bool, Error?) -> Void
    ) async {
        guard isConnected, let mainClient = client, let profile = activeProfile, let ws = workspace else {
            DispatchQueue.global(qos: .userInitiated).async {
                completion(nil, false, YuanFTPError.connectionFailed("尚未连接到服务器"))
            }
            return
        }
        noteForegroundTransferTriggered()

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("YuanFTPFinderDrop", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let safeName = ListingParser.safeLocalComponent(item.name) ?? "download"
        let stagedTargetURL = stagingRoot.appendingPathComponent(safeName, isDirectory: item.isDirectory)

        ws.showBottomDrawer = true
        ws.activeDrawerTab = 0
        ws.showToast(settings.tf("vm.queuedDownloadTo", 1, "Finder"))

        let serverKey = profile.snapshotServerKey
        let encOverride = encodingOverride
        let workerProfile = makeWorkerProfile(from: profile)
        let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
        let timeoutSec = settings.connectionTimeoutSeconds

        let work: () async -> Void = { [weak self] in
            guard let self else {
                DispatchQueue.global(qos: .userInitiated).async {
                    completion(nil, false, YuanFTPError.cancelled)
                }
                return
            }
            if progress.isCancelled || Task.isCancelled || !self.isConnected {
                try? FileManager.default.removeItem(at: stagingRoot)
                DispatchQueue.global(qos: .userInitiated).async {
                    completion(nil, false, YuanFTPError.cancelled)
                }
                return
            }

            do {
                try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

                // Acquire a reusable background worker so foreground browsing remains 100% responsive.
                let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? serverKey
                let exportClient: any RemoteClient
                if let existing = self.finderExportWorkerClient {
                    exportClient = existing
                } else {
                    await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
                    var available = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                        forHostKey: hostKey,
                        requested: 1,
                        isFTPFamily: profile.protocolType.isFTPFamily
                    )
                    if available == 0 {
                        await WorkspaceRegistry.shared.preemptAllBackgroundWorkers(forHostKey: hostKey, preserveActiveTransfers: true)
                        await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
                        available = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
                            forHostKey: hostKey,
                            requested: 1,
                            isFTPFamily: profile.protocolType.isFTPFamily
                        )
                    }
                    if available >= 1 {
                        let seed = await mainClient.exportWorkerSeed()
                        let candidate = RemoteClientFactory.makeClient(profile: workerProfile, timeoutSeconds: timeoutSec)
                        let connToken = WorkspaceRegistry.shared.beginBackgroundWorkerConnect(hostKey: hostKey, candidate: candidate)
                        do {
                            _ = try await candidate.connectAsWorker(secret: secret, seed: seed) { _, _ in }
                            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                            if Task.isCancelled || !self.isConnected {
                                WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [candidate])
                                throw CancellationError()
                            }
                            self.finderExportWorkerClient = candidate
                            exportClient = candidate
                        } catch is CancellationError {
                            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                            throw CancellationError()
                        } catch {
                            WorkspaceRegistry.shared.endBackgroundWorkerConnect(hostKey: hostKey, token: connToken)
                            await candidate.disconnect()
                            if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                                WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey)
                                self.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                            }
                            exportClient = mainClient
                        }
                    } else {
                        exportClient = mainClient
                    }
                }

                if item.isDirectory {
                    if item.isSymlink {
                        throw YuanFTPError.notSupported("已跳过符号链接目录以避免循环递归：\(item.name)")
                    }
                    try FileManager.default.createDirectory(at: stagedTargetURL, withIntermediateDirectories: true)
                    var totalDone: Int64 = 0
                    try await self.downloadFolderRecursivelyForFinder(
                        remoteItem: item,
                        localDir: stagedTargetURL,
                        client: exportClient,
                        encodingOverride: encOverride,
                        serverKey: serverKey,
                        progress: progress,
                        accumulatedBytes: &totalDone,
                        depth: 0
                    )
                } else {
                    let task = TransferTask(
                        direction: .download,
                        fileName: item.name,
                        localURL: stagedTargetURL,
                        remotePath: item.path,
                        rawRemoteNameBytes: item.rawNameBytes,
                        remoteModifiedAt: item.modifiedAt,
                        totalBytes: item.size,
                        conflictPolicy: .overwrite,
                        sourceServerKey: serverKey
                    )
                    self.workspace?.insertTransfer(task)
                    let taskID = task.id
                    self.activeFinderPromiseProgressByTaskID[taskID] = progress
                    let startTime = Date()
                    let throttle = TransferProgressThrottle()
                    self.workspace?.updateTask(taskID) { $0.status = .running }
                    self.workspace?.persistTransfers()
                    defer { self.activeFinderPromiseProgressByTaskID.removeValue(forKey: taskID) }

                    do {
                        let received = try await exportClient.downloadFile(
                            item: item,
                            to: stagedTargetURL,
                            resumeOffset: 0,
                            progress: { [weak self] done, total in
                                progress.completedUnitCount = min(progress.totalUnitCount, max(0, done))
                                guard throttle.shouldEmit(done: done, total: total) else { return }
                                Task { @MainActor in
                                    let elapsed = max(0.05, Date().timeIntervalSince(startTime))
                                    self?.workspace?.updateTask(taskID) { t in
                                        t.transferredBytes = done
                                        if total > 0 { t.totalBytes = total }
                                        t.bytesPerSecond = Double(max(0, done)) / elapsed
                                    }
                                }
                            },
                            log: { [weak self] dir, msg in
                                Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                            }
                        )
                        progress.completedUnitCount = progress.totalUnitCount
                        self.workspace?.updateTask(taskID) { t in
                            t.transferredBytes = received
                            t.totalBytes = max(t.totalBytes, received)
                            t.status = .completed
                            t.completedAt = Date()
                            t.note = "Finder"
                        }
                        self.workspace?.persistTransfers()
                    } catch {
                        let isCancel = (error is CancellationError) || progress.isCancelled || Task.isCancelled
                        self.workspace?.updateTask(taskID) { t in
                            t.status = isCancel ? .cancelled : .failed
                            t.bytesPerSecond = 0
                            if !isCancel { t.errorMessage = error.localizedDescription }
                        }
                        self.workspace?.persistTransfers()
                        throw error
                    }
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    completion(stagedTargetURL, false, nil)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    try? FileManager.default.removeItem(at: stagingRoot)
                }
            } catch {
                try? FileManager.default.removeItem(at: stagingRoot)
                DispatchQueue.global(qos: .userInitiated).async {
                    completion(nil, false, error)
                }
            }
        }

        let cancelClosure: () -> Void = {
            try? FileManager.default.removeItem(at: stagingRoot)
            DispatchQueue.global(qos: .userInitiated).async {
                completion(nil, false, YuanFTPError.cancelled)
            }
        }
        finderExportQueue.append((work: work, cancel: cancelClosure))
        startFinderExportRunnerIfNeeded()
    }

    private func startFinderExportRunnerIfNeeded() {
        guard finderExportRunner == nil else { return }
        finderExportRunner = Task { [weak self] in
            guard let self else { return }
            if self.activeProfile?.protocolType.isFTPFamily == true && self.isBuildingRemoteIndex {
                await self.yieldIndexingForForegroundOperation()
            }
            while !self.finderExportQueue.isEmpty && !Task.isCancelled {
                let job = self.finderExportQueue.removeFirst()
                await job.work()
            }
            if Task.isCancelled && !self.finderExportQueue.isEmpty {
                let cancelled = self.finderExportQueue
                self.finderExportQueue.removeAll()
                for item in cancelled { item.cancel() }
            }
            if let worker = self.finderExportWorkerClient {
                self.finderExportWorkerClient = nil
                if let profile = self.activeProfile {
                    let hostKey = self.workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
                    WorkspaceRegistry.shared.registerBackgroundTeardown(hostKey: hostKey, workers: [worker])
                } else {
                    await worker.disconnect()
                }
            }
            self.finderExportRunner = nil
            self.scheduleIdleIndexResumeIfNeeded(delayMs: 5000)
        }
    }

    private func downloadFolderRecursivelyForFinder(
        remoteItem: RemoteItem,
        localDir: URL,
        client: any RemoteClient,
        encodingOverride: RemoteEncodingOption,
        serverKey: String?,
        progress: Progress,
        accumulatedBytes: inout Int64,
        depth: Int
    ) async throws {
        guard depth <= 32 else { return }
        if progress.isCancelled || Task.isCancelled { throw CancellationError() }
        let listing = try await client.listDirectory(path: remoteItem.path, encodingOverride: encodingOverride) { [weak self] dir, msg in
            Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
        }
        for child in listing.items {
            if progress.isCancelled || Task.isCancelled { throw CancellationError() }
            guard let dest = ListingParser.safeLocalDestination(baseDir: localDir, relativeName: child.name, isDirectory: child.isDirectory) else {
                continue
            }
            if child.isDirectory && !child.isSymlink {
                try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
                try await downloadFolderRecursivelyForFinder(
                    remoteItem: child,
                    localDir: dest,
                    client: client,
                    encodingOverride: encodingOverride,
                    serverKey: serverKey,
                    progress: progress,
                    accumulatedBytes: &accumulatedBytes,
                    depth: depth + 1
                )
            } else if !child.isDirectory {
                let task = TransferTask(
                    direction: .download,
                    fileName: child.name,
                    localURL: dest,
                    remotePath: child.path,
                    rawRemoteNameBytes: child.rawNameBytes,
                    remoteModifiedAt: child.modifiedAt,
                    totalBytes: child.size,
                    conflictPolicy: .overwrite,
                    sourceServerKey: serverKey
                )
                workspace?.insertTransfer(task)
                let taskID = task.id
                let startTime = Date()
                let throttle = TransferProgressThrottle()
                workspace?.updateTask(taskID) { $0.status = .running }
                do {
                    let baseBytes = accumulatedBytes
                    let received = try await client.downloadFile(
                        item: child,
                        to: dest,
                        resumeOffset: 0,
                        progress: { [weak self] done, total in
                            progress.completedUnitCount = min(progress.totalUnitCount, max(0, baseBytes + done))
                            guard throttle.shouldEmit(done: done, total: total) else { return }
                            Task { @MainActor in
                                let elapsed = max(0.05, Date().timeIntervalSince(startTime))
                                self?.workspace?.updateTask(taskID) { t in
                                    t.transferredBytes = done
                                    if total > 0 { t.totalBytes = total }
                                    t.bytesPerSecond = Double(max(0, done)) / elapsed
                                }
                            }
                        },
                        log: { [weak self] dir, msg in
                            Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                        }
                    )
                    accumulatedBytes += received
                    workspace?.updateTask(taskID) { t in
                        t.transferredBytes = received
                        t.totalBytes = max(t.totalBytes, received)
                        t.status = .completed
                        t.completedAt = Date()
                        t.note = "Finder"
                    }
                    workspace?.persistTransfers()
                } catch {
                    let isCancel = (error is CancellationError) || progress.isCancelled || Task.isCancelled
                    workspace?.updateTask(taskID) { t in
                        t.status = isCancel ? .cancelled : .failed
                        t.bytesPerSecond = 0
                        if !isCancel { t.errorMessage = error.localizedDescription }
                    }
                    workspace?.persistTransfers()
                    throw error
                }
            }
        }
    }

    func cancelTransfer(_ id: UUID) -> Bool {
        var didCancel = false
        if let multiTask = activeMultiEndpointTasks.removeValue(forKey: id) {
            cancelledTaskIDs.insert(id)
            multiTask.cancel()
            didCancel = true
        }
        if let promiseProgress = activeFinderPromiseProgressByTaskID.removeValue(forKey: id) {
            cancelledTaskIDs.insert(id)
            promiseProgress.cancel()
            didCancel = true
        }
        if activeTransferID == id {
            cancelledTaskIDs.insert(id)
            activeTransferTask?.cancel()
            didCancel = true
        }
        if let idx = transferQueue.firstIndex(where: { $0.id == id }) {
            transferQueue.remove(at: idx)
            didCancel = true
        }
        if didCancel {
            workspace?.updateTask(id) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            workspace?.persistTransfers()
        }
        return didCancel
    }

    func cancelAllPendingAndActiveTransfers() {
        for (mid, mtask) in activeMultiEndpointTasks {
            cancelledTaskIDs.insert(mid)
            mtask.cancel()
            workspace?.updateTask(mid) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
        }
        activeMultiEndpointTasks.removeAll()
        for (fid, fprog) in activeFinderPromiseProgressByTaskID {
            cancelledTaskIDs.insert(fid)
            fprog.cancel()
            workspace?.updateTask(fid) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
        }
        activeFinderPromiseProgressByTaskID.removeAll()
        let queuedIDs = transferQueue.map(\.id)
        transferQueue.removeAll()
        for qid in queuedIDs {
            workspace?.updateTask(qid) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
        }
        if let activeID = activeTransferID {
            cancelledTaskIDs.insert(activeID)
            workspace?.updateTask(activeID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
        }
        activeTransferTask?.cancel()
        activeTransferRunner?.cancel()
        activeTransferTask = nil
        activeTransferRunner = nil
        activeTransferID = nil
        workspace?.persistTransfers()
    }

    func enqueueDownloads(items: [RemoteItem], destinationDir: URL? = nil, openWhenDone: Bool = false, useMultiEndpoint: Bool? = nil) {
        guard isConnected, let client, let ws = workspace else { return }
        let wantMulti = useMultiEndpoint ?? settings.multiEndpointEnabled
        noteForegroundTransferTriggered()
        let targetDir = destinationDir ?? ws.primaryLocalDirectoryURL
        let serverKey = activeProfile?.snapshotServerKey
        ws.showBottomDrawer = true
        ws.activeDrawerTab = 0

        for item in items {
            if item.isDirectory {
                if item.isSymlink {
                    ws.appendLog(.info, "已跳过符号链接目录以避免循环递归：\(item.name)")
                    continue
                }
                guard let localSubdir = ListingParser.safeLocalDestination(baseDir: targetDir, relativeName: item.name, isDirectory: true) else {
                    let msg = settings.tf("vm.unsafeNameSkipped", item.name)
                    ws.appendLog(.error, msg)
                    ws.showToast(msg)
                    continue
                }
                let folderOpID = UUID()
                enqueueSerialOp(id: folderOpID) { [weak self] in
                    guard let self else { return }
                    await self.enqueueFolderDownload(item: item, localDir: localSubdir, client: client, useMultiEndpoint: wantMulti, depth: 0, visitedDirs: [])
                }
                continue
            }
            guard let localURL = ListingParser.safeLocalDestination(baseDir: targetDir, relativeName: item.name, isDirectory: false) else {
                let msg = settings.tf("vm.unsafeNameSkipped", item.name)
                ws.appendLog(.error, msg)
                ws.showToast(msg)
                continue
            }
            var task = TransferTask(
                direction: .download,
                fileName: item.name,
                localURL: localURL,
                remotePath: item.path,
                rawRemoteNameBytes: item.rawNameBytes,
                remoteModifiedAt: item.modifiedAt,
                totalBytes: item.size,
                conflictPolicy: settings.defaultConflictPolicy,
                sourceServerKey: serverKey
            )
            let fm = FileManager.default
            var resumeOffset: Int64 = 0
            if fm.fileExists(atPath: localURL.path) {
                let attrs = try? fm.attributesOfItem(atPath: localURL.path)
                let localSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let localDate = attrs?[.modificationDate] as? Date
                switch task.conflictPolicy {
                case .skip:
                    task.status = .skipped
                    task.note = settings.t("vm.localExistsSkipped")
                    ws.insertTransfer(task)
                    if openWhenDone { NSWorkspace.shared.open(localURL) }
                    continue
                case .overwriteIfNewer:
                    if let ld = localDate, let rd = item.modifiedAt, ld >= rd {
                        task.status = .skipped
                        task.note = settings.t("vm.localUpToDate")
                        ws.insertTransfer(task)
                        if openWhenDone { NSWorkspace.shared.open(localURL) }
                        continue
                    }
                case .resume:
                    if item.size > 0 && localSize == item.size {
                        task.status = .skipped
                        task.transferredBytes = localSize
                        task.note = settings.t("vm.localUpToDate")
                        ws.insertTransfer(task)
                        if openWhenDone { NSWorkspace.shared.open(localURL) }
                        continue
                    } else if localSize > 0 && localSize < item.size {
                        resumeOffset = localSize
                        task.transferredBytes = localSize
                    }
                case .overwrite:
                    break
                }
            }

            let hostKeyForMulti = activeProfile.map { workspace?.hostCoordinationKey(for: $0) ?? $0.snapshotServerKey } ?? ""
            let isSingleSlot = isSharedClientLease || (!hostKeyForMulti.isEmpty && WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKeyForMulti))
            let canUseMulti = wantMulti &&
                !isSingleSlot &&
                resumeOffset == 0 &&
                item.size >= 512 * 1024 &&
                activeProfile != nil &&
                activeProfile?.protocolType != .tftp &&
                (activeProfile?.protocolType.isFTPFamily == false || diagnostics.supportsREST)

            if canUseMulti, let profile = activeProfile {
                let epCount = settings.multiEndpointCount
                task.endpointCount = epCount
                ws.insertTransfer(task)
                let taskID = task.id
                let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
                let timeoutSec = settings.connectionTimeoutSeconds
                let workerTask = Task { [weak self] in
                    guard let self else { return }
                    await self.executeMultiEndpointDownload(
                        taskID: taskID,
                        profile: profile,
                        secret: secret,
                        timeoutSeconds: timeoutSec,
                        fallbackClient: client,
                        item: item,
                        localURL: localURL,
                        endpointCount: epCount,
                        openWhenDone: openWhenDone
                    )
                    self.activeMultiEndpointTasks.removeValue(forKey: taskID)
                    if self.activeMultiEndpointTasks.isEmpty && self.activeTransferRunner == nil {
                        self.scheduleIdleIndexResumeIfNeeded(delayMs: 3500)
                    }
                }
                activeMultiEndpointTasks[taskID] = workerTask
                continue
            }

            ws.insertTransfer(task)
            let taskID = task.id
            let capturedOffset = resumeOffset
            enqueueSerialOp(id: taskID) { [weak self] in
                guard let self else { return }
                let ok = await self.executeDownload(
                    taskID: taskID,
                    client: client,
                    item: item,
                    localURL: localURL,
                    resumeOffset: capturedOffset
                )
                if ok && openWhenDone {
                    NSWorkspace.shared.open(localURL)
                }
            }
        }
    }

    private func executeMultiEndpointDownload(
        taskID: UUID,
        profile: ConnectionProfile,
        secret: String,
        timeoutSeconds: Int,
        fallbackClient: any RemoteClient,
        item: RemoteItem,
        localURL: URL,
        endpointCount: Int,
        openWhenDone: Bool
    ) async {
        let startTime = Date()
        workspace?.updateTask(taskID) { $0.status = .running; $0.endpointCount = endpointCount }
        workspace?.persistTransfers()
        let hostKey = workspace?.hostCoordinationKey(for: profile) ?? profile.snapshotServerKey
        await WorkspaceRegistry.shared.awaitPendingBackgroundTeardown(forHostKey: hostKey)
        let allowed = WorkspaceRegistry.shared.availableBackgroundWorkerSlots(
            forHostKey: hostKey,
            requested: endpointCount,
            isFTPFamily: profile.protocolType.isFTPFamily
        )
        let workerProfile = makeWorkerProfile(from: profile)
        let workerSeed = await fallbackClient.exportWorkerSeed()
        let throttle = TransferProgressThrottle()
        do {
            let outcome = try await MultiEndpointDownloader.download(
                profile: workerProfile,
                secret: secret,
                timeoutSeconds: timeoutSeconds,
                workerSeed: workerSeed,
                item: item,
                to: localURL,
                endpointCount: endpointCount,
                maxAllowedEndpoints: allowed,
                onSessionLimitHit: { [weak self] connectedCount in
                    await MainActor.run { [weak self] in
                        WorkspaceRegistry.shared.recordHostSessionLimitHit(hostKey: hostKey, extraConnectingWorkers: connectedCount)
                        self?.knownSingleSlotForSubscriptions = WorkspaceRegistry.shared.knownSingleSlotHosts.contains(hostKey)
                    }
                },
                progress: { [weak self] done, total in
                    guard throttle.shouldEmit(done: done, total: total) else { return }
                    Task { @MainActor in
                        let elapsed = max(0.05, Date().timeIntervalSince(startTime))
                        let speed = Double(max(0, done)) / elapsed
                        self?.workspace?.updateTask(taskID) { t in
                            t.transferredBytes = done
                            if total > 0 { t.totalBytes = total }
                            t.bytesPerSecond = speed
                        }
                    }
                },
                log: { [weak self] dir, msg in
                    Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                }
            )
            workspace?.updateTask(taskID) { t in
                t.transferredBytes = outcome.bytesReceived
                t.totalBytes = max(t.totalBytes, outcome.bytesReceived)
                t.endpointCount = outcome.usedEndpoints
                t.status = .completed
                t.completedAt = Date()
                t.note = settings.tf("vm.multiEndpointDone", outcome.usedEndpoints)
            }
            workspace?.localSearchIndexStore.upsertPath(localURL.path, isDirectory: false)
            workspace?.persistTransfers()
            workspace?.scheduleRefreshAllLocalPanes()
            if openWhenDone {
                NSWorkspace.shared.open(localURL)
            }
        } catch is CancellationError {
            cancelledTaskIDs.remove(taskID)
            workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            workspace?.persistTransfers()
        } catch {
            // Remove multi-endpoint entry BEFORE checking/enqueuing serial fallback so cancelTransfer targets the serial queue cleanly.
            activeMultiEndpointTasks.removeValue(forKey: taskID)
            if cancelledTaskIDs.remove(taskID) != nil || Task.isCancelled || !isConnected {
                workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
                workspace?.persistTransfers()
                return
            }
            let fallbackMsg = settings.tf("vm.multiEndpointFallback", error.localizedDescription)
            workspace?.appendLog(.info, fallbackMsg)
            workspace?.updateTask(taskID) { t in
                t.endpointCount = 1
                t.transferredBytes = 0
                t.bytesPerSecond = 0
                t.status = .queued
            }
            workspace?.persistTransfers()
            enqueueSerialOp(id: taskID) { [weak self] in
                guard let self else { return }
                let ok = await self.executeDownload(taskID: taskID, client: fallbackClient, item: item, localURL: localURL, resumeOffset: 0)
                if ok && openWhenDone {
                    NSWorkspace.shared.open(localURL)
                }
            }
        }
    }

    private func enqueueFolderDownload(item: RemoteItem, localDir: URL, client: any RemoteClient, useMultiEndpoint: Bool, depth: Int = 0, visitedDirs: Set<String> = []) async {
        guard depth <= 32 else { return }
        let normPath = ListingParser.normalizeRemotePath(item.path)
        guard !visitedDirs.contains(normPath) else { return }
        var nextVisited = visitedDirs
        nextVisited.insert(normPath)
        try? FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        workspace?.localSearchIndexStore.upsertPath(localDir.path, isDirectory: true)
        workspace?.scheduleRefreshAllLocalPanes()
        do {
            let listing: DirectoryListingResult
            if let profile = activeProfile {
                listing = try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                    try await activeClient.listDirectory(path: item.path, encodingOverride: encodingOverride) { [weak self] dir, msg in
                        Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                    }
                }
            } else {
                listing = try await client.listDirectory(path: item.path, encodingOverride: encodingOverride) { [weak self] dir, msg in
                    Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                }
            }
            var files: [RemoteItem] = []
            for child in listing.items {
                if child.isDirectory {
                    if child.isSymlink {
                        workspace?.appendLog(.info, "已跳过符号链接目录以避免循环递归：\(child.name)")
                        continue
                    }
                    guard let childLocalDir = ListingParser.safeLocalDestination(baseDir: localDir, relativeName: child.name, isDirectory: true) else {
                        continue
                    }
                    let capturedVisited = nextVisited
                    enqueueSerialOp(id: UUID()) { [weak self] in
                        guard let self else { return }
                        await self.enqueueFolderDownload(item: child, localDir: childLocalDir, client: client, useMultiEndpoint: useMultiEndpoint, depth: depth + 1, visitedDirs: capturedVisited)
                    }
                } else {
                    files.append(child)
                }
            }
            if !files.isEmpty {
                enqueueDownloads(items: files, destinationDir: localDir, useMultiEndpoint: useMultiEndpoint)
            }
        } catch {
            workspace?.appendLog(.error, "\(item.name): \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func executeDownload(taskID: UUID, client: any RemoteClient, item: RemoteItem, localURL: URL, resumeOffset: Int64) async -> Bool {
        let startTime = Date()
        let throttle = TransferProgressThrottle()
        workspace?.updateTask(taskID) { $0.status = .running }
        workspace?.persistTransfers()
        let acquired = await acquireTransferClient(fallback: client)
        let activeClient = acquired.client
        let serverKey = activeProfile?.snapshotServerKey ?? ""
        if !acquired.isDedicated && !serverKey.isEmpty {
            WorkspaceRegistry.shared.setClientTransferActive(serverKey: serverKey, client: activeClient, delta: 1)
        }
        defer {
            if !acquired.isDedicated && !serverKey.isEmpty {
                WorkspaceRegistry.shared.setClientTransferActive(serverKey: serverKey, client: activeClient, delta: -1)
            }
        }
        do {
            let received = try await activeClient.downloadFile(
                item: item,
                to: localURL,
                resumeOffset: resumeOffset,
                progress: { [weak self] done, total in
                    guard throttle.shouldEmit(done: done, total: total) else { return }
                    Task { @MainActor in
                        let elapsed = max(0.05, Date().timeIntervalSince(startTime))
                        let speed = Double(max(0, done - resumeOffset)) / elapsed
                        self?.workspace?.updateTask(taskID) { t in
                            t.transferredBytes = done
                            if total > 0 { t.totalBytes = total }
                            t.bytesPerSecond = speed
                        }
                    }
                },
                log: { [weak self] dir, msg in
                    Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                }
            )
            workspace?.updateTask(taskID) { t in
                t.transferredBytes = received
                t.totalBytes = max(t.totalBytes, received)
                t.status = .completed
                t.completedAt = Date()
                t.note = settings.preserveRemoteTimestamp ? settings.t("vm.syncedRemoteTime") : nil
            }
            workspace?.localSearchIndexStore.upsertPath(localURL.path, isDirectory: false)
            workspace?.persistTransfers()
            workspace?.scheduleRefreshAllLocalPanes()
            return true
        } catch is CancellationError {
            cancelledTaskIDs.remove(taskID)
            workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            workspace?.persistTransfers()
            return false
        } catch {
            if cancelledTaskIDs.remove(taskID) != nil || Task.isCancelled {
                workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            } else {
                workspace?.updateTask(taskID) { t in
                    t.status = .failed
                    t.bytesPerSecond = 0
                    t.errorMessage = error.localizedDescription
                }
            }
            workspace?.persistTransfers()
            return false
        }
    }

    func enqueueUploads(urls: [URL], targetRemoteDir: String? = nil) {
        guard isConnected, let client, let ws = workspace else {
            workspace?.showToast(settings.t("vm.connectFirst"))
            return
        }
        noteForegroundTransferTriggered()
        let destDir = targetRemoteDir ?? remotePath
        let serverKey = activeProfile?.snapshotServerKey
        let filterEnabled = settings.filterMacJunkOnUpload
        ws.showBottomDrawer = true
        ws.activeDrawerTab = 0

        var skippedCount = 0
        var dirsToCreate: [String] = []
        var queuedFiles: [(URL, String)] = []

        func collect(url: URL, remoteBase: String, depth: Int) {
            guard depth <= 32 else {
                ws.appendLog(.info, "已跳过超过 32 层嵌套的目录：\(url.lastPathComponent)")
                return
            }
            let name = url.lastPathComponent
            if UploadFilter.shouldSkip(fileName: name, filterEnabled: filterEnabled) {
                skippedCount += 1
                ws.appendLog(.info, settings.tf("vm.skippedJunkFile", name))
                return
            }
            let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
            var existsDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &existsDir) else { return }
            if vals?.isSymbolicLink == true && existsDir.boolValue {
                ws.appendLog(.info, "已跳过符号链接目录以避免循环递归：\(name)")
                return
            }
            let targetPath = ListingParser.joinRemotePath(remoteBase, child: name)
            if existsDir.boolValue {
                if activeProfile?.protocolType == .tftp {
                    ws.showToast(settings.t("vm.uploadFailed").replacingOccurrences(of: "%@", with: "TFTP 协议不支持上传文件夹"))
                    return
                }
                dirsToCreate.append(targetPath)
                if let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []) {
                    for child in children {
                        collect(url: child, remoteBase: targetPath, depth: depth + 1)
                    }
                }
            } else {
                queuedFiles.append((url, targetPath))
            }
        }

        for url in urls {
            collect(url: url, remoteBase: destDir, depth: 0)
        }

        if skippedCount > 0 {
            ws.showToast(settings.tf("vm.skippedJunkCount", skippedCount))
        }

        if !dirsToCreate.isEmpty {
            let capturedDirs = dirsToCreate
            let isEmptyFolderOnly = queuedFiles.isEmpty
            enqueueSerialOp(id: UUID()) { [weak self] in
                guard let self else { return }
                var createdAny = false
                for dirPath in capturedDirs {
                    do {
                        if let profile = self.activeProfile {
                            try await self.recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                                try await activeClient.createDirectory(path: dirPath) { [weak self] d, m in
                                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                                }
                            }
                        } else {
                            try await client.createDirectory(path: dirPath) { [weak self] d, m in
                                Task { @MainActor in self?.workspace?.appendLog(d, m) }
                            }
                        }
                        createdAny = true
                        if let serverKey = self.activeProfile?.snapshotServerKey {
                            let name = (dirPath as NSString).lastPathComponent
                            self.remoteIndexStore.upsertItem(
                                serverKey: serverKey,
                                item: RemoteItem(name: name, path: dirPath, isDirectory: true, size: 0, modifiedAt: Date()),
                                persist: false
                            )
                        }
                    } catch {
                        // Directory may already exist (550/EEXIST); log warning without inserting a phantom folder.
                        self.workspace?.appendLog(.info, "创建目录 \(dirPath)：\(error.localizedDescription)")
                    }
                }
                if createdAny, let serverKey = self.activeProfile?.snapshotServerKey {
                    self.remoteIndexStore.flushAsync(serverKey: serverKey)
                    self.refreshRemoteIndexStats()
                    self.refreshCachedRemoteFolderSizes()
                    self.remoteIndexRevision &+= 1
                }
                if isEmptyFolderOnly && self.canListDirectory {
                    await self.refreshRemote()
                    self.workspace?.notifyRemoteMutation(
                        serverKey: self.activeProfile?.snapshotServerKey,
                        path: destDir,
                        originPaneID: self.id
                    )
                }
            }
        }

        for (fileURL, rPath) in queuedFiles {
            let size = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let policy = settings.defaultConflictPolicy
            let task = TransferTask(
                direction: .upload,
                fileName: fileURL.lastPathComponent,
                localURL: fileURL,
                remotePath: rPath,
                totalBytes: size,
                conflictPolicy: policy,
                sourceServerKey: serverKey
            )
            ws.insertTransfer(task)
            let taskID = task.id
            enqueueSerialOp(id: taskID) { [weak self] in
                guard let self else { return }
                await self.executeUpload(taskID: taskID, client: client, localURL: fileURL, remotePath: rPath, conflictPolicy: policy)
            }
        }
    }

    private func resolveExistingRemoteFile(client: any RemoteClient, remotePath: String) async -> RemoteItem? {
        let normPath = ListingParser.normalizeRemotePath(remotePath)
        let parentDir = ListingParser.parentRemotePath(of: normPath)
        if ListingParser.normalizeRemotePath(self.remotePath) == parentDir,
           let match = remoteItems.first(where: { ListingParser.normalizeRemotePath($0.path) == normPath && !$0.isDirectory }) {
            return match
        }
        if let serverKey = activeProfile?.snapshotServerKey,
           let cached = remoteIndexStore.cachedItems(serverKey: serverKey, dirPath: parentDir),
           let match = cached.first(where: { ListingParser.normalizeRemotePath($0.path) == normPath && !$0.isDirectory }) {
            return match
        }
        if let listing = try? await client.listDirectory(path: parentDir, encodingOverride: encodingOverride, log: { _, _ in }) {
            return listing.items.first(where: { ListingParser.normalizeRemotePath($0.path) == normPath && !$0.isDirectory })
        }
        return nil
    }

    private func executeUpload(taskID: UUID, client: any RemoteClient, localURL: URL, remotePath: String, conflictPolicy: TransferConflictPolicy) async {
        let startTime = Date()
        let throttle = TransferProgressThrottle()
        workspace?.updateTask(taskID) { $0.status = .running }
        workspace?.persistTransfers()

        var resumeOffset: Int64 = 0
        if conflictPolicy != .overwrite && canListDirectory {
            let localAttrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
            let localSize = (localAttrs?[.size] as? NSNumber)?.int64Value ?? 0
            let localDate = localAttrs?[.modificationDate] as? Date
            if let existing = await resolveExistingRemoteFile(client: client, remotePath: remotePath) {
                switch conflictPolicy {
                case .skip:
                    workspace?.updateTask(taskID) { t in
                        t.status = .skipped
                        t.bytesPerSecond = 0
                        t.note = self.settings.t("status.skipped")
                    }
                    workspace?.persistTransfers()
                    return
                case .overwriteIfNewer:
                    if let ld = localDate, let rd = existing.modifiedAt, ld <= rd {
                        workspace?.updateTask(taskID) { t in
                            t.status = .skipped
                            t.bytesPerSecond = 0
                            t.note = self.settings.t("status.skipped")
                        }
                        workspace?.persistTransfers()
                        return
                    }
                case .resume:
                    if localSize > 0 && existing.size == localSize {
                        workspace?.updateTask(taskID) { t in
                            t.status = .skipped
                            t.transferredBytes = localSize
                            t.bytesPerSecond = 0
                            t.note = self.settings.t("status.skipped")
                        }
                        workspace?.persistTransfers()
                        return
                    } else if existing.size > 0 && existing.size < localSize {
                        resumeOffset = existing.size
                        workspace?.updateTask(taskID) { $0.transferredBytes = existing.size }
                    }
                case .overwrite:
                    break
                }
            }
        }

        let capturedResumeOffset = resumeOffset
        let acquired = await acquireTransferClient(fallback: client)
        let activeClient = acquired.client
        let serverKeyForLease = activeProfile?.snapshotServerKey ?? ""
        if !acquired.isDedicated && !serverKeyForLease.isEmpty {
            WorkspaceRegistry.shared.setClientTransferActive(serverKey: serverKeyForLease, client: activeClient, delta: 1)
        }
        defer {
            if !acquired.isDedicated && !serverKeyForLease.isEmpty {
                WorkspaceRegistry.shared.setClientTransferActive(serverKey: serverKeyForLease, client: activeClient, delta: -1)
            }
        }
        do {
            let outcome = try await activeClient.uploadFile(
                from: localURL,
                toRemotePath: remotePath,
                resumeOffset: capturedResumeOffset,
                progress: { [weak self] sent, total in
                    guard throttle.shouldEmit(done: sent, total: total) else { return }
                    Task { @MainActor in
                        let elapsed = max(0.05, Date().timeIntervalSince(startTime))
                        self?.workspace?.updateTask(taskID) { t in
                            t.transferredBytes = sent
                            if total > 0 { t.totalBytes = total }
                            t.bytesPerSecond = Double(max(0, sent - capturedResumeOffset)) / elapsed
                        }
                    }
                },
                log: { [weak self] dir, msg in
                    Task { @MainActor in self?.workspace?.appendLog(dir, msg) }
                }
            )
            workspace?.updateTask(taskID) { t in
                t.transferredBytes = outcome.bytesSent
                t.status = .completed
                t.isVerifiedUpload = outcome.verifiedByServer
                t.note = outcome.verificationNote
                t.completedAt = Date()
            }
            workspace?.persistTransfers()
            if let serverKey = activeProfile?.snapshotServerKey {
                let normPath = ListingParser.normalizeRemotePath(remotePath)
                let uploadedItem = RemoteItem(
                    name: (normPath as NSString).lastPathComponent,
                    path: normPath,
                    isDirectory: false,
                    size: outcome.bytesSent,
                    modifiedAt: Date()
                )
                remoteIndexStore.upsertItem(serverKey: serverKey, item: uploadedItem, persist: false)
                remoteIndexStore.flushAsync(serverKey: serverKey)
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                remoteIndexRevision &+= 1
            }
            if canListDirectory {
                await refreshRemote()
                workspace?.notifyRemoteMutation(
                    serverKey: activeProfile?.snapshotServerKey,
                    path: ListingParser.parentRemotePath(of: remotePath),
                    originPaneID: id
                )
            }
        } catch is CancellationError {
            cancelledTaskIDs.remove(taskID)
            workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            workspace?.persistTransfers()
        } catch {
            if cancelledTaskIDs.remove(taskID) != nil || Task.isCancelled {
                workspace?.updateTask(taskID) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
            } else {
                workspace?.updateTask(taskID) { t in
                    t.status = .failed
                    t.bytesPerSecond = 0
                    t.errorMessage = error.localizedDescription
                }
            }
            workspace?.persistTransfers()
        }
    }

    func retryTransfer(_ task: TransferTask) {
        guard let client, isConnected else { return }
        guard task.status != .running && task.status != .queued else { return }
        cancelledTaskIDs.remove(task.id)
        noteForegroundTransferTriggered()
        workspace?.updateTask(task.id) {
            $0.status = .queued
            $0.errorMessage = nil
        }
        workspace?.persistTransfers()
        if task.direction == .download {
            let fakeItem = RemoteItem(
                name: task.fileName,
                rawNameBytes: task.rawRemoteNameBytes,
                path: task.remotePath,
                isDirectory: false,
                size: task.totalBytes,
                modifiedAt: task.remoteModifiedAt
            )
            var resumeOffset: Int64 = 0
            if task.conflictPolicy == .resume || settings.defaultConflictPolicy == .resume,
               let attrs = try? FileManager.default.attributesOfItem(atPath: task.localURL.path),
               let localSize = (attrs[.size] as? NSNumber)?.int64Value {
                if task.totalBytes > 0 && localSize == task.totalBytes {
                    workspace?.updateTask(task.id) { t in
                        t.status = .skipped
                        t.transferredBytes = localSize
                        t.note = self.settings.t("vm.localUpToDate")
                    }
                    workspace?.persistTransfers()
                    return
                }
                if localSize > 0 && localSize < task.totalBytes {
                    resumeOffset = localSize
                }
            }
            let capturedOffset = resumeOffset
            enqueueSerialOp(id: task.id) { [weak self] in
                guard let self else { return }
                await self.executeDownload(taskID: task.id, client: client, item: fakeItem, localURL: task.localURL, resumeOffset: capturedOffset)
            }
        } else {
            let policy = task.conflictPolicy
            enqueueSerialOp(id: task.id) { [weak self] in
                guard let self else { return }
                await self.executeUpload(taskID: task.id, client: client, localURL: task.localURL, remotePath: task.remotePath, conflictPolicy: policy)
            }
        }
    }

    // MARK: - TFTP Direct Transfers

    func tftpPull() async {
        guard client != nil, activeProfile?.protocolType == .tftp else { return }
        let name = tftpRemoteGetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRel = String(name.drop(while: { $0 == "/" }))
        guard !cleanRel.isEmpty else { workspace?.showToast(settings.t("vm.enterRemoteFile")); return }
        let safeFile = ListingParser.safeLocalComponent((cleanRel as NSString).lastPathComponent) ?? "tftp_download"
        let item = RemoteItem(name: safeFile, path: "/\(cleanRel)", isDirectory: false)
        requestDownloads(items: [item])
    }

    func tftpPush(localURL: URL) async {
        guard let client, isConnected, activeProfile?.protocolType == .tftp, let ws = workspace else {
            workspace?.showToast(settings.t("vm.connectTFTPFirst"))
            return
        }
        let name = localURL.lastPathComponent
        if UploadFilter.shouldSkip(fileName: name, filterEnabled: settings.filterMacJunkOnUpload) {
            ws.appendLog(.info, settings.tf("vm.skippedJunkFile", name))
            ws.showToast(settings.tf("vm.skippedJunkFile", name))
            return
        }
        let custom = tftpRemotePutName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = String(custom.drop(while: { $0 == "/" }))
        let targetName = stripped.isEmpty ? name : stripped
        let size = ((try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        ws.showBottomDrawer = true
        ws.activeDrawerTab = 0
        let task = TransferTask(
            direction: .upload,
            fileName: targetName,
            localURL: localURL,
            remotePath: "/\(targetName)",
            totalBytes: size,
            conflictPolicy: settings.defaultConflictPolicy,
            sourceServerKey: activeProfile?.snapshotServerKey
        )
        ws.insertTransfer(task)
        enqueueSerialOp(id: task.id) { [weak self] in
            guard let self else { return }
            await self.executeUpload(taskID: task.id, client: client, localURL: localURL, remotePath: "/\(targetName)", conflictPolicy: .overwrite)
        }
    }

    // MARK: - Remote File Actions

    func createRemoteFolder(name rawName: String) async {
        guard isConnected, let profile = activeProfile else { return }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard ListingParser.safeLocalComponent(name) != nil else {
            workspace?.showToast(settings.t("vm.invalidName"))
            return
        }
        let target = ListingParser.joinRemotePath(remotePath, child: name)
        do {
            try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                try await activeClient.createDirectory(path: target) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
            }
            if let serverKey = activeProfile?.snapshotServerKey {
                remoteIndexStore.upsertItem(
                    serverKey: serverKey,
                    item: RemoteItem(name: name, path: target, isDirectory: true, size: 0, modifiedAt: Date()),
                    persist: false
                )
                remoteIndexStore.flushAsync(serverKey: serverKey)
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                remoteIndexRevision &+= 1
            }
            await refreshRemote()
            workspace?.notifyRemoteMutation(serverKey: activeProfile?.snapshotServerKey, path: remotePath, originPaneID: id)
        } catch {
            workspace?.showToast(settings.tf("vm.createFolderFailed", error.localizedDescription))
        }
    }

    func deleteRemoteItems(_ targets: [RemoteItem]) async {
        guard isConnected, let profile = activeProfile, !targets.isEmpty else { return }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        let serverKey = profile.snapshotServerKey
        let isS3 = (profile.protocolType == .s3)
        for item in targets {
            do {
                try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                    if item.isDirectory && !item.isSymlink {
                        try await self.deleteDirectoryRecursively(item: item, client: activeClient, preferListFirst: isS3, depth: 0)
                    } else {
                        try await activeClient.deleteItem(item: item) { [weak self] d, m in
                            Task { @MainActor in self?.workspace?.appendLog(d, m) }
                        }
                    }
                }
                if item.isDirectory && !item.isSymlink {
                    remoteIndexStore.removeSubtree(serverKey: serverKey, pathPrefix: item.path, persist: false)
                } else {
                    remoteIndexStore.removeEntry(serverKey: serverKey, item: item, persist: false)
                }
            } catch {
                workspace?.showToast(settings.tf("vm.deleteFailed", item.name, error.localizedDescription))
            }
        }
        remoteIndexStore.flushAsync(serverKey: serverKey)
        refreshRemoteIndexStats()
        refreshCachedRemoteFolderSizes()
        remoteIndexRevision &+= 1
        await refreshRemote()
        workspace?.notifyRemoteMutation(serverKey: serverKey, path: remotePath, originPaneID: id)
    }

    private func deleteDirectoryRecursively(item: RemoteItem, client: any RemoteClient, preferListFirst: Bool, depth: Int) async throws {
        guard depth <= 16 else {
            throw YuanFTPError.protocolError(nil, "目录层级过深，已中止递归删除：\(item.name)")
        }
        if !preferListFirst {
            do {
                try await client.deleteItem(item: item) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
                return
            } catch {
                // Fall through to recursive list & delete for non-empty directories.
            }
        }
        let listing = try await client.listDirectory(path: item.path, encodingOverride: encodingOverride) { [weak self] d, m in
            Task { @MainActor in self?.workspace?.appendLog(d, m) }
        }
        for child in listing.items {
            if child.isDirectory && !child.isSymlink {
                try await deleteDirectoryRecursively(item: child, client: client, preferListFirst: preferListFirst, depth: depth + 1)
            } else {
                try await client.deleteItem(item: child) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
            }
        }
        try await client.deleteItem(item: item) { [weak self] d, m in
            Task { @MainActor in self?.workspace?.appendLog(d, m) }
        }
    }

    func performRename(target item: RemoteItem, newName rawName: String) async {
        guard isConnected, let profile = activeProfile else { return }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != item.name else { return }
        guard ListingParser.safeLocalComponent(name) != nil else {
            workspace?.showToast(settings.t("vm.invalidName"))
            return
        }
        let parent = ListingParser.parentRemotePath(of: item.path)
        let newPath = ListingParser.joinRemotePath(parent, child: name)
        do {
            try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                try await activeClient.renameItem(item: item, toNewPath: newPath) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
            }
            if let serverKey = activeProfile?.snapshotServerKey {
                let effectiveEnc: RemoteEncodingOption = (settings.uploadFilenameEncoding == .utf8Only)
                    ? .utf8
                    : (diagnostics.activeEncoding == .auto ? .utf8 : diagnostics.activeEncoding)
                let newRawBytes = EncodingDetector.encodeRemoteFilename(name, encoding: effectiveEnc)
                remoteIndexStore.renameEntry(serverKey: serverKey, oldItem: item, newPath: newPath, newName: name, newRawNameBytes: newRawBytes, persist: false)
                remoteIndexStore.flushAsync(serverKey: serverKey)
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                remoteIndexRevision &+= 1
            }
            await refreshRemote()
            workspace?.notifyRemoteMutation(serverKey: activeProfile?.snapshotServerKey, path: parent, originPaneID: id)
        } catch {
            workspace?.showToast(settings.tf("vm.renameFailed", error.localizedDescription))
        }
    }

    func sendRawCommand(_ rawCmd: String) async {
        guard let client, isConnected else { return }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        do {
            _ = try await client.sendRawCommand(cmd) { [weak self] d, m in
                Task { @MainActor in self?.workspace?.appendLog(d, m) }
            }
        } catch {
            workspace?.appendLog(.error, error.localizedDescription)
        }
    }

    // MARK: - Preview & Live Edit

    func openPreviewOrEdit(item: RemoteItem) async {
        guard isConnected, let profile = activeProfile else { return }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("YuanFTPPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let safeName = ListingParser.safeLocalComponent(item.name) ?? "preview.\(item.fileExtension.isEmpty ? "txt" : item.fileExtension)"
        let tempURL = tempDir.appendingPathComponent("\(UUID().uuidString.prefix(6))_\(safeName)")

        do {
            _ = try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                try await activeClient.downloadFile(item: item, to: tempURL, resumeOffset: 0, progress: { _, _ in }) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
            }
            if let data = try? Data(contentsOf: tempURL),
               AppSettings.isLikelyTextData(data, fileExtension: item.fileExtension) {
                let detected = EncodingDetector.detect(bytes: data)
                let str = EncodingDetector.decode(data, using: detected.encoding)
                if !str.isEmpty || data.isEmpty {
                    let effectiveEnc: RemoteEncodingOption = detected.isTentativeASCII ? .utf8 : detected.encoding
                    workspace?.previewContext = PreviewEditContext(
                        sourceRemotePaneID: id,
                        sourceServerKey: activeProfile?.snapshotServerKey,
                        remoteItem: item,
                        localTempURL: tempURL,
                        initialText: str,
                        originalEncoding: effectiveEnc,
                        isTextEditable: true
                    )
                    return
                }
            }
            NSWorkspace.shared.open(tempURL)
            workspace?.showToast(settings.tf("vm.previewOpened", item.name))
        } catch {
            workspace?.showToast(settings.tf("vm.previewFailed", error.localizedDescription))
        }
    }

    func savePreviewAndUpload(context: PreviewEditContext, newText: String) async -> Bool {
        guard isConnected, let profile = activeProfile else {
            workspace?.showToast(settings.t("vm.connectFirst"))
            return false
        }
        let fgToken = beginForegroundOperation()
        defer { endForegroundOperation(fgToken) }
        do {
            let encoded = newText.data(using: context.originalEncoding.stringEncoding) ?? Data(newText.utf8)
            try encoded.write(to: context.localTempURL, options: .atomic)
            _ = try await recoverSlotAndRetryIfNeeded(profile: profile) { activeClient in
                try await activeClient.uploadFile(from: context.localTempURL, toRemotePath: context.remoteItem.path, resumeOffset: 0, progress: { _, _ in }) { [weak self] d, m in
                    Task { @MainActor in self?.workspace?.appendLog(d, m) }
                }
            }
            if let serverKey = activeProfile?.snapshotServerKey {
                let updated = RemoteItem(
                    name: context.remoteItem.name,
                    rawNameBytes: context.remoteItem.rawNameBytes,
                    path: context.remoteItem.path,
                    isDirectory: false,
                    isSymlink: context.remoteItem.isSymlink,
                    symlinkTarget: context.remoteItem.symlinkTarget,
                    size: Int64(encoded.count),
                    modifiedAt: Date(),
                    permissions: context.remoteItem.permissions
                )
                remoteIndexStore.upsertItem(serverKey: serverKey, item: updated, persist: false)
                remoteIndexStore.flushAsync(serverKey: serverKey)
                refreshRemoteIndexStats()
                refreshCachedRemoteFolderSizes()
                remoteIndexRevision &+= 1
            }
            workspace?.showToast(settings.tf("vm.savedUploaded", context.remoteItem.name))
            await refreshRemote()
            workspace?.notifyRemoteMutation(
                serverKey: activeProfile?.snapshotServerKey,
                path: ListingParser.parentRemotePath(of: context.remoteItem.path),
                originPaneID: id
            )
            return true
        } catch {
            workspace?.showToast(settings.tf("vm.uploadFailed", error.localizedDescription))
            return false
        }
    }
}
