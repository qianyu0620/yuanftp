import Foundation
import SwiftUI
import AppKit
import Combine
import YuanFTPCore

enum WorkspaceSide {
    case local
    case remote
}

struct LocalFileItem: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64
    var calculatedSize: Int64?
    var isCalculatingSize: Bool
    let modifiedAt: Date?
    let relativePath: String?
    let isInCurrentFolder: Bool

    init(
        url: URL,
        name: String,
        isDirectory: Bool,
        size: Int64,
        calculatedSize: Int64? = nil,
        isCalculatingSize: Bool = false,
        modifiedAt: Date?,
        relativePath: String? = nil,
        isInCurrentFolder: Bool = false
    ) {
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.calculatedSize = calculatedSize
        self.isCalculatingSize = isCalculatingSize
        self.modifiedAt = modifiedAt
        self.relativePath = relativePath
        self.isInCurrentFolder = isInCurrentFolder
    }

    var sortableSize: Int64 {
        isDirectory ? (calculatedSize ?? -1) : size
    }

    var formattedSize: String {
        if isDirectory {
            if let s = calculatedSize {
                return ByteSizeFormatter.format(s)
            }
            return isCalculatingSize ? "..." : "--"
        }
        return ByteSizeFormatter.format(size)
    }

    var sortableModifiedTime: TimeInterval {
        modifiedAt?.timeIntervalSince1970 ?? -1
    }
}

extension Notification.Name {
    static let yuanFTPProfilesDidChange = Notification.Name("com.yuanftp.profilesDidChange")
    static let yuanFTPSubscriptionsDidChange = Notification.Name("com.yuanftp.subscriptionsDidChange")
}

struct LocalPaneState: Identifiable, Hashable {
    let id: UUID
    var directoryURL: URL
    var pathInput: String
    var searchQuery: String {
        didSet { rebuildDisplayedItems() }
    }
    var items: [LocalFileItem] {
        didSet { rebuildDisplayedItems() }
    }
    var selectedIDs: Set<String>
    var sortField: FileSortField {
        didSet { rebuildDisplayedItems() }
    }
    var sortAscending: Bool {
        didSet { rebuildDisplayedItems() }
    }
    var backHistory: [URL] = []
    var forwardHistory: [URL] = []
    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }
    private(set) var displayedItems: [LocalFileItem] = []

    init(
        id: UUID = UUID(),
        directoryURL: URL,
        searchQuery: String = "",
        items: [LocalFileItem] = [],
        selectedIDs: Set<String> = [],
        sortField: FileSortField = .defaultOrder,
        sortAscending: Bool = true
    ) {
        self.id = id
        self.directoryURL = directoryURL
        self.pathInput = directoryURL.path
        self.searchQuery = searchQuery
        self.items = items
        self.selectedIDs = selectedIDs
        self.sortField = sortField
        self.sortAscending = sortAscending
        rebuildDisplayedItems()
    }

    static func == (lhs: LocalPaneState, rhs: LocalPaneState) -> Bool {
        lhs.id == rhs.id &&
        lhs.directoryURL == rhs.directoryURL &&
        lhs.pathInput == rhs.pathInput &&
        lhs.searchQuery == rhs.searchQuery &&
        lhs.items == rhs.items &&
        lhs.selectedIDs == rhs.selectedIDs &&
        lhs.sortField == rhs.sortField &&
        lhs.sortAscending == rhs.sortAscending
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(directoryURL)
        hasher.combine(pathInput)
        hasher.combine(searchQuery)
        hasher.combine(items)
        hasher.combine(selectedIDs)
        hasher.combine(sortField)
        hasher.combine(sortAscending)
    }

    private mutating func rebuildDisplayedItems() {
        let sorted = sortedItems
        guard let prepared = FuzzyMatcher.prepare(searchQuery) else {
            displayedItems = sorted
            return
        }
        var scored: [(item: LocalFileItem, score: Int)] = []
        for item in sorted {
            let py = FuzzyMatcher.pinyinKeys(for: item.name)
            if let s = FuzzyMatcher.score(
                prepared: prepared,
                name: item.name,
                path: item.url.path,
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
        displayedItems = scored.map(\.item)
    }

    var sortedItems: [LocalFileItem] {
        items.sorted { lhs, rhs in
            switch sortField {
            case .defaultOrder:
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .name:
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp == .orderedSame { return lhs.id < rhs.id }
                return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case .size:
                if lhs.sortableSize != rhs.sortableSize {
                    return sortAscending ? (lhs.sortableSize < rhs.sortableSize) : (lhs.sortableSize > rhs.sortableSize)
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .modified:
                if lhs.sortableModifiedTime != rhs.sortableModifiedTime {
                    return sortAscending ? (lhs.sortableModifiedTime < rhs.sortableModifiedTime) : (lhs.sortableModifiedTime > rhs.sortableModifiedTime)
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }
}

struct PendingDownloadPrompt: Identifiable {
    let id = UUID()
    let sourceRemotePaneID: UUID
    let items: [RemoteItem]
    let openWhenDone: Bool
    let useMultiEndpoint: Bool
}

struct PreviewEditContext: Identifiable {
    let id = UUID()
    let sourceRemotePaneID: UUID
    let sourceServerKey: String?
    let remoteItem: RemoteItem
    let localTempURL: URL
    let initialText: String
    let originalEncoding: RemoteEncodingOption
    let isTextEditable: Bool
}

@MainActor
final class WorkspaceViewModel: ObservableObject {
    let windowID = UUID()

    // Shared Singleton Stores (prevents multi-window JSON disk clobbering)
    internal let profileStore = ProfileStore.shared
    internal let vault = CredentialVault.shared
    internal let snapshotStore = DirectorySnapshotStore.shared
    internal let subscriptionStore = FolderSubscriptionStore.shared
    internal let remoteIndexStore = RemoteSearchIndexStore.shared
    internal let localFolderSizeStore = LocalFolderSizeStore.shared
    internal let historyStore = TransferHistoryStore.shared
    internal let settings = AppSettings.shared

    // Profiles & Storage
    @Published var profiles: [ConnectionProfile] = []
    @Published var selectedProfileID: UUID?

    // Remote Multi-Pane Sessions (1–4 side-by-side in right column)
    @Published var remotePanes: [RemotePaneSession] = []
    @Published var activeRemotePaneID: UUID = UUID()
    private var remotePaneCancellables: [UUID: AnyCancellable] = [:]

    // Inline Side-by-Side Global Search Sub-Panes
    @Published var showRemoteGlobalSearch: Bool = false
    @Published var globalRemoteTargetPaneID: UUID?
    @Published var showLocalGlobalSearch: Bool = false

    // Local Global Search (Whole-Mac Spotlight + Tiered Background Index)
    @Published var globalLocalSearchQuery: String = ""
    @Published var globalLocalTargetPaneID: UUID?
    @Published var globalLocalSearchResults: [LocalFileItem] = []
    @Published var isSearchingGlobalLocal: Bool = false
    @Published var isBuildingLocalIndex: Bool = false
    @Published var localIndexPhase: Int = 0
    @Published var localIndexCurrentPath: String = ""
    @Published var globalLocalSearchProgress: Double = 0.0
    @Published var globalLocalSearchScannedCount: Int = 0
    @Published var globalLocalSearchCompleted: Bool = false
    @Published var localIndexPaused: Bool = false

    // Local Multi-Pane Browser (1–4 persistent folders)
    @Published var localPanes: [LocalPaneState] = []
    @Published var activeLocalPaneID: UUID = UUID()
    @Published var focusedSide: WorkspaceSide = .local
    @Published var pendingDownloadPrompt: PendingDownloadPrompt?

    // Transfers & Logs (shared across all remote panes in this window)
    @Published var transfers: [TransferTask] = []
    @Published var logs: [LogEntry] = []
    @Published var rawCommandText: String = ""
    @Published var showBottomDrawer = false
    @Published var activeDrawerTab: Int = 0 // 0 = Transfers, 1 = Console

    // Sheets & Alerts
    @Published var showConnectionSheet = false
    @Published var editingProfile: ConnectionProfile = ConnectionProfile()
    @Published var editingProfileSecret: String = ""
    @Published var showNewFolderAlert = false
    @Published var newFolderName = ""
    @Published var newFolderRemotePaneID: UUID?
    @Published var showNewLocalFolderAlert = false
    @Published var newLocalFolderName = ""
    @Published var newLocalFolderPaneID: UUID?
    @Published var showRenameAlert = false
    @Published var renameItemTarget: RemoteItem?
    @Published var renameRemotePaneID: UUID?
    @Published var renameText = ""
    @Published var showDeleteConfirmAlert = false
    @Published var pendingDeleteItems: [RemoteItem] = []
    @Published var pendingDeleteRemotePaneID: UUID?
    @Published var subfolderSheetRemotePaneID: UUID?
    @Published var showSubfolderSheet = false
    @Published var subscriptionRevision: Int = 0
    @Published var subscriptionSheetRemotePaneID: UUID?
    @Published var showSubscriptionSheet = false
    @Published var globalSubscriptionResultsByServer: [String: [SubscribedFolderCheckResult]] = [:]
    @Published var isCheckingAllSubscriptions: Bool = false
    @Published var globalSubscriptionProgressText: String = ""
    @Published var showGlobalSubscriptionBanner: Bool = false
    @Published var activeGlobalScanningSubID: String? = nil
    @Published var activeGlobalScanningSubpath: String = ""
    @Published var activeGlobalScanningDirCount: Int = 0
    internal var knownSingleSlotHosts: Set<String> {
        get { WorkspaceRegistry.shared.knownSingleSlotHosts }
        set { WorkspaceRegistry.shared.knownSingleSlotHosts = newValue }
    }
    internal var inFlightServerSubscriptionScan: [String: Task<[SubscribedFolderCheckResult], Never>] = [:]
    internal var inFlightGlobalScanWorkersByServer: [String: [any RemoteClient]] = [:]
    internal var inFlightServerScanHostKey: [String: String] = [:]
    private var lastGlobalSubscriptionCheckAtByServer: [String: CFAbsoluteTime] = [:]
    private var manualGlobalSubscriptionTask: Task<Void, Never>?
    private var subscriptionsObserver: NSObjectProtocol?
    private var hasCleanedUpForClose = false
    private var localSearchGeneration: UInt64 = 0
    private var localSizeGeneration: [UUID: UInt64] = [:]
    @Published var activeUserGuideTab: UserGuideTab?
    @Published var previewContext: PreviewEditContext?
    @Published var showSettingsSheet = false
    @Published var toastMessage: String?

    var liveLocalIndexBuildProgress: (scanned: Int, progress: Double) {
        if let p = latestLocalCrawlProgress, !p.isCompleted {
            return (p.scannedCount, p.progress)
        }
        return (globalLocalSearchScannedCount, globalLocalSearchProgress)
    }

    func runAfterSheetDismiss(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            action()
        }
    }

    private var logSaveWorkItem: Task<Void, Never>?
    private var logFlushTask: Task<Void, Never>?
    private var pendingLogs: [LogEntry] = []
    private var localRefreshCoalesceTask: Task<Void, Never>?

    internal let localSearchIndexStore = LocalSearchIndexStore.shared
    private var localFSMonitor: LocalFileSystemMonitor?
    private var paneDirWatchers: [UUID: DispatchSourceFileSystemObject] = [:]
    private var paneDirWatchFDs: [UUID: Int32] = [:]
    private var localIndexCancelFlag = CancelFlag()
    private var localIndexTask: Task<Void, Never>?
    private var latestLocalCrawlProgress: LocalCrawlProgress?
    private var userStoppedLocalIndex = false
    private var localSizeTasks: [UUID: Task<Void, Never>] = [:]
    private var autoIndexSettingCancellable: AnyCancellable?
    private var localAutoIndexSettingCancellable: AnyCancellable?
    private var indexConcurrencySettingCancellable: AnyCancellable?
    private var globalLocalSearchTask: Task<Void, Never>?
    private var profilesObserver: NSObjectProtocol?
    private var launchSubscriptionTask: Task<Void, Never>?
    private var pendingConnectionTargetPaneID: UUID?
    private static var didRunLaunchSubscriptionCheck = false

    // MARK: - Active Remote Pane Convenience Accessors

    var activeRemotePane: RemotePaneSession {
        if let found = remotePanes.first(where: { $0.id == activeRemotePaneID }) {
            return found
        }
        return remotePanes[0]
    }

    func remotePane(id: UUID?) -> RemotePaneSession? {
        guard let id else { return nil }
        return remotePanes.first(where: { $0.id == id })
    }

    var subfolderSheetRemotePane: RemotePaneSession {
        remotePane(id: subfolderSheetRemotePaneID) ?? activeRemotePane
    }

    var subscriptionSheetRemotePane: RemotePaneSession {
        remotePane(id: subscriptionSheetRemotePaneID) ?? activeRemotePane
    }

    func hostCoordinationKey(for profile: ConnectionProfile) -> String {
        if profile.protocolType == .s3 {
            return "s3://\(profile.s3Endpoint.lowercased())/\(profile.s3Bucket.lowercased())"
        }
        return "\(profile.protocolType.rawValue)://\(profile.host.lowercased()):\(profile.port)"
    }

    func connectedPaneCountOnSameHost(as profile: ConnectionProfile) -> Int {
        let key = hostCoordinationKey(for: profile)
        return max(
            WorkspaceRegistry.shared.allConnectedPaneCount(onHostKey: key),
            remotePanes.filter { pane in
                guard pane.isConnected, let p = pane.activeProfile else { return false }
                return hostCoordinationKey(for: p) == key
            }.count
        )
    }

    func preemptGlobalSubscriptionScanForInteractiveConnect(forHostKey hostKey: String, targetServerKey: String? = nil) async {
        let matchingKeys = inFlightServerSubscriptionScan.keys.filter { key in
            (targetServerKey != nil && key == targetServerKey) || inFlightServerScanHostKey[key] == hostKey
        }
        guard !matchingKeys.isEmpty else { return }

        var tasksToAwait: [Task<[SubscribedFolderCheckResult], Never>] = []
        var workersToDisconnect: [any RemoteClient] = []
        for key in matchingKeys {
            if let task = inFlightServerSubscriptionScan.removeValue(forKey: key) {
                task.cancel()
                tasksToAwait.append(task)
            }
            if let workers = inFlightGlobalScanWorkersByServer.removeValue(forKey: key) {
                workersToDisconnect.append(contentsOf: workers)
            }
            inFlightServerScanHostKey.removeValue(forKey: key)
        }

        for worker in workersToDisconnect {
            await worker.disconnect()
        }
        for task in tasksToAwait {
            _ = await task.value
        }
        if !workersToDisconnect.isEmpty {
            // Brief grace pause so strict 1-slot servers reap the closed TCP session before interactive connect.
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func preemptGlobalSubscriptionScanForInteractiveConnect(profile: ConnectionProfile) async {
        let hostKey = hostCoordinationKey(for: profile)
        let targetServerKey = profile.snapshotServerKey
        await preemptGlobalSubscriptionScanForInteractiveConnect(forHostKey: hostKey, targetServerKey: targetServerKey)
        await WorkspaceRegistry.shared.preemptAllGlobalSubscriptionScans(forHostKey: hostKey)
    }

    func hasFreshCompleteGlobalSubscriptionResults(
        forServerKey serverKey: String,
        expectedSubs: [SubscribedFolder],
        maxAgeSeconds: TimeInterval = 600
    ) -> Bool {
        guard !expectedSubs.isEmpty else { return false }
        let lastCheck = lastGlobalSubscriptionCheckAtByServer[serverKey] ?? 0
        guard lastCheck > 0, (CFAbsoluteTimeGetCurrent() - lastCheck) <= maxAgeSeconds else {
            return false
        }
        guard let results = globalSubscriptionResultsByServer[serverKey], !results.isEmpty else {
            return false
        }
        let byID = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        return expectedSubs.allSatisfy { sub in
            byID[sub.id]?.isComplete == true
        }
    }

    func openSubscriptionSheet(paneID: UUID? = nil) {
        let targetPaneID = paneID ?? activeRemotePaneID
        subscriptionSheetRemotePaneID = targetPaneID
        showSubscriptionSheet = true

        if let pane = remotePane(id: targetPaneID),
           pane.isConnected,
           settings.enableDirectorySnapshots,
           !pane.subscribedFoldersForCurrentServer.isEmpty,
           !pane.isCheckingSubscriptions,
           !isCheckingAllSubscriptions {
            let byID = Dictionary(uniqueKeysWithValues: pane.subscriptionResults.map { ($0.id, $0) })
            let uncheckedOrIncompleteSubs = pane.subscribedFoldersForCurrentServer.filter { sub in
                guard let r = byID[sub.id] else { return true }
                return r.hasIncompleteWarning
            }
            if !uncheckedOrIncompleteSubs.isEmpty {
                pane.checkSubscribedFolders(
                    manual: false,
                    autoOpenSheetOnChanges: false,
                    isPeriodicWatch: false,
                    targetSubscriptions: uncheckedOrIncompleteSubs
                )
            }
        } else if !isCheckingAllSubscriptions && settings.enableDirectorySnapshots {
            let allSubs = subscriptionStore.allSubscriptions()
            guard !allSubs.isEmpty else { return }
            let missingInSession = allSubs.contains { sub in
                globalSubscriptionResult(serverKey: sub.serverKey, resultID: sub.id) == nil
            }
            let hasIncomplete = allSubs.contains { sub in
                globalSubscriptionResult(serverKey: sub.serverKey, resultID: sub.id)?.hasIncompleteWarning == true
            }
            if missingInSession || hasIncomplete {
                manualGlobalSubscriptionTask?.cancel()
                manualGlobalSubscriptionTask = Task { [weak self] in
                    await self?.checkAllSubscriptionsAcrossServers(isLaunchAuto: false)
                }
            }
        }
    }

    var hasAnyUnreadSubscriptionAlerts: Bool {
        if remotePanes.contains(where: { !$0.changedSubscriptionResults.isEmpty }) {
            return true
        }
        return globalSubscriptionResultsByServer.values.contains { list in
            list.contains(where: \.hasNotableAlert)
        }
    }

    var hasAnyGlobalSubscriptionChanges: Bool {
        hasAnyUnreadSubscriptionAlerts
    }

    func globalSubscriptionResult(serverKey: String, resultID: String) -> SubscribedFolderCheckResult? {
        globalSubscriptionResultsByServer[serverKey]?.first(where: { $0.id == resultID })
    }

    func checkAllSubscriptionsAcrossServers(isLaunchAuto: Bool = false) async {
        guard !isCheckingAllSubscriptions else { return }
        if isLaunchAuto {
            guard settings.enableDirectorySnapshots && settings.autoCheckSubscriptionsOnLaunch else { return }
        }
        let allSubs = subscriptionStore.allSubscriptions()
        guard !allSubs.isEmpty else { return }

        let grouped = Dictionary(grouping: allSubs, by: \.serverKey)
        isCheckingAllSubscriptions = true
        showGlobalSubscriptionBanner = true
        globalSubscriptionProgressText = ""
        activeGlobalScanningSubID = nil
        activeGlobalScanningSubpath = ""
        activeGlobalScanningDirCount = 0
        defer {
            isCheckingAllSubscriptions = false
            globalSubscriptionProgressText = ""
            activeGlobalScanningSubID = nil
            activeGlobalScanningSubpath = ""
            activeGlobalScanningDirCount = 0
        }

        let timeoutSec = settings.connectionTimeoutSeconds
        let maxDepth = max(settings.subfolderScanDepth, 64)
        let maxDirsPerSub = 10_000
        let baseMaxWorkers = min(4, max(2, settings.targetRemoteIndexWorkers))
        let missingMsg = settings.t("sub.errFolderMissing")
        let connectLimitMsg = settings.t("sub.errConnectLimited")
        let snapStore = snapshotStore
        let subStore = subscriptionStore
        let idxStore = remoteIndexStore

        // Snapshot targets per server and group by physical host+port so multiple accounts on the
        // same IP (e.g. per-IP 2-session limit) are checked strictly sequentially!
        var targetsByHost: [String: [(serverKey: String, subs: [SubscribedFolder], profile: ConnectionProfile, secret: String, openPane: RemotePaneSession?)]] = [:]
        for (serverKey, subs) in grouped.sorted(by: { $0.key < $1.key }) {
            guard let profile = savedProfile(forServerKey: serverKey),
                  profile.protocolType.supportsDirectoryListing else { continue }
            let secret = vault.getSecret(for: profile.id.uuidString) ?? ""
            let openPane = connectedPane(forServerKey: serverKey)
            let hostKey = hostCoordinationKey(for: profile)
            targetsByHost[hostKey, default: []].append((serverKey, subs, profile, secret, openPane))
        }

        var totalChecked = 0
        var totalChangedFolders = 0
        var totalIncompleteFolders = 0
        var totalScannedDirs = 0

        await withTaskGroup(of: [(String, [SubscribedFolderCheckResult])].self) { group in
            for (hostKey, hostTargets) in targetsByHost.sorted(by: { $0.key < $1.key }) {
                let multipleAccountsOnHost = hostTargets.count > 1
                group.addTask { @MainActor [weak self] in
                    guard let self else { return [] }
                    var hostResults: [(String, [SubscribedFolderCheckResult])] = []
                    for target in hostTargets {
                        if Task.isCancelled { break }
                        let serverKey = target.serverKey
                        if let openPane = target.openPane {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                var resumed = false
                                openPane.checkSubscribedFolders(manual: false, autoOpenSheetOnChanges: false, isPeriodicWatch: true) {
                                    if !resumed {
                                        resumed = true
                                        cont.resume()
                                    }
                                }
                            }
                            hostResults.append((serverKey, openPane.subscriptionResults))
                        } else {
                            let profile = target.profile
                            let subs = target.subs
                            let secret = target.secret
                            let otherPaneOnHost = self.connectedPaneCountOnSameHost(as: profile) > 0
                            let forceSingle = multipleAccountsOnHost || otherPaneOnHost || self.knownSingleSlotHosts.contains(hostKey)
                            let preferSeq = profile.protocolType.isFTPFamily
                            let progressThrottle = CFAbsoluteTimeGetCurrent()
                            let lastProgressRef = TimestampThrottleBox(initial: progressThrottle - 1.0)
                            let scanTask = Task<[SubscribedFolderCheckResult], Never> { [weak self] in
                                let outcome = await SubscriptionScanner.scanServer(
                                    profile: profile,
                                    workerProfile: profile,
                                    secret: secret,
                                    subscriptions: subs,
                                    existingClient: nil,
                                    canUseMainClient: false,
                                    encodingOverride: profile.preferredEncoding,
                                    timeoutSeconds: timeoutSec,
                                    maxWorkers: (forceSingle || preferSeq) ? 1 : baseMaxWorkers,
                                    maxDepth: maxDepth,
                                    maxDirsPerSubscription: maxDirsPerSub,
                                    forceSingleConnection: forceSingle,
                                    preferSingleConnectionSequential: preferSeq,
                                    baselineOnly: false,
                                    folderMissingMessage: missingMsg,
                                    connectionLimitMessage: connectLimitMsg,
                                    snapshotStore: snapStore,
                                    subscriptionStore: subStore,
                                    remoteIndexStore: idxStore,
                                    onProgress: { [weak self] prog in
                                        guard lastProgressRef.shouldEmit(minInterval: 0.15) else { return }
                                        Task { @MainActor [weak self] in
                                            guard let self else { return }
                                            self.activeGlobalScanningSubID = DirectorySnapshotStore.makeKey(
                                                serverKey: serverKey,
                                                path: prog.currentSubscriptionPath
                                            )
                                            self.activeGlobalScanningSubpath = prog.currentDirectoryPath
                                            self.activeGlobalScanningDirCount = prog.scannedDirectoriesInCurrent
                                            self.globalSubscriptionProgressText = self.settings.tf(
                                                "sub.progressLiveFormat",
                                                prog.currentSubscriptionIndex,
                                                prog.totalSubscriptions,
                                                "\(profile.displayTitle) · \(prog.currentSubscriptionName)",
                                                prog.scannedDirectoriesInCurrent
                                            )
                                        }
                                    },
                                    onSubscriptionCompleted: { [weak self] completed, _ in
                                        Task { @MainActor [weak self] in
                                            guard let self else { return }
                                            var list = self.globalSubscriptionResultsByServer[serverKey] ?? []
                                            if let idx = list.firstIndex(where: { $0.id == completed.id }) {
                                                list[idx] = completed
                                            } else {
                                                list.append(completed)
                                            }
                                            WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: list)
                                            self.subscriptionRevision &+= 1
                                        }
                                    },
                                    onWorkersChanged: { [weak self] liveWorkers in
                                        await MainActor.run { [weak self] in
                                            guard let self else { return }
                                            if liveWorkers.isEmpty {
                                                self.inFlightGlobalScanWorkersByServer.removeValue(forKey: serverKey)
                                            } else {
                                                self.inFlightGlobalScanWorkersByServer[serverKey] = liveWorkers
                                            }
                                        }
                                    },
                                    isCancelled: { [weak self] in
                                        if Task.isCancelled { return true }
                                        return await MainActor.run { [weak self] in
                                            self?.inFlightServerSubscriptionScan[serverKey]?.isCancelled == true
                                        }
                                    }
                                )
                                if outcome.hitSingleSlotLimit {
                                    _ = await MainActor.run { [weak self] in
                                        self?.knownSingleSlotHosts.insert(hostKey)
                                    }
                                }
                                return outcome.results
                            }
                            self.inFlightServerScanHostKey[serverKey] = hostKey
                            self.inFlightServerSubscriptionScan[serverKey] = scanTask
                            let results = await scanTask.value
                            self.inFlightServerSubscriptionScan.removeValue(forKey: serverKey)
                            self.inFlightGlobalScanWorkersByServer.removeValue(forKey: serverKey)
                            self.inFlightServerScanHostKey.removeValue(forKey: serverKey)
                            hostResults.append((serverKey, results))
                        }
                    }
                    return hostResults
                }
            }

            for await hostBatch in group {
                for (serverKey, serverResults) in hostBatch {
                    guard !serverResults.isEmpty else { continue }
                    var mergedByID: [String: SubscribedFolderCheckResult] = [:]
                    for existing in globalSubscriptionResultsByServer[serverKey] ?? [] {
                        mergedByID[existing.id] = existing
                    }
                    for r in serverResults {
                        mergedByID[r.id] = r
                    }
                    let expectedSubs = subscriptionStore.subscriptions(for: serverKey)
                    let mergedList: [SubscribedFolderCheckResult] = expectedSubs.isEmpty
                        ? Array(mergedByID.values)
                        : expectedSubs.compactMap { mergedByID[$0.id] }
                    WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: mergedList)
                    let allComplete = !expectedSubs.isEmpty && mergedList.count == expectedSubs.count && mergedList.allSatisfy(\.isComplete)
                    if allComplete || serverResults.count == expectedSubs.count {
                        lastGlobalSubscriptionCheckAtByServer[serverKey] = CFAbsoluteTimeGetCurrent()
                    }
                    if let openPane = connectedPane(forServerKey: serverKey), !mergedList.isEmpty {
                        openPane.applyExternalSubscriptionResults(mergedList)
                    }
                    totalChecked += mergedList.count
                    totalChangedFolders += mergedList.filter(\.hasChanges).count
                    totalIncompleteFolders += mergedList.filter(\.hasIncompleteWarning).count
                    totalScannedDirs += mergedList.reduce(0) { $0 + $1.scannedDirectoryCount }
                    subscriptionRevision &+= 1
                }
            }
        }

        if totalChecked > 0 {
            showGlobalSubscriptionBanner = true
            if totalChangedFolders > 0 {
                showToast(settings.tf("sub.toastLaunchUpdates", totalChangedFolders))
            } else if totalIncompleteFolders > 0 {
                showToast(settings.tf("sub.toastIncomplete", totalIncompleteFolders))
            } else {
                // Always report explicitly when all subscriptions are verified clean, even on launch!
                showToast(settings.tf("sub.toastLaunchAllCleanVerified", totalChecked, totalScannedDirs))
            }
        } else {
            showGlobalSubscriptionBanner = false
        }
    }

    func acknowledgeGlobalSubscriptionResult(serverKey: String, resultID: String, showToast: Bool = true) {
        if let openPane = connectedPane(forServerKey: serverKey),
           openPane.subscriptionResults.contains(where: { $0.id == resultID }) {
            openPane.acknowledgeSubscriptionResult(resultID, showToast: showToast)
            return
        }
        guard var list = globalSubscriptionResultsByServer[serverKey],
              let idx = list.firstIndex(where: { $0.id == resultID }) else { return }
        let target = list[idx]
        for (path, items) in target.rawScannedSnapshots {
            _ = snapshotStore.acknowledge(serverKey: serverKey, path: path, currentItems: items, persist: false)
        }
        snapshotStore.flushAsync()
        subscriptionStore.updateCheckMetadata(
            serverKey: serverKey,
            path: target.subscription.path,
            checkedAt: Date(),
            changeCount: 0,
            persist: true
        )
        list[idx].subpathDiffs = []
        if target.isComplete {
            list[idx].errorMessage = nil
            list[idx].failedPaths = []
            list[idx].isTruncated = false
        }
        list[idx].isAcknowledged = true
        list[idx].subscription.lastChangeCount = 0
        WorkspaceRegistry.shared.broadcastGlobalSubscriptionResults(serverKey: serverKey, results: list)
        subscriptionRevision &+= 1
        NotificationCenter.default.post(name: .yuanFTPSubscriptionsDidChange, object: nil)
        if showToast {
            self.showToast(settings.t("vm.baselineSaved"))
        }
    }

    func acknowledgeAllGlobalSubscriptionResults() {
        for pane in remotePanes where !pane.changedSubscriptionResults.isEmpty {
            pane.acknowledgeAllSubscriptionResults()
        }
        for (serverKey, list) in globalSubscriptionResultsByServer {
            for r in list where r.hasNotableAlert {
                acknowledgeGlobalSubscriptionResult(serverKey: serverKey, resultID: r.id, showToast: false)
            }
        }
        showToast(settings.t("vm.baselineSaved"))
    }

    func connectedPane(forServerKey serverKey: String) -> RemotePaneSession? {
        remotePanes.first { $0.isConnected && $0.activeProfile?.snapshotServerKey == serverKey }
    }

    func savedProfile(forServerKey serverKey: String) -> ConnectionProfile? {
        profiles.first { $0.snapshotServerKey == serverKey }
    }

    /// One-click jumps to a subscribed folder: switches pane if already connected, connects saved profile if offline,
    /// or opens the connection sheet prefilled from `serverKey` if no saved bookmark matches.
    func jumpToSubscribedFolder(_ sub: SubscribedFolder) {
        jumpToRemoteServerPath(serverKey: sub.serverKey, serverDisplayName: sub.serverDisplayName, path: sub.path)
    }

    func jumpToRemoteServerPath(serverKey: String, serverDisplayName: String, path: String) {
        let normalizedTarget = ListingParser.normalizeRemotePath(path)
        if let pane = connectedPane(forServerKey: serverKey) {
            selectRemotePane(pane.id)
            Task { await pane.loadRemoteDirectory(path: normalizedTarget) }
            return
        }

        if let profile = savedProfile(forServerKey: serverKey) {
            if !activeRemotePane.isConnected {
                selectRemotePane(activeRemotePane.id)
                Task { await activeRemotePane.connect(to: profile, initialPathOverride: normalizedTarget) }
            } else if let idlePane = remotePanes.first(where: { !$0.isConnected }) {
                selectRemotePane(idlePane.id)
                Task { await idlePane.connect(to: profile, initialPathOverride: normalizedTarget) }
            } else if remotePanes.count < 4 {
                _ = addRemotePane(connectProfile: profile, initialPath: normalizedTarget)
            } else {
                selectRemotePane(activeRemotePane.id)
                Task { await activeRemotePane.connect(to: profile, initialPathOverride: normalizedTarget) }
            }
            return
        }

        // No saved profile matches: parse `scheme://user@host:port` to prefill connection sheet.
        var prefilled = ConnectionProfile(name: serverDisplayName, initialPath: normalizedTarget)
        if let comps = URLComponents(string: serverKey) {
            if let scheme = comps.scheme?.lowercased(), let parsedProto = ProtocolType(rawValue: scheme) {
                prefilled.protocolType = parsedProto
                prefilled.port = comps.port ?? parsedProto.defaultPort
            }
            if let user = comps.user {
                if user == "anonymous" && prefilled.protocolType.isFTPFamily {
                    prefilled.isAnonymous = true
                } else if prefilled.protocolType == .s3 {
                    prefilled.s3AccessKeyID = user
                } else {
                    prefilled.username = user
                }
            }
            if prefilled.protocolType == .s3 {
                if let host = comps.host, !host.isEmpty {
                    prefilled.s3Endpoint = "https://\(host)"
                }
                let bucket = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !bucket.isEmpty {
                    prefilled.s3Bucket = bucket
                }
            } else if let host = comps.host {
                prefilled.host = host
            }
        }
        editingProfile = prefilled
        editingProfileSecret = ""
        showConnectionSheet = true
        showToast(settings.tf("sub.profileNotFoundPrefilled", serverDisplayName))
    }

    func selectRemotePane(_ id: UUID) {
        guard remotePanes.contains(where: { $0.id == id }) else { return }
        if activeRemotePaneID != id {
            activeRemotePaneID = id
        }
        if focusedSide != .remote {
            focusedSide = .remote
        }
    }

    func focusLocalPane(_ id: UUID) {
        guard localPanes.contains(where: { $0.id == id }) else { return }
        if activeLocalPaneID != id {
            activeLocalPaneID = id
        }
        if focusedSide != .local {
            focusedSide = .local
        }
    }

    func isProfileConnected(_ profileID: UUID) -> Bool {
        remotePanes.contains { $0.isConnected && $0.activeProfile?.id == profileID }
    }

    var isConnected: Bool { activeRemotePane.isConnected }
    var isConnecting: Bool { activeRemotePane.isConnecting }
    var connectedRemotePanes: [RemotePaneSession] { remotePanes.filter(\.isConnected) }
    var hasAnyConnectedRemotePane: Bool { remotePanes.contains(where: \.isConnected) }
    var activeProfile: ConnectionProfile? { activeRemotePane.activeProfile }
    var remotePath: String { activeRemotePane.remotePath }
    var canListDirectory: Bool { activeRemotePane.canListDirectory }
    var displayedRemoteItems: [RemoteItem] { activeRemotePane.displayedRemoteItems }
    var selectedRemoteIDs: Set<String> {
        get { activeRemotePane.selectedRemoteIDs }
        set { activeRemotePane.selectedRemoteIDs = newValue }
    }
    var currentDiff: DirectoryDiffResult? { activeRemotePane.currentDiff }
    var showOnlyChanged: Bool {
        get { activeRemotePane.showOnlyChanged }
        set { activeRemotePane.showOnlyChanged = newValue }
    }
    var isScanningSubfolders: Bool { activeRemotePane.isScanningSubfolders }
    var subfolderSummaries: [SubfolderUpdateSummary] { activeRemotePane.subfolderSummaries }

    var activeTransferCount: Int {
        transfers.filter { $0.status == .queued || $0.status == .running }.count
    }

    var primaryLocalDirectoryURL: URL {
        if let active = localPanes.first(where: { $0.id == activeLocalPaneID }) {
            return active.directoryURL
        }
        return localPanes.first?.directoryURL ?? FileManager.default.homeDirectoryForCurrentUser
    }

    static func paneBadge(_ index: Int) -> String {
        let badges = ["①", "②", "③", "④"]
        return (index >= 0 && index < badges.count) ? badges[index] : "\(index + 1)"
    }

    func paneDisplayLabel(at index: Int) -> String {
        guard index >= 0 && index < localPanes.count else { return "" }
        let name = localPanes[index].directoryURL.lastPathComponent
        let clean = name.isEmpty ? "/" : name
        return "\(Self.paneBadge(index)) \(clean)"
    }

    func remotePaneDisplayLabel(at index: Int) -> String {
        guard index >= 0 && index < remotePanes.count else { return "" }
        let pane = remotePanes[index]
        let badge = Self.paneBadge(index)
        if pane.isConnected, let prof = pane.activeProfile {
            return "\(badge) \(prof.displayTitle)"
        }
        return "\(badge) \(settings.t("remote.disconnected"))"
    }

    init() {
        let fallbackDownloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        var restored: [LocalPaneState] = []
        for rawPath in AppSettings.shared.savedLocalPanePaths.prefix(4) {
            if let validURL = Self.resolveExistingDirectoryOrParent(path: rawPath, fallback: fallbackDownloads) {
                restored.append(LocalPaneState(directoryURL: validURL))
            }
        }
        if restored.isEmpty {
            restored.append(LocalPaneState(directoryURL: fallbackDownloads))
        }
        self.localPanes = restored
        self.activeLocalPaneID = restored[0].id
        self.globalLocalTargetPaneID = restored[0].id
        self.profiles = profileStore.loadProfiles()
        WorkspaceRegistry.shared.ensureSharedHistoryLoaded(from: historyStore)
        self.transfers = WorkspaceRegistry.shared.sharedTransfers
        self.logs = WorkspaceRegistry.shared.sharedLogs
        self.globalSubscriptionResultsByServer = WorkspaceRegistry.shared.sharedGlobalSubscriptionResultsByServer

        let firstRemote = RemotePaneSession(workspace: self)
        self.remotePanes = [firstRemote]
        self.activeRemotePaneID = firstRemote.id
        self.globalRemoteTargetPaneID = firstRemote.id
        observeRemotePane(firstRemote)

        refreshAllLocalPanes()
        persistLocalPanes()

        WorkspaceRegistry.shared.register(self)
        autoIndexSettingCancellable = settings.$autoBuildSearchIndexOnConnect
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    for pane in self.remotePanes where pane.isConnected && pane.canListDirectory && !pane.isBuildingRemoteIndex && !pane.remoteIndexCompleted {
                        pane.startAutoIndexingFromSettingToggle()
                    }
                } else {
                    for pane in self.remotePanes where pane.isAutoBackgroundIndexing {
                        Task { await pane.pauseAutoBackgroundIndexing() }
                    }
                }
            }
        localAutoIndexSettingCancellable = settings.$autoBuildLocalSearchIndex
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    self.userStoppedLocalIndex = false
                    self.ensureLocalFSMonitorStarted()
                    if !self.isBuildingLocalIndex &&
                        (!self.localSearchIndexStore.isCompleted || !self.localSearchIndexStore.matchesShowHidden(self.settings.showHiddenLocalFiles)) {
                        self.startWholeMacLocalIndex(priorityRoot: self.primaryLocalDirectoryURL.standardizedFileURL.path, resume: true)
                    }
                } else {
                    if self.isBuildingLocalIndex {
                        self.stopLocalIndexing()
                    }
                    self.localFSMonitor?.stop()
                    self.localFSMonitor = nil
                }
            }
        indexConcurrencySettingCancellable = Publishers.CombineLatest(
            settings.$remoteIndexConcurrencyMode.removeDuplicates(),
            settings.$remoteIndexManualConcurrency.removeDuplicates()
        )
        .dropFirst()
        .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main)
        .sink { [weak self] _, _ in
            guard let self else { return }
            var restartedServers = Set<String>()
            for pane in self.remotePanes where pane.isConnected && pane.canListDirectory && pane.isBuildingRemoteIndex {
                guard let serverKey = pane.activeProfile?.snapshotServerKey,
                      restartedServers.insert(serverKey).inserted else { continue }
                Task { await pane.restartActiveIndexingForConcurrencyChange() }
            }
        }
        startLocalIndexPersistenceAndMonitor()
        if !Self.didRunLaunchSubscriptionCheck &&
            settings.enableDirectorySnapshots &&
            settings.autoCheckSubscriptionsOnLaunch &&
            !subscriptionStore.allSubscriptions().isEmpty {
            Self.didRunLaunchSubscriptionCheck = true
            launchSubscriptionTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                await self.checkAllSubscriptionsAcrossServers(isLaunchAuto: true)
            }
        }
        profilesObserver = NotificationCenter.default.addObserver(
            forName: .yuanFTPProfilesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = self.profileStore.loadProfiles()
                self.profiles = loaded
                if let sel = self.selectedProfileID, !loaded.contains(where: { $0.id == sel }) {
                    self.selectedProfileID = loaded.first?.id
                }
                for pane in self.remotePanes {
                    pane.syncProfileMetadataFromStore(loaded)
                }
            }
        }
        subscriptionsObserver = NotificationCenter.default.addObserver(
            forName: .yuanFTPSubscriptionsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.subscriptionRevision &+= 1
            }
        }
    }

    private func observeRemotePane(_ pane: RemotePaneSession) {
        let structuralChanges = Publishers.MergeMany([
            pane.$isConnected.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$isConnecting.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$remotePath.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$activeProfile.map { $0?.id }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$selectedRemoteIDs.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$remoteSearchQuery.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$showOnlyChanged.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$remoteItems.map(\.count).removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$isScanningSubfolders.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$isCheckingSubscriptions.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$subscriptionScanProgressText.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$showSubscriptionCleanBanner.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$activeScanningSubscriptionID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$folderUpdateCounts.map(\.count).removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$currentDiff.map { ($0?.path ?? "") + ":\($0?.totalChangeCount ?? 0)" }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$isBuildingRemoteIndex.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pane.$subscriptionResults.map { $0.filter(\.hasNotableAlert).count }.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        ])
        remotePaneCancellables[pane.id] = structuralChanges.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private func ensureLocalFSMonitorStarted() {
        guard localFSMonitor == nil else { return }
        let store = localSearchIndexStore
        let monitor = LocalFileSystemMonitor { [weak self] changedPaths in
            let showHidden = AppSettings.shared.threadSafeShowHiddenLocalFiles
            let didMutate = store.applyFilesystemChanges(paths: changedPaths, showHidden: showHidden)
            let standardizedChanged = Set(changedPaths.map { ($0 as NSString).standardizingPath })
            let standardizedParents = Set(standardizedChanged.map { ($0 as NSString).deletingLastPathComponent })
            Task { @MainActor [weak self] in
                guard let self else { return }
                if didMutate {
                    self.globalLocalSearchScannedCount = store.entryCount
                }
                let openDirs = self.localPanes.map { ($0.directoryURL.path as NSString).standardizingPath }
                let touchesOpenPane = openDirs.contains { standardizedChanged.contains($0) || standardizedParents.contains($0) }
                if touchesOpenPane {
                    self.scheduleRefreshAllLocalPanes(delayMs: 120)
                }
                if didMutate &&
                    self.showLocalGlobalSearch &&
                    !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.triggerGlobalLocalSearch()
                }
            }
        }
        let extraRoots = localPanes.map { $0.directoryURL.standardizedFileURL.path }
        monitor.start(extraRoots: extraRoots)
        localFSMonitor = monitor
    }

    private func startLocalIndexPersistenceAndMonitor() {
        let store = localSearchIndexStore
        let priorityPath = primaryLocalDirectoryURL.standardizedFileURL.path

        for pane in localPanes {
            watchLocalPaneDirectory(id: pane.id, url: pane.directoryURL)
        }

        // Default-off privacy & memory discipline: do NOT start whole-Mac FSEvents or eagerly mmap
        // the 50MB+ local index on launch when `autoBuildLocalSearchIndex` is OFF.
        guard settings.autoBuildLocalSearchIndex else { return }

        ensureLocalFSMonitorStarted()
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                store.loadFromDiskIfNeeded()
            }.value
            guard let self, self.settings.autoBuildLocalSearchIndex else { return }
            if loaded {
                self.globalLocalSearchScannedCount = store.entryCount
                if store.isCompleted && store.matchesShowHidden(self.settings.showHiddenLocalFiles) {
                    self.globalLocalSearchCompleted = true
                    self.globalLocalSearchProgress = 1.0
                }
                if !self.isBuildingLocalIndex && !self.userStoppedLocalIndex {
                    let staleSeconds = store.lastUpdatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
                    if staleSeconds > 86_400 || !store.isCompleted || !store.matchesShowHidden(self.settings.showHiddenLocalFiles) {
                        self.startWholeMacLocalIndex(priorityRoot: priorityPath, resume: false, isSilentRefresh: true)
                    }
                }
            } else if !self.isBuildingLocalIndex && !self.userStoppedLocalIndex {
                self.startWholeMacLocalIndex(priorityRoot: priorityPath, resume: true, isSilentRefresh: false)
            }
        }
    }

    private func stopWatchingLocalPane(id: UUID) {
        if let src = paneDirWatchers.removeValue(forKey: id) {
            src.cancel()
        }
        paneDirWatchFDs.removeValue(forKey: id)
    }

    private func stopAllLocalPaneWatchers() {
        for (_, src) in paneDirWatchers {
            src.cancel()
        }
        paneDirWatchers.removeAll()
        paneDirWatchFDs.removeAll()
    }

    /// Attaches a kernel `kqueue` (`EVFILT_VNODE`) watcher to an open local pane folder
    /// so external creates/renames/deletes update both the pane and search index in <5ms.
    private func watchLocalPaneDirectory(id: UUID, url: URL) {
        stopWatchingLocalPane(id: id)
        let dirPath = url.standardizedFileURL.path
        let fd = Darwin.open(dirPath, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        let store = localSearchIndexStore
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let didMutate = store.reconcileDirectory(dirPath, showHidden: AppSettings.shared.threadSafeShowHiddenLocalFiles)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if didMutate {
                    self.globalLocalSearchScannedCount = store.entryCount
                }
                self.scheduleRefreshAllLocalPanes(delayMs: 60)
                if didMutate &&
                    self.showLocalGlobalSearch &&
                    !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.runInstantLocalSearchOnly()
                }
            }
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        paneDirWatchers[id] = src
        paneDirWatchFDs[id] = fd
        src.resume()
    }

    func cleanupForWindowClose() async {
        guard !hasCleanedUpForClose else { return }
        hasCleanedUpForClose = true
        stopAllLocalPaneWatchers()
        localFSMonitor?.stop()
        localFSMonitor = nil
        autoIndexSettingCancellable?.cancel()
        autoIndexSettingCancellable = nil
        localAutoIndexSettingCancellable?.cancel()
        localAutoIndexSettingCancellable = nil
        indexConcurrencySettingCancellable?.cancel()
        indexConcurrencySettingCancellable = nil
        localRefreshCoalesceTask?.cancel()
        localRefreshCoalesceTask = nil
        if isBuildingLocalIndex {
            localIndexCancelFlag.cancel()
        }
        localIndexTask?.cancel()
        localIndexTask = nil
        for (_, task) in localSizeTasks {
            task.cancel()
        }
        localSizeTasks.removeAll()
        globalLocalSearchTask?.cancel()
        globalLocalSearchTask = nil
        launchSubscriptionTask?.cancel()
        launchSubscriptionTask = nil
        manualGlobalSubscriptionTask?.cancel()
        manualGlobalSubscriptionTask = nil
        let scanTasks = Array(inFlightServerSubscriptionScan.values)
        inFlightServerSubscriptionScan.removeAll()
        let scanWorkers = inFlightGlobalScanWorkersByServer.values.flatMap { $0 }
        inFlightGlobalScanWorkersByServer.removeAll()
        inFlightServerScanHostKey.removeAll()
        for t in scanTasks { t.cancel() }
        for w in scanWorkers { await w.disconnect() }
        let store = localSearchIndexStore
        await Task.detached(priority: .utility) {
            store.flushIfDirty()
        }.value
        if let observer = profilesObserver {
            NotificationCenter.default.removeObserver(observer)
            profilesObserver = nil
        }
        if let observer = subscriptionsObserver {
            NotificationCenter.default.removeObserver(observer)
            subscriptionsObserver = nil
        }
        for pane in remotePanes {
            await pane.disconnect()
        }
        remotePaneCancellables.removeAll()
        flushHistoryPersistence()
        let localIdxStore = localSearchIndexStore
        let rIdxStore = remoteIndexStore
        let snapStore = snapshotStore
        let subStore = subscriptionStore
        let sizeStore = localFolderSizeStore
        await Task.detached(priority: .utility) {
            localIdxStore.saveToDiskNow()
            rIdxStore.flushAllPendingSaves()
            snapStore.flush()
            subStore.flush()
            sizeStore.flush()
        }.value
        WorkspaceRegistry.shared.unregister(windowID)
        if WorkspaceRegistry.shared.activeWindowCount == 0 {
            let previewDir = FileManager.default.temporaryDirectory.appendingPathComponent("YuanFTPPreview", isDirectory: true)
            try? FileManager.default.removeItem(at: previewDir)
        }
    }

    private static func resolveExistingDirectoryOrParent(path: String, fallback: URL) -> URL? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        while true {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: current.path, isDirectory: &isDir), isDir.boolValue {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return fallback
            }
            current = parent
        }
    }

    // MARK: - Remote Multi-Pane Management (1–4 side-by-side)

    @discardableResult
    func addRemotePane(connectProfile: ConnectionProfile? = nil, initialPath: String? = nil) -> RemotePaneSession? {
        guard remotePanes.count < 4 else {
            showToast(settings.t("vm.maxPanes"))
            return nil
        }
        let pane = RemotePaneSession(workspace: self)
        remotePanes.append(pane)
        observeRemotePane(pane)
        activeRemotePaneID = pane.id
        if let connectProfile {
            Task { await pane.connect(to: connectProfile, initialPathOverride: initialPath) }
        }
        return pane
    }

    func closeRemotePane(id: UUID) {
        guard remotePanes.count > 1,
              let idx = remotePanes.firstIndex(where: { $0.id == id }) else { return }
        let removed = remotePanes[idx]
        removed.registerClosingSocketsForTeardown()
        remotePanes.remove(at: idx)
        remotePaneCancellables.removeValue(forKey: id)?.cancel()
        if !remotePanes.contains(where: { $0.id == activeRemotePaneID }), let first = remotePanes.first {
            activeRemotePaneID = first.id
        }
        if globalRemoteTargetPaneID == id {
            globalRemoteTargetPaneID = activeRemotePaneID
        }
        if subfolderSheetRemotePaneID == id {
            subfolderSheetRemotePaneID = activeRemotePaneID
        }
        if subscriptionSheetRemotePaneID == id {
            subscriptionSheetRemotePaneID = activeRemotePaneID
        }
        Task { await removed.disconnect() }
    }

    // MARK: - Inline Global Search Coordination

    func targetRemotePaneForGlobalSearch() -> RemotePaneSession {
        if let id = globalRemoteTargetPaneID,
           let pane = remotePanes.first(where: { $0.id == id }) {
            return pane
        }
        return activeRemotePane
    }

    func openRemoteGlobalSearch(initialQuery: String = "", paneID: UUID? = nil) {
        let targetID = paneID ?? activeRemotePaneID
        globalRemoteTargetPaneID = targetID
        showRemoteGlobalSearch = true
        let target = remotePane(id: targetID) ?? activeRemotePane
        if !initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            target.globalRemoteSearchQuery = initialQuery
        }
        target.onGlobalRemoteSearchQueryChanged()
    }

    func openLocalGlobalSearch(initialQuery: String = "", paneID: UUID? = nil) {
        if !settings.showDualPane {
            settings.showDualPane = true
        }
        globalLocalTargetPaneID = paneID ?? activeLocalPaneID
        showLocalGlobalSearch = true
        if let p = latestLocalCrawlProgress, isBuildingLocalIndex {
            localIndexPhase = p.phase
            globalLocalSearchScannedCount = p.scannedCount
            globalLocalSearchProgress = p.progress
            localIndexCurrentPath = p.currentPath
        }
        if !initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            globalLocalSearchQuery = initialQuery
        }
        if !localSearchIndexStore.hasPartialIndex && localSearchIndexStore.cacheFileSizeBytes > 0 {
            let store = localSearchIndexStore
            let showHidden = settings.showHiddenLocalFiles
            Task { [weak self] in
                let loaded = await Task.detached(priority: .userInitiated) {
                    store.loadFromDiskIfNeeded()
                }.value
                guard let self, loaded else { return }
                self.globalLocalSearchScannedCount = store.entryCount
                if store.isCompleted && store.matchesShowHidden(showHidden) {
                    self.globalLocalSearchCompleted = true
                    self.globalLocalSearchProgress = 1.0
                    self.localIndexPaused = false
                } else {
                    self.localIndexPaused = store.hasPartialIndex && !store.isCompleted
                }
                if !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.triggerGlobalLocalSearch()
                }
            }
        } else if settings.autoBuildLocalSearchIndex &&
            !isBuildingLocalIndex &&
            !userStoppedLocalIndex &&
            (!localSearchIndexStore.isCompleted || !localSearchIndexStore.matchesShowHidden(settings.showHiddenLocalFiles)) {
            startWholeMacLocalIndex(priorityRoot: targetLocalPaneForGlobalSearch()?.directoryURL.standardizedFileURL.path, resume: true)
        }
        triggerGlobalLocalSearch()
    }

    // MARK: - Active Remote Pane Forwarding

    func connect(to profile: ConnectionProfile, secretOverride: String? = nil) async {
        await activeRemotePane.connect(to: profile, secretOverride: secretOverride)
    }

    /// Connects in the current pane if disconnected, otherwise opens an empty/new side-by-side pane
    /// so connecting another server never unexpectedly drops an active connection.
    func connectSmart(to profile: ConnectionProfile, secretOverride: String? = nil, initialPath: String? = nil) async {
        if !activeRemotePane.isConnected && !activeRemotePane.isConnecting {
            await activeRemotePane.connect(to: profile, secretOverride: secretOverride, initialPathOverride: initialPath)
        } else if let emptyPane = remotePanes.first(where: { !$0.isConnected && !$0.isConnecting }) {
            selectRemotePane(emptyPane.id)
            await emptyPane.connect(to: profile, secretOverride: secretOverride, initialPathOverride: initialPath)
        } else if remotePanes.count < 4 {
            _ = addRemotePane(connectProfile: profile, initialPath: initialPath)
        } else {
            await activeRemotePane.connect(to: profile, secretOverride: secretOverride, initialPathOverride: initialPath)
        }
    }

    func disconnect() async {
        await activeRemotePane.disconnect()
    }

    func loadRemoteDirectory(path: String) async {
        await activeRemotePane.loadRemoteDirectory(path: path)
    }

    func refreshRemote() async {
        await activeRemotePane.refreshRemote()
    }

    func scanSubfolderUpdates() async {
        await activeRemotePane.scanSubfolderUpdates()
    }

    func requestDownloads(items: [RemoteItem], openWhenDone: Bool = false, explicitDestination: URL? = nil, useMultiEndpoint: Bool? = nil) {
        activeRemotePane.requestDownloads(items: items, openWhenDone: openWhenDone, explicitDestination: explicitDestination, useMultiEndpoint: useMultiEndpoint)
    }

    func requestDownloads(from pane: RemotePaneSession, items: [RemoteItem], openWhenDone: Bool = false, explicitDestination: URL? = nil, useMultiEndpoint: Bool? = nil) {
        pane.requestDownloads(items: items, openWhenDone: openWhenDone, explicitDestination: explicitDestination, useMultiEndpoint: useMultiEndpoint)
    }

    func enqueueDownloads(items: [RemoteItem], destinationDir: URL? = nil, openWhenDone: Bool = false, useMultiEndpoint: Bool? = nil, sourceRemotePaneID: UUID? = nil) {
        let pane = remotePane(id: sourceRemotePaneID) ?? activeRemotePane
        pane.enqueueDownloads(items: items, destinationDir: destinationDir, openWhenDone: openWhenDone, useMultiEndpoint: useMultiEndpoint)
    }

    func enqueueUploads(urls: [URL], targetRemoteDir: String? = nil, targetPaneID: UUID? = nil) {
        let target: RemotePaneSession?
        if let targetPaneID, let found = remotePane(id: targetPaneID), found.isConnected {
            target = found
        } else if activeRemotePane.isConnected {
            target = activeRemotePane
        } else {
            target = remotePanes.first(where: \.isConnected)
        }
        guard let target else {
            showToast(settings.t("vm.connectFirst"))
            return
        }
        selectRemotePane(target.id)
        target.enqueueUploads(urls: urls, targetRemoteDir: targetRemoteDir)
    }

    func handleRemoteDrop(sourceWindowID: UUID, sourceRemotePaneID: UUID?, items: [RemoteItem], destination: URL) {
        guard let sourceVM = WorkspaceRegistry.shared.viewModel(for: sourceWindowID),
              let sourcePaneID = sourceRemotePaneID,
              let sourcePane = sourceVM.remotePane(id: sourcePaneID),
              sourcePane.isConnected else {
            showToast(settings.t("vm.connectFirst"))
            return
        }
        sourceVM.requestDownloads(from: sourcePane, items: items, explicitDestination: destination)
        if sourceVM.windowID != windowID {
            showToast(settings.tf("vm.queuedDownloadTo", items.count, destination.lastPathComponent))
            scheduleRefreshAllLocalPanes(delayMs: 400)
        }
    }

    func notifyRemoteMutation(serverKey: String?, path: String, originPaneID: UUID) {
        WorkspaceRegistry.shared.broadcastRemoteMutation(serverKey: serverKey, path: path, originPaneID: originPaneID)
    }

    internal func refreshPanesMatchingRemoteMutation(serverKey: String, path: String, originPaneID: UUID) {
        let normPath = ListingParser.normalizeRemotePath(path)
        for pane in remotePanes where pane.id != originPaneID && pane.isConnected && pane.canListDirectory {
            guard pane.activeProfile?.snapshotServerKey == serverKey else { continue }
            if ListingParser.normalizeRemotePath(pane.remotePath) == normPath {
                Task { await pane.refreshRemote() }
            }
        }
    }

    func syncAcknowledgedPathsAcrossPanes(
        serverKey: String,
        acknowledgedItemsByPath: [String: [RemoteItem]],
        acknowledgedSubscriptionID: String?,
        originPaneID: UUID
    ) {
        WorkspaceRegistry.shared.broadcastAcknowledgedPaths(
            serverKey: serverKey,
            acknowledgedItemsByPath: acknowledgedItemsByPath,
            acknowledgedSubscriptionID: acknowledgedSubscriptionID,
            originPaneID: originPaneID
        )
    }

    internal func applySyncedAcknowledgement(
        serverKey: String,
        acknowledgedItemsByPath: [String: [RemoteItem]],
        acknowledgedSubscriptionID: String?,
        originPaneID: UUID
    ) {
        for pane in remotePanes where pane.id != originPaneID && pane.isConnected {
            guard pane.activeProfile?.snapshotServerKey == serverKey else { continue }
            pane.applyExternalAcknowledgement(
                acknowledgedItemsByPath: acknowledgedItemsByPath,
                acknowledgedSubscriptionID: acknowledgedSubscriptionID
            )
        }
    }

    internal func syncTransfersFromRegistry(_ updated: [TransferTask]) {
        self.transfers = updated
    }

    internal func syncLogsFromRegistry(_ updated: [LogEntry]) {
        self.logs = updated
    }

    internal func syncGlobalSubscriptionResultsFromRegistry(serverKey: String, results: [SubscribedFolderCheckResult]) {
        self.globalSubscriptionResultsByServer[serverKey] = results
        if let openPane = connectedPane(forServerKey: serverKey) {
            openPane.applyExternalSubscriptionResults(results)
        }
        self.subscriptionRevision &+= 1
    }

    func chooseCustomDownloadFolderAndEnqueue(items: [RemoteItem], openWhenDone: Bool = false, useMultiEndpoint: Bool? = nil, sourceRemotePaneID: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = primaryLocalDirectoryURL
        panel.prompt = settings.t("vm.promptDownloadHere")
        if panel.runModal() == .OK, let url = panel.url {
            settings.recordRecentLocalDirectory(url.path)
            enqueueDownloads(items: items, destinationDir: url, openWhenDone: openWhenDone, useMultiEndpoint: useMultiEndpoint, sourceRemotePaneID: sourceRemotePaneID)
        }
    }

    func presentNewRemoteFolder(paneID: UUID) {
        selectRemotePane(paneID)
        newFolderRemotePaneID = paneID
        newFolderName = ""
        showNewFolderAlert = true
    }

    func createRemoteFolder() async {
        let target = remotePane(id: newFolderRemotePaneID) ?? activeRemotePane
        let name = newFolderName
        newFolderName = ""
        await target.createRemoteFolder(name: name)
    }

    func presentRenameRemoteItem(_ item: RemoteItem, paneID: UUID) {
        selectRemotePane(paneID)
        renameRemotePaneID = paneID
        renameItemTarget = item
        renameText = item.name
        showRenameAlert = true
    }

    func performRename() async {
        guard let item = renameItemTarget else { return }
        let target = remotePane(id: renameRemotePaneID) ?? activeRemotePane
        let name = renameText
        renameItemTarget = nil
        renameText = ""
        await target.performRename(target: item, newName: name)
    }

    func requestDeleteRemoteItems(ids: Set<String>, paneID: UUID? = nil) {
        let target = remotePane(id: paneID) ?? activeRemotePane
        let targets = target.displayedRemoteItems.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        selectRemotePane(target.id)
        pendingDeleteRemotePaneID = target.id
        pendingDeleteItems = targets
        showDeleteConfirmAlert = true
    }

    func confirmDeletePendingRemoteItems() async {
        let targets = pendingDeleteItems
        let paneID = pendingDeleteRemotePaneID
        pendingDeleteItems = []
        pendingDeleteRemotePaneID = nil
        let target = remotePane(id: paneID) ?? activeRemotePane
        await target.deleteRemoteItems(targets)
    }

    func sendRawCommand() async {
        let cmd = rawCommandText
        rawCommandText = ""
        await activeRemotePane.sendRawCommand(cmd)
    }

    func openPreviewOrEdit(item: RemoteItem) async {
        await activeRemotePane.openPreviewOrEdit(item: item)
    }

    func savePreviewAndUpload(context: PreviewEditContext, newText: String) async -> Bool {
        let target: RemotePaneSession?
        if let key = context.sourceServerKey {
            if let exact = remotePane(id: context.sourceRemotePaneID),
               exact.isConnected,
               exact.activeProfile?.snapshotServerKey == key {
                target = exact
            } else {
                target = remotePanes.first(where: { $0.isConnected && $0.activeProfile?.snapshotServerKey == key })
            }
            guard let target else {
                showToast(settings.t("vm.retryRequiresOriginalServer"))
                return false
            }
            return await target.savePreviewAndUpload(context: context, newText: newText)
        }
        guard let fallback = remotePane(id: context.sourceRemotePaneID) ?? (activeRemotePane.isConnected ? activeRemotePane : nil) else {
            showToast(settings.t("vm.connectFirst"))
            return false
        }
        return await fallback.savePreviewAndUpload(context: context, newText: newText)
    }

    func chooseLocalFilesToUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = settings.t("vm.promptUpload")
        if panel.runModal() == .OK {
            enqueueUploads(urls: panel.urls)
        }
    }

    // MARK: - Profile Management

    func presentNewConnection(defaultProtocol: ProtocolType = .ftp, targetPaneID: UUID? = nil) {
        pendingConnectionTargetPaneID = targetPaneID
        if let targetPaneID {
            selectRemotePane(targetPaneID)
        }
        let defaultGroup: String
        switch defaultProtocol {
        case .tftp: defaultGroup = settings.t("vm.groupNetworkDevice")
        case .s3: defaultGroup = settings.t("vm.groupObjectStorage")
        default: defaultGroup = settings.t("vm.groupFileServer")
        }
        editingProfile = ConnectionProfile(
            name: "",
            group: defaultGroup,
            protocolType: defaultProtocol
        )
        editingProfileSecret = ""
        showConnectionSheet = true
    }

    func presentEditProfile(_ profile: ConnectionProfile) {
        pendingConnectionTargetPaneID = nil
        editingProfile = profile
        editingProfileSecret = vault.getSecret(for: profile.id.uuidString) ?? ""
        showConnectionSheet = true
    }

    func saveProfile(_ profile: ConnectionProfile, secret: String, connectNow: Bool) {
        var updated = profile
        if updated.name.trimmingCharacters(in: .whitespaces).isEmpty {
            updated.name = updated.displayTitle
        }
        if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[idx] = updated
        } else {
            profiles.append(updated)
        }
        profileStore.saveProfiles(profiles)
        vault.setSecret(secret, for: updated.id.uuidString)
        NotificationCenter.default.post(name: .yuanFTPProfilesDidChange, object: nil)
        let explicitTargetPaneID = pendingConnectionTargetPaneID
        pendingConnectionTargetPaneID = nil
        showConnectionSheet = false
        if connectNow {
            if let explicitTargetPaneID, let target = remotePane(id: explicitTargetPaneID) {
                Task { await target.connect(to: updated, secretOverride: secret) }
            } else if activeRemotePane.isConnected && activeRemotePane.activeProfile?.id != updated.id {
                Task { await connectSmart(to: updated, secretOverride: secret) }
            } else {
                Task { await activeRemotePane.connect(to: updated, secretOverride: secret) }
            }
        }
    }

    func deleteProfile(_ profile: ConnectionProfile) {
        profiles.removeAll { $0.id == profile.id }
        profileStore.saveProfiles(profiles)
        vault.removeSecret(for: profile.id.uuidString)
        NotificationCenter.default.post(name: .yuanFTPProfilesDidChange, object: nil)
        if selectedProfileID == profile.id {
            selectedProfileID = nil
        }
    }

    func duplicateProfile(_ profile: ConnectionProfile) {
        var copy = profile
        copy.id = UUID()
        copy.name = "\(profile.displayTitle) \(settings.t("vm.copySuffix"))"
        let sec = vault.getSecret(for: profile.id.uuidString) ?? ""
        profiles.append(copy)
        profileStore.saveProfiles(profiles)
        if !sec.isEmpty {
            vault.setSecret(sec, for: copy.id.uuidString)
        }
        NotificationCenter.default.post(name: .yuanFTPProfilesDidChange, object: nil)
    }

    var groupedProfiles: [(group: String, items: [ConnectionProfile])] {
        let fallbackGroup = settings.t("vm.groupCommon")
        let grouped = Dictionary(grouping: profiles) { p in
            p.group.trimmingCharacters(in: .whitespaces).isEmpty ? fallbackGroup : p.group
        }
        return grouped.keys.sorted().map { key in
            (key, grouped[key]!.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending })
        }
    }

    // MARK: - Local Multi-Pane Browser (1–4 Persistent Folders)

    private func persistLocalPanes() {
        let paths = localPanes.prefix(4).map { $0.directoryURL.path }
        settings.savedLocalPanePaths = paths
        if let first = paths.first {
            settings.defaultDownloadDirectory = first
        }
        if settings.multiPaneDownloadTarget >= localPanes.count {
            settings.multiPaneDownloadTarget = -1
        }
    }

    func addLocalPane(url: URL? = nil) {
        guard localPanes.count < 4 else {
            showToast(settings.t("vm.maxPanes"))
            return
        }
        let targetURL: URL
        if let url {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                showToast(settings.tf("vm.pathNotFound", url.path))
                return
            }
            targetURL = url.standardizedFileURL
        } else {
            let candidates: [URL] = [
                FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
                FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first,
                FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                FileManager.default.homeDirectoryForCurrentUser
            ].compactMap { $0 }
            let existing = Set(localPanes.map { $0.directoryURL.path })
            targetURL = candidates.first { !existing.contains($0.path) } ?? primaryLocalDirectoryURL
        }
        let newPane = LocalPaneState(directoryURL: targetURL)
        localPanes.append(newPane)
        activeLocalPaneID = newPane.id
        refreshLocalPane(id: newPane.id)
        watchLocalPaneDirectory(id: newPane.id, url: targetURL)
        settings.recordRecentLocalDirectory(targetURL.path)
        persistLocalPanes()
    }

    func addLocalPaneWithPicker() {
        guard localPanes.count < 4 else {
            showToast(settings.t("vm.maxPanes"))
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = primaryLocalDirectoryURL
        panel.prompt = settings.t("vm.promptNewPane")
        if panel.runModal() == .OK, let url = panel.url {
            addLocalPane(url: url)
        }
    }

    func closeLocalPane(id: UUID) {
        guard localPanes.count > 1,
              let removedIndex = localPanes.firstIndex(where: { $0.id == id }) else { return }
        stopWatchingLocalPane(id: id)
        localSizeTasks.removeValue(forKey: id)?.cancel()
        localPanes.remove(at: removedIndex)
        if !localPanes.contains(where: { $0.id == activeLocalPaneID }), let first = localPanes.first {
            activeLocalPaneID = first.id
        }
        if globalLocalTargetPaneID == id {
            globalLocalTargetPaneID = activeLocalPaneID
        }
        settings.multiPaneDownloadTarget = AppSettings.adjustedDownloadTarget(
            currentTarget: settings.multiPaneDownloadTarget,
            removedPaneIndex: removedIndex,
            remainingPaneCount: localPanes.count
        )
        persistLocalPanes()
    }

    func refreshAllLocalPanes() {
        for pane in localPanes {
            refreshLocalPane(id: pane.id)
        }
    }

    func scheduleRefreshAllLocalPanes(delayMs: Int = 180) {
        localRefreshCoalesceTask?.cancel()
        localRefreshCoalesceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.refreshAllLocalPanes()
            self.localRefreshCoalesceTask = nil
        }
    }

    func refreshLocalPane(id: UUID) {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }) else { return }
        let dirURL = localPanes[idx].directoryURL
        let fm = FileManager.default
        let showHidden = settings.showHiddenLocalFiles
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: showHidden ? [] : [.skipsHiddenFiles]
        ) else {
            localPanes[idx].items = []
            return
        }

        var items: [LocalFileItem] = []
        var staleDirs: [(url: URL, mtime: Date?)] = []
        let allowAutoCalc = Self.shouldAutoCalculateLocalSubfolders(in: dirURL)
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            let isDir = values?.isDirectory ?? false
            let isSym = values?.isSymbolicLink ?? false
            let size = Int64(values?.fileSize ?? 0)
            let mdate = values?.contentModificationDate
            var cachedSize: Int64?
            if isDir {
                if let lookup = localFolderSizeStore.lookup(path: url.standardizedFileURL.path, currentMtime: mdate) {
                    cachedSize = lookup.size
                    if allowAutoCalc && !isSym && !lookup.isFresh {
                        staleDirs.append((url: url, mtime: mdate))
                    }
                } else if allowAutoCalc && !isSym {
                    staleDirs.append((url: url, mtime: mdate))
                }
            }
            items.append(LocalFileItem(
                url: url,
                name: url.lastPathComponent,
                isDirectory: isDir,
                size: size,
                calculatedSize: cachedSize,
                modifiedAt: mdate
            ))
        }
        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        localPanes[idx].items = items
        localPanes[idx].pathInput = dirURL.path
        let validIDs = Set(items.map(\.id))
        localPanes[idx].selectedIDs = localPanes[idx].selectedIDs.intersection(validIDs)
        if !staleDirs.isEmpty {
            scheduleLocalFolderSizeCalculation(paneID: id, targets: staleDirs, markCalculating: false)
        }
        if !globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (globalLocalTargetPaneID ?? activeLocalPaneID) == id {
            triggerGlobalLocalSearch()
        }
    }

    private static func shouldAutoCalculateLocalSubfolders(in dirURL: URL) -> Bool {
        let p = dirURL.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let skipped: Set<String> = [
            "/", "/System", "/Library", "/Volumes", "/Applications",
            "/Users", "/private", "/dev", "/cores", home
        ]
        return !skipped.contains(p)
    }

    func calculateLocalFolderSizes(paneID: UUID, urls: [URL]? = nil) {
        guard let idx = localPanes.firstIndex(where: { $0.id == paneID }) else { return }
        let selectedURLs = urls ?? localPanes[idx].items.filter(\.isDirectory).map(\.url)
        let allowedPaths = Set(selectedURLs.map { $0.standardizedFileURL.path })
        var targets: [(url: URL, mtime: Date?)] = []
        for item in localPanes[idx].items where item.isDirectory && allowedPaths.contains(item.url.standardizedFileURL.path) {
            targets.append((url: item.url, mtime: item.modifiedAt))
        }
        guard !targets.isEmpty else { return }
        scheduleLocalFolderSizeCalculation(paneID: paneID, targets: targets, markCalculating: true)
    }

    private func scheduleLocalFolderSizeCalculation(paneID: UUID, targets: [(url: URL, mtime: Date?)], markCalculating: Bool) {
        localSizeTasks[paneID]?.cancel()
        let myGen = (localSizeGeneration[paneID] ?? 0) &+ 1
        localSizeGeneration[paneID] = myGen
        let limited = Array(targets.prefix(100))
        let limitedPaths = Set(limited.map { $0.url.standardizedFileURL.path })
        if markCalculating, let idx = localPanes.firstIndex(where: { $0.id == paneID }) {
            for itemIdx in localPanes[idx].items.indices {
                if limitedPaths.contains(localPanes[idx].items[itemIdx].url.standardizedFileURL.path) {
                    localPanes[idx].items[itemIdx].isCalculatingSize = true
                }
            }
        }

        let store = localFolderSizeStore
        localSizeTasks[paneID] = Task { [weak self] in
            guard let self else { return }
            defer {
                store.flushAsync()
                if self.localSizeGeneration[paneID] == myGen {
                    if markCalculating, let idx = self.localPanes.firstIndex(where: { $0.id == paneID }) {
                        for itemIdx in self.localPanes[idx].items.indices {
                            if limitedPaths.contains(self.localPanes[idx].items[itemIdx].url.standardizedFileURL.path),
                               self.localPanes[idx].items[itemIdx].isCalculatingSize {
                                self.localPanes[idx].items[itemIdx].isCalculatingSize = false
                            }
                        }
                    }
                    self.localSizeTasks.removeValue(forKey: paneID)
                }
            }
            for target in limited {
                if Task.isCancelled { return }
                let targetPath = target.url.standardizedFileURL.path
                let computed = await Task.detached(priority: .utility) {
                    LocalFolderSizeStore.calculateDirectorySize(at: target.url)
                }.value
                guard !Task.isCancelled else { return }
                if let size = computed {
                    store.store(size: size, forPath: targetPath, dirMtime: target.mtime, persist: false)
                    self.applyCalculatedLocalSize(size, forPath: targetPath, paneID: paneID)
                } else {
                    self.clearLocalCalculatingFlag(forPath: targetPath, paneID: paneID)
                }
            }
        }
    }

    private func applyCalculatedLocalSize(_ size: Int64, forPath path: String, paneID: UUID) {
        if let paneIdx = localPanes.firstIndex(where: { $0.id == paneID }),
           let itemIdx = localPanes[paneIdx].items.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
            localPanes[paneIdx].items[itemIdx].calculatedSize = size
            localPanes[paneIdx].items[itemIdx].isCalculatingSize = false
        }
        if let hitIdx = globalLocalSearchResults.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
            globalLocalSearchResults[hitIdx].calculatedSize = size
            globalLocalSearchResults[hitIdx].isCalculatingSize = false
        }
    }

    private func clearLocalCalculatingFlag(forPath path: String, paneID: UUID) {
        if let paneIdx = localPanes.firstIndex(where: { $0.id == paneID }),
           let itemIdx = localPanes[paneIdx].items.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
            localPanes[paneIdx].items[itemIdx].isCalculatingSize = false
        }
    }

    func targetLocalPaneForGlobalSearch() -> LocalPaneState? {
        if let targetID = globalLocalTargetPaneID,
           let pane = localPanes.first(where: { $0.id == targetID }) {
            return pane
        }
        return localPanes.first(where: { $0.id == activeLocalPaneID }) ?? localPanes.first
    }

    func stopLocalIndexing() {
        userStoppedLocalIndex = true
        localIndexCancelFlag.cancel()
        WorkspaceRegistry.shared.activeLocalIndexCancelFlag?.cancel()
        localIndexTask?.cancel()
        localIndexTask = nil
        isBuildingLocalIndex = false
        localIndexPhase = 0
        localIndexCurrentPath = ""
        localIndexPaused = !localSearchIndexStore.isCompleted && localSearchIndexStore.hasPartialIndex
    }

    func clearLocalSearchIndexCache() {
        stopLocalIndexing()
        localSearchIndexStore.clear(removeDiskCache: true)
        globalLocalSearchScannedCount = 0
        globalLocalSearchCompleted = false
        globalLocalSearchProgress = 0.0
        localIndexPaused = false
        localIndexPhase = 0
        localIndexCurrentPath = ""
        globalLocalSearchResults = []
    }

    func rebuildLocalSearchIndex() {
        userStoppedLocalIndex = false
        localIndexPaused = false
        localIndexCancelFlag.cancel()
        let prevTask = WorkspaceRegistry.shared.activeLocalIndexTask ?? localIndexTask
        WorkspaceRegistry.shared.activeLocalIndexCancelFlag?.cancel()
        WorkspaceRegistry.shared.activeLocalIndexCancelFlag = nil
        WorkspaceRegistry.shared.isLocalIndexBuildActive = false
        WorkspaceRegistry.shared.isLocalIndexSilentRefreshing = false
        localIndexTask?.cancel()
        localIndexTask = nil
        isBuildingLocalIndex = false
        let targetPath = targetLocalPaneForGlobalSearch()?.directoryURL.standardizedFileURL.path
        globalLocalSearchCompleted = false
        globalLocalSearchProgress = 0.02
        globalLocalSearchScannedCount = 0
        if let prevTask {
            Task { @MainActor [weak self] in
                await prevTask.value
                guard let self, !self.userStoppedLocalIndex else { return }
                self.localSearchIndexStore.clear(removeDiskCache: false)
                self.startWholeMacLocalIndex(priorityRoot: targetPath, resume: false)
            }
        } else {
            localSearchIndexStore.clear(removeDiskCache: false)
            startWholeMacLocalIndex(priorityRoot: targetPath, resume: false)
        }
    }

    func resumeLocalSearchIndex() {
        userStoppedLocalIndex = false
        localIndexPaused = false
        let targetURL = targetLocalPaneForGlobalSearch()?.directoryURL.standardizedFileURL
        startWholeMacLocalIndex(priorityRoot: targetURL?.path, resume: true)
    }

    private func startWholeMacLocalIndex(priorityRoot: String?, resume: Bool, isSilentRefresh: Bool = false) {
        if isBuildingLocalIndex || WorkspaceRegistry.shared.isLocalIndexBuildActive || WorkspaceRegistry.shared.isLocalIndexSilentRefreshing { return }
        let showHidden = settings.showHiddenLocalFiles
        if !isSilentRefresh {
            if !resume || !localSearchIndexStore.matchesShowHidden(showHidden) {
                if !resume {
                    localSearchIndexStore.clear()
                } else if localSearchIndexStore.hasPartialIndex && !localSearchIndexStore.matchesShowHidden(showHidden) {
                    localSearchIndexStore.clear()
                }
            }
            if localSearchIndexStore.isCompleted && localSearchIndexStore.matchesShowHidden(showHidden) {
                globalLocalSearchCompleted = true
                globalLocalSearchProgress = 1.0
                globalLocalSearchScannedCount = localSearchIndexStore.entryCount
                localIndexPaused = false
                return
            }
        }

        let flag = CancelFlag()
        localIndexCancelFlag = flag
        WorkspaceRegistry.shared.activeLocalIndexCancelFlag = flag
        if isSilentRefresh {
            WorkspaceRegistry.shared.isLocalIndexSilentRefreshing = true
        } else {
            WorkspaceRegistry.shared.isLocalIndexBuildActive = true
            isBuildingLocalIndex = true
            localIndexPaused = false
            globalLocalSearchCompleted = false
            if globalLocalSearchProgress < 0.02 {
                globalLocalSearchProgress = 0.02
            }
            WorkspaceRegistry.shared.liveLocalIndexProgress = (globalLocalSearchScannedCount, globalLocalSearchProgress)
        }
        let store = localSearchIndexStore
        var lastResearchTime = CFAbsoluteTimeGetCurrent()

        let newTask = Task { [weak self] in
            let report: @Sendable (LocalCrawlProgress) -> Void = { [weak self] prog in
                Task { @MainActor in
                    guard let self, !flag.isCancelled else { return }
                    if isSilentRefresh {
                        if prog.isCompleted {
                            self.globalLocalSearchScannedCount = prog.scannedCount
                            self.globalLocalSearchCompleted = true
                            self.globalLocalSearchProgress = 1.0
                            if !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                self.runInstantLocalSearchOnly()
                            }
                        }
                        return
                    }
                    self.latestLocalCrawlProgress = prog
                    WorkspaceRegistry.shared.liveLocalIndexProgress = (prog.scannedCount, prog.progress)
                    if !self.showLocalGlobalSearch && !prog.isCompleted {
                        return
                    }
                    self.localIndexPhase = prog.phase
                    self.globalLocalSearchScannedCount = prog.scannedCount
                    self.globalLocalSearchProgress = prog.progress
                    self.localIndexCurrentPath = prog.currentPath
                    if prog.isCompleted {
                        self.globalLocalSearchCompleted = true
                        self.isBuildingLocalIndex = false
                        self.localIndexPaused = false
                        self.localIndexPhase = 0
                        self.localIndexCurrentPath = ""
                        if !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.runInstantLocalSearchOnly()
                        }
                    } else {
                        let now = CFAbsoluteTimeGetCurrent()
                        if self.showLocalGlobalSearch &&
                            now - lastResearchTime >= 1.2 &&
                            !self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            lastResearchTime = now
                            self.runInstantLocalSearchOnly()
                        }
                    }
                }
            }

            await Task.detached(priority: .utility) {
                store.buildWholeMacIndex(
                    priorityRoot: priorityRoot,
                    showHidden: showHidden,
                    resume: resume,
                    isSilentRefresh: isSilentRefresh,
                    isCancelled: { flag.isCancelled },
                    onProgress: report
                )
            }.value

            if WorkspaceRegistry.shared.activeLocalIndexCancelFlag === flag {
                WorkspaceRegistry.shared.activeLocalIndexCancelFlag = nil
                WorkspaceRegistry.shared.activeLocalIndexTask = nil
                WorkspaceRegistry.shared.liveLocalIndexProgress = nil
                WorkspaceRegistry.shared.isLocalIndexBuildActive = false
                WorkspaceRegistry.shared.isLocalIndexSilentRefreshing = false
            }
            guard let self else { return }
            if !isSilentRefresh {
                if flag.isCancelled {
                    self.isBuildingLocalIndex = false
                    self.localIndexPhase = 0
                    self.localIndexCurrentPath = ""
                    self.localIndexPaused = !store.isCompleted && store.hasPartialIndex
                } else if !store.isCompleted {
                    self.isBuildingLocalIndex = false
                    self.localIndexPhase = 0
                    self.localIndexCurrentPath = ""
                    self.localIndexPaused = store.hasPartialIndex
                }
            }
            self.localIndexTask = nil
        }
        localIndexTask = newTask
        WorkspaceRegistry.shared.activeLocalIndexTask = newTask
    }

    func triggerGlobalLocalSearch(forceRebuildCache: Bool = false) {
        if forceRebuildCache {
            rebuildLocalSearchIndex()
        }
        guard let targetPane = targetLocalPaneForGlobalSearch() else { return }
        globalLocalTargetPaneID = targetPane.id
        let query = globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !query.isEmpty else {
            globalLocalSearchTask?.cancel()
            globalLocalSearchTask = nil
            globalLocalSearchResults = []
            isSearchingGlobalLocal = false
            return
        }

        // Kick off whole-Mac background index only when the dedicated setting is enabled.
        if settings.autoBuildLocalSearchIndex &&
            !forceRebuildCache &&
            !isBuildingLocalIndex &&
            !userStoppedLocalIndex &&
            (!localSearchIndexStore.isCompleted || !localSearchIndexStore.matchesShowHidden(settings.showHiddenLocalFiles)) {
            startWholeMacLocalIndex(priorityRoot: targetPane.directoryURL.standardizedFileURL.path, resume: true)
        }

        globalLocalSearchTask?.cancel()
        globalLocalSearchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled else { return }
            self.runInstantLocalSearchOnly()
        }
    }

    private func runInstantLocalSearchOnly() {
        guard let targetPane = targetLocalPaneForGlobalSearch() else { return }
        let query = globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            globalLocalSearchResults = []
            isSearchingGlobalLocal = false
            return
        }
        let dirURL = targetPane.directoryURL.standardizedFileURL
        let basePath = dirURL.path == "/" ? "/" : dirURL.path + "/"
        let resolvedDirPath = dirURL.resolvingSymlinksInPath().path
        let resolvedBasePath = resolvedDirPath == "/" ? "/" : resolvedDirPath + "/"
        let showHidden = settings.showHiddenLocalFiles
        let store = localSearchIndexStore
        let sizeStore = localFolderSizeStore

        localSearchGeneration &+= 1
        let myGen = localSearchGeneration
        isSearchingGlobalLocal = true
        globalLocalSearchTask?.cancel()
        globalLocalSearchTask = Task { [weak self] in
            let hits = await Task.detached(priority: .userInitiated) { () -> [LocalFileItem] in
                _ = store.loadFromDiskIfNeeded()
                let rawHits = store.search(
                    query: query,
                    preferredRoot: dirURL.path,
                    showHidden: showHidden,
                    includeSpotlight: true,
                    limit: 250
                )
                return rawHits.map { h in
                    let url = URL(fileURLWithPath: h.path)
                    let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                    let isDir = vals?.isDirectory ?? h.isDirectory
                    let size = Int64(vals?.fileSize ?? 0)
                    let mdate = vals?.contentModificationDate
                    let cachedDirSize: Int64? = isDir
                        ? sizeStore.lookup(path: h.path, currentMtime: mdate)?.size
                        : nil
                    let displayParent: String
                    if h.inPreferredRoot {
                        if h.path.hasPrefix(basePath) {
                            let relFull = String(h.path.dropFirst(basePath.count))
                            let relParent = (relFull as NSString).deletingLastPathComponent
                            displayParent = (relParent == "." || relParent.isEmpty) ? "" : relParent
                        } else if h.path.hasPrefix(resolvedBasePath) {
                            let relFull = String(h.path.dropFirst(resolvedBasePath.count))
                            let relParent = (relFull as NSString).deletingLastPathComponent
                            displayParent = (relParent == "." || relParent.isEmpty) ? "" : relParent
                        } else {
                            displayParent = ""
                        }
                    } else {
                        displayParent = h.parentPath
                    }
                    return LocalFileItem(
                        url: url,
                        name: h.name,
                        isDirectory: isDir,
                        size: size,
                        calculatedSize: cachedDirSize,
                        modifiedAt: mdate,
                        relativePath: displayParent.isEmpty ? nil : displayParent,
                        isInCurrentFolder: h.inPreferredRoot
                    )
                }
            }.value

            guard let self else { return }
            guard !Task.isCancelled, self.localSearchGeneration == myGen else { return }
            let stillSameQuery = self.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query
            guard stillSameQuery else { return }
            self.globalLocalSearchResults = hits
            self.isSearchingGlobalLocal = false
        }
    }

    @discardableResult
    func navigateLocalPane(id: UUID, to url: URL, selectFileURL: URL? = nil, recordHistory: Bool = true) -> Bool {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }) else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let standardized = url.standardizedFileURL
        let previousURL = localPanes[idx].directoryURL
        if recordHistory && standardized != previousURL {
            localPanes[idx].backHistory.append(previousURL)
            if localPanes[idx].backHistory.count > 40 {
                localPanes[idx].backHistory.removeFirst(localPanes[idx].backHistory.count - 40)
            }
            localPanes[idx].forwardHistory.removeAll()
        }
        if standardized != previousURL {
            localPanes[idx].searchQuery = ""
        }
        localPanes[idx].directoryURL = standardized
        localPanes[idx].pathInput = standardized.path
        activeLocalPaneID = id
        focusedSide = .local
        refreshLocalPane(id: id)
        watchLocalPaneDirectory(id: id, url: standardized)
        if let selectFileURL {
            localPanes[idx].selectedIDs = [selectFileURL.path]
        }
        settings.recordRecentLocalDirectory(standardized.path)
        persistLocalPanes()
        return true
    }

    func navigateLocalPaneBack(id: UUID) {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }),
              let prev = localPanes[idx].backHistory.last else { return }
        let current = localPanes[idx].directoryURL
        guard navigateLocalPane(id: id, to: prev, recordHistory: false),
              let updatedIdx = localPanes.firstIndex(where: { $0.id == id }) else { return }
        _ = localPanes[updatedIdx].backHistory.popLast()
        localPanes[updatedIdx].forwardHistory.append(current)
    }

    func navigateLocalPaneForward(id: UUID) {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }),
              let next = localPanes[idx].forwardHistory.last else { return }
        let current = localPanes[idx].directoryURL
        guard navigateLocalPane(id: id, to: next, recordHistory: false),
              let updatedIdx = localPanes.firstIndex(where: { $0.id == id }) else { return }
        _ = localPanes[updatedIdx].forwardHistory.popLast()
        localPanes[updatedIdx].backHistory.append(current)
    }

    func submitLocalPathInput(id: UUID) {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }) else { return }
        let raw = localPanes[idx].pathInput
        let currentURL = localPanes[idx].directoryURL
        if let resolved = AppSettings.resolvePathInput(raw, relativeTo: currentURL) {
            navigateLocalPane(id: id, to: resolved.directoryURL, selectFileURL: resolved.selectFileURL)
        } else {
            showToast(settings.tf("vm.pathNotFound", raw))
            localPanes[idx].pathInput = currentURL.path
        }
    }

    func chooseFolderForLocalPane(id: UUID) {
        guard let idx = localPanes.firstIndex(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = localPanes[idx].directoryURL
        panel.prompt = settings.t("vm.promptSwitchFolder")
        if panel.runModal() == .OK, let url = panel.url {
            navigateLocalPane(id: id, to: url)
        }
    }

    func presentNewLocalFolder(paneID: UUID) {
        activeLocalPaneID = paneID
        newLocalFolderPaneID = paneID
        newLocalFolderName = ""
        showNewLocalFolderAlert = true
    }

    func createLocalFolder() {
        let targetID = newLocalFolderPaneID ?? activeLocalPaneID
        guard let idx = localPanes.firstIndex(where: { $0.id == targetID }) ?? (localPanes.isEmpty ? nil : 0) else { return }
        let name = newLocalFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard let targetURL = ListingParser.safeLocalDestination(baseDir: localPanes[idx].directoryURL, relativeName: name, isDirectory: true) else {
            showToast(settings.t("vm.invalidName"))
            return
        }
        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: false)
            localSearchIndexStore.upsertPath(targetURL.path, isDirectory: true)
            newLocalFolderName = ""
            refreshAllLocalPanes()
            if let refreshedIdx = localPanes.firstIndex(where: { $0.id == targetID }) {
                localPanes[refreshedIdx].selectedIDs = [targetURL.path]
            }
        } catch {
            showToast(settings.tf("vm.createFolderFailed", error.localizedDescription))
        }
    }

    func navigateLocalPaneUp(id: UUID) {
        guard let pane = localPanes.first(where: { $0.id == id }) else { return }
        let parent = pane.directoryURL.deletingLastPathComponent()
        if parent.path != pane.directoryURL.path {
            navigateLocalPane(id: id, to: parent)
        }
    }

    // MARK: - Shared Transfers & Logs Management

    func cancelTransfer(_ id: UUID) {
        for pane in remotePanes {
            if pane.cancelTransfer(id) { return }
        }
        updateTask(id) { $0.status = .cancelled; $0.bytesPerSecond = 0 }
        persistTransfers()
    }

    func retryTransfer(_ task: TransferTask) {
        let targetPane: RemotePaneSession?
        if let key = task.sourceServerKey {
            targetPane = remotePanes.first(where: { $0.isConnected && $0.activeProfile?.snapshotServerKey == key })
            guard let targetPane else {
                showToast(settings.t("vm.retryRequiresOriginalServer"))
                return
            }
            targetPane.retryTransfer(task)
            return
        }
        if activeRemotePane.isConnected {
            targetPane = activeRemotePane
        } else {
            targetPane = remotePanes.first(where: \.isConnected)
        }
        guard let targetPane else {
            showToast(settings.t("vm.connectFirst"))
            return
        }
        targetPane.retryTransfer(task)
    }

    func clearCompletedTransfers() {
        var list = WorkspaceRegistry.shared.sharedTransfers
        list.removeAll { $0.status == .completed || $0.status == .skipped || $0.status == .cancelled }
        WorkspaceRegistry.shared.setSharedTransfers(list)
        persistTransfers()
    }

    func clearAllTransfers() {
        var list = WorkspaceRegistry.shared.sharedTransfers
        list.removeAll { $0.status != .running && $0.status != .queued }
        WorkspaceRegistry.shared.setSharedTransfers(list)
        persistTransfers()
    }

    func deleteTransfer(_ id: UUID) {
        if let task = WorkspaceRegistry.shared.sharedTransfers.first(where: { $0.id == id }),
           task.status == .running || task.status == .queued {
            cancelTransfer(id)
        }
        var list = WorkspaceRegistry.shared.sharedTransfers
        list.removeAll { $0.id == id }
        WorkspaceRegistry.shared.setSharedTransfers(list)
        persistTransfers()
    }

    func clearLogs() {
        logSaveWorkItem?.cancel()
        logSaveWorkItem = nil
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogs.removeAll()
        WorkspaceRegistry.shared.setSharedLogs([])
        historyStore.clearLogs()
    }

    func deleteLog(_ id: UUID) {
        flushPendingLogs()
        var list = WorkspaceRegistry.shared.sharedLogs
        list.removeAll { $0.id == id }
        WorkspaceRegistry.shared.setSharedLogs(list)
        scheduleSaveLogs()
    }

    // MARK: - Internal Persistence & Feedback Helpers

    internal func insertTransfer(_ task: TransferTask) {
        var list = WorkspaceRegistry.shared.sharedTransfers
        list.insert(task, at: 0)
        if list.count > TransferHistoryStore.maxTransfers {
            list.removeLast(list.count - TransferHistoryStore.maxTransfers)
        }
        WorkspaceRegistry.shared.setSharedTransfers(list)
        persistTransfers()
    }

    internal func persistTransfers() {
        historyStore.saveTransfers(WorkspaceRegistry.shared.sharedTransfers)
    }

    private func scheduleSaveLogs() {
        logSaveWorkItem?.cancel()
        logSaveWorkItem = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.historyStore.saveLogs(WorkspaceRegistry.shared.sharedLogs)
        }
    }

    private func flushPendingLogs() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard !pendingLogs.isEmpty else { return }
        var list = WorkspaceRegistry.shared.sharedLogs
        list.append(contentsOf: pendingLogs)
        pendingLogs.removeAll(keepingCapacity: true)
        if list.count > TransferHistoryStore.maxLogs {
            list.removeFirst(list.count - TransferHistoryStore.maxLogs)
        }
        WorkspaceRegistry.shared.setSharedLogs(list)
    }

    internal func flushHistoryPersistence() {
        flushPendingLogs()
        logSaveWorkItem?.cancel()
        logSaveWorkItem = nil
        historyStore.saveTransfers(WorkspaceRegistry.shared.sharedTransfers)
        historyStore.saveLogs(WorkspaceRegistry.shared.sharedLogs)
    }

    func appendLog(_ direction: LogDirection, _ message: String) {
        pendingLogs.append(LogEntry(direction: direction, message: message))
        if pendingLogs.count >= 200 {
            flushPendingLogs()
            scheduleSaveLogs()
            return
        }
        if logFlushTask == nil {
            logFlushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, !Task.isCancelled else { return }
                self.flushPendingLogs()
                self.scheduleSaveLogs()
            }
        }
    }

    internal func updateTask(_ id: UUID, _ mutate: (inout TransferTask) -> Void) {
        var list = WorkspaceRegistry.shared.sharedTransfers
        if let idx = list.firstIndex(where: { $0.id == id }) {
            mutate(&list[idx])
            WorkspaceRegistry.shared.setSharedTransfers(list)
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }
}
