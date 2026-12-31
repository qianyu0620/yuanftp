import Foundation
import UniformTypeIdentifiers
import YuanFTPCore

struct LocalDragEnvelope: Codable, Sendable {
    let kind: String
    let paths: [String]

    init(paths: [String]) {
        self.kind = DragPayloadHelper.localKind
        self.paths = paths
    }
}

struct RemoteDragItem: Codable, Sendable {
    let name: String
    let rawNameBytes: Data
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let symlinkTarget: String?
    let size: Int64
    let modifiedAt: Date?
    let permissions: String?

    init(from item: RemoteItem) {
        self.name = item.name
        self.rawNameBytes = item.rawNameBytes
        self.path = item.path
        self.isDirectory = item.isDirectory
        self.isSymlink = item.isSymlink
        self.symlinkTarget = item.symlinkTarget
        self.size = item.size
        self.modifiedAt = item.modifiedAt
        self.permissions = item.permissions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.rawNameBytes = try c.decode(Data.self, forKey: .rawNameBytes)
        self.path = try c.decode(String.self, forKey: .path)
        self.isDirectory = try c.decode(Bool.self, forKey: .isDirectory)
        self.isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
        self.symlinkTarget = try c.decodeIfPresent(String.self, forKey: .symlinkTarget)
        self.size = try c.decode(Int64.self, forKey: .size)
        self.modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt)
        self.permissions = try c.decodeIfPresent(String.self, forKey: .permissions)
    }

    func toRemoteItem() -> RemoteItem {
        RemoteItem(
            name: name,
            rawNameBytes: rawNameBytes,
            path: path,
            isDirectory: isDirectory,
            isSymlink: isSymlink,
            symlinkTarget: symlinkTarget,
            size: size,
            modifiedAt: modifiedAt,
            permissions: permissions
        )
    }
}

struct RemoteDragEnvelope: Codable, Sendable {
    let kind: String
    let sourceWindowID: UUID
    let sourceRemotePaneID: UUID?
    let items: [RemoteDragItem]

    init(sourceWindowID: UUID, sourceRemotePaneID: UUID? = nil, items: [RemoteItem]) {
        self.kind = DragPayloadHelper.remoteKind
        self.sourceWindowID = sourceWindowID
        self.sourceRemotePaneID = sourceRemotePaneID
        self.items = items.map(RemoteDragItem.init(from:))
    }
}

struct RemoteDropSourceKey: Hashable, Sendable {
    let windowID: UUID
    let paneID: UUID?
}

enum DragPayloadHelper {
    static let localKind = "yuanftp.local"
    static let remoteKind = "yuanftp.remote"

    /// Custom `.item`-conforming UTTypes that do NOT conform to `public.data` or `public.json`,
    /// so Finder never materializes internal drag metadata as `JSON.json`.
    static let localDragUTI: UTType = UTType(filenameExtension: "yuanftplocal", conformingTo: .item)!
    static let remoteDragUTI: UTType = UTType(filenameExtension: "yuanftpremote", conformingTo: .item)!

    /// Picks the exact UTI and `suggestedName` for `NSItemProvider.registerFileRepresentation`
    /// so macOS `FilePromiseProvider` preserves the original filename & extension without doubling it
    /// (e.g. avoids `实验报告.docx.docx`) and preserves non-preferred extensions (`photo.jpg`, `index.htm`).
    static func resolvePromiseTypeAndSuggestedName(fileName: String, isDirectory: Bool) -> (typeID: String, suggestedName: String) {
        if isDirectory {
            return (UTType.folder.identifier, fileName)
        }
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty,
           let ut = UTType(filenameExtension: ext),
           !ut.isDynamic,
           let prefExt = ut.preferredFilenameExtension,
           prefExt.caseInsensitiveCompare(ext) == .orderedSame {
            return (ut.identifier, (fileName as NSString).deletingPathExtension)
        }
        return (UTType.data.identifier, fileName)
    }

    static func makeLocalItemProvider(primaryURL: URL, allURLs: [URL]) -> NSItemProvider {
        let provider = NSItemProvider()
        // Register the real file URL FIRST so dragging out to Finder copies/moves the actual file.
        provider.registerObject(primaryURL as NSURL, visibility: .all)
        let envelope = LocalDragEnvelope(paths: allURLs.map(\.path))
        if let data = try? JSONEncoder().encode(envelope) {
            provider.registerDataRepresentation(
                forTypeIdentifier: localDragUTI.identifier,
                visibility: .ownProcess
            ) { completion in
                completion(data, nil)
                return nil
            }
        }
        return provider
    }

    static func makeRemoteItemProvider(
        windowID: UUID,
        remotePaneID: UUID,
        primaryItem: RemoteItem,
        allItems: [RemoteItem]
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        let info = resolvePromiseTypeAndSuggestedName(fileName: primaryItem.name, isDirectory: primaryItem.isDirectory)
        provider.suggestedName = info.suggestedName

        // Register real file/folder promise FIRST so dragging to Finder downloads the actual file/folder.
        provider.registerFileRepresentation(
            forTypeIdentifier: info.typeID,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let progress = Progress(totalUnitCount: max(1, primaryItem.size > 0 ? primaryItem.size : 100))
            Task { @MainActor in
                guard let vm = WorkspaceRegistry.shared.viewModel(for: windowID),
                      let session = vm.remotePane(id: remotePaneID),
                      session.isConnected else {
                    DispatchQueue.global(qos: .userInitiated).async {
                        completion(nil, false, YuanFTPError.connectionFailed(L10n.t("vm.connectFirst")))
                    }
                    return
                }
                await session.fulfillFinderPromiseDownload(
                    item: primaryItem,
                    progress: progress,
                    completion: completion
                )
            }
            return progress
        }

        // Register internal multi-select metadata SECOND under non-data `.item` UTI for in-app drops.
        let envelope = RemoteDragEnvelope(sourceWindowID: windowID, sourceRemotePaneID: remotePaneID, items: allItems)
        if let data = try? JSONEncoder().encode(envelope) {
            provider.registerDataRepresentation(
                forTypeIdentifier: remoteDragUTI.identifier,
                visibility: .ownProcess
            ) { completion in
                completion(data, nil)
                return nil
            }
        }
        return provider
    }

    /// Loads local file URLs dragged either from YuanFTP's local panes (multi-select aware)
    /// or externally from Finder. Explicitly ignores remote-to-remote drags (`yuanftp.remote`).
    static func loadLocalDropURLs(
        from providers: [NSItemProvider],
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        let localType = localDragUTI.identifier
        let fileURLType = UTType.fileURL.identifier

        let internalProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(localType) }
        if !internalProviders.isEmpty {
            let group = DispatchGroup()
            let box = LockedURLBox()
            for provider in internalProviders {
                group.enter()
                provider.loadDataRepresentation(forTypeIdentifier: localType) { data, _ in
                    defer { group.leave() }
                    guard let data,
                          let env = try? JSONDecoder().decode(LocalDragEnvelope.self, from: data),
                          env.kind == localKind else { return }
                    let urls = env.paths.map { URL(fileURLWithPath: $0) }
                    box.append(contentsOf: urls)
                }
            }
            group.notify(queue: .main) {
                let unique = deduplicateURLs(box.drain())
                if !unique.isEmpty {
                    Task { @MainActor in completion(unique) }
                }
            }
            return
        }

        let urlProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(fileURLType) }
        guard !urlProviders.isEmpty else { return }
        let group = DispatchGroup()
        let box = LockedURLBox()
        for provider in urlProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                defer { group.leave() }
                if let url {
                    box.append(url)
                }
            }
        }
        group.notify(queue: .main) {
            let unique = deduplicateURLs(box.drain())
            if !unique.isEmpty {
                Task { @MainActor in completion(unique) }
            }
        }
    }

    /// Loads remote items dragged from any YuanFTP remote pane or inline global search pane.
    static func loadRemoteDrop(
        from providers: [NSItemProvider],
        completion: @escaping @MainActor (UUID, UUID?, [RemoteItem]) -> Void
    ) {
        let remoteType = remoteDragUTI.identifier
        let internalProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(remoteType) }
        guard !internalProviders.isEmpty else { return }

        let group = DispatchGroup()
        let box = LockedRemoteBox()
        for provider in internalProviders {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: remoteType) { data, _ in
                defer { group.leave() }
                guard let data,
                      let env = try? JSONDecoder().decode(RemoteDragEnvelope.self, from: data),
                      env.kind == remoteKind,
                      !env.items.isEmpty else { return }
                box.append(
                    key: RemoteDropSourceKey(windowID: env.sourceWindowID, paneID: env.sourceRemotePaneID),
                    items: env.items.map { $0.toRemoteItem() }
                )
            }
        }
        group.notify(queue: .main) {
            let collected = box.drain()
            for (source, items) in collected {
                var seen = Set<String>()
                let dedup = items.filter { seen.insert($0.id).inserted }
                if !dedup.isEmpty {
                    Task { @MainActor in completion(source.windowID, source.paneID, dedup) }
                }
            }
        }
    }

    private static func deduplicateURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

private final class LockedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }

    func append(contentsOf urls: [URL]) {
        lock.lock()
        storage.append(contentsOf: urls)
        lock.unlock()
    }

    func drain() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        let out = storage
        storage.removeAll()
        return out
    }
}

private final class LockedRemoteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RemoteDropSourceKey: [RemoteItem]] = [:]

    func append(key: RemoteDropSourceKey, items: [RemoteItem]) {
        lock.lock()
        storage[key, default: []].append(contentsOf: items)
        lock.unlock()
    }

    func drain() -> [RemoteDropSourceKey: [RemoteItem]] {
        lock.lock()
        defer { lock.unlock() }
        let out = storage
        storage.removeAll()
        return out
    }
}

/// Tracks open workspace windows weakly and coordinates cross-pane/cross-window client pools,
/// host concurrency slot budgets, background worker teardowns, and single-owner remote indexing
/// so multiple panes or windows never collide with `421` session-limit errors.
@MainActor
final class WorkspaceRegistry {
    static let shared = WorkspaceRegistry()

    private final class WeakBox {
        weak var vm: WorkspaceViewModel?
        init(_ vm: WorkspaceViewModel) { self.vm = vm }
    }

    private struct ManagedClientLease {
        let id: ObjectIdentifier
        let serverKey: String
        let hostKey: String
        let client: any RemoteClient
        var sessionIDs: Set<UUID>
        var activeTransferCount: Int = 0
    }

    private var entries: [UUID: WeakBox] = [:]
    private var clientPoolByServer: [String: [ManagedClientLease]] = [:]
    private var serverForegroundBusyCounts: [String: Int] = [:]
    private var hostForegroundBusyCounts: [String: Int] = [:]
    private var pendingHostTeardowns: [String: [UUID: Task<Void, Never>]] = [:]
    private var interactiveConnectWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var interactiveConnectBusy: Set<String> = []
    private var inFlightBackgroundConnects: [String: [UUID: any RemoteClient]] = [:]
    private var activeIndexOwnerByServer: [String: UUID] = [:]
    private var activeAutoScanOwnerByServer: [String: UUID] = [:]
    private(set) var discoveredHostSessionLimit: [String: Int] = [:]
    var knownSingleSlotHosts: Set<String> = []

    // Global whole-Mac local index coordination (prevents duplicate crawls across windows / silent refreshes)
    var isLocalIndexBuildActive: Bool = false
    var isLocalIndexSilentRefreshing: Bool = false
    var activeLocalIndexCancelFlag: CancelFlag?
    var activeLocalIndexTask: Task<Void, Never>?
    var liveLocalIndexProgress: (scanned: Int, progress: Double)?

    // Process-wide authoritative transfer/log history & global subscription results across all windows
    private var didLoadSharedHistory = false
    private(set) var sharedTransfers: [TransferTask] = []
    private(set) var sharedLogs: [LogEntry] = []
    var sharedGlobalSubscriptionResultsByServer: [String: [SubscribedFolderCheckResult]] = [:]

    func ensureSharedHistoryLoaded(from store: TransferHistoryStore) {
        guard !didLoadSharedHistory else { return }
        didLoadSharedHistory = true
        sharedTransfers = store.loadTransfers()
        sharedLogs = store.loadLogs()
    }

    func setSharedTransfers(_ newValue: [TransferTask]) {
        sharedTransfers = newValue
        for vm in allViewModels {
            vm.syncTransfersFromRegistry(newValue)
        }
    }

    func setSharedLogs(_ newValue: [LogEntry]) {
        sharedLogs = newValue
        for vm in allViewModels {
            vm.syncLogsFromRegistry(newValue)
        }
    }

    func broadcastGlobalSubscriptionResults(serverKey: String, results: [SubscribedFolderCheckResult]) {
        sharedGlobalSubscriptionResultsByServer[serverKey] = results
        for vm in allViewModels {
            vm.syncGlobalSubscriptionResultsFromRegistry(serverKey: serverKey, results: results)
        }
    }

    func hasActiveTransfers(onServerKey serverKey: String) -> Bool {
        prune()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes where pane.isConnected && pane.activeProfile?.snapshotServerKey == serverKey {
                if pane.hasActiveTransferActivity {
                    return true
                }
            }
        }
        return false
    }

    func hasActiveTransfers(onHostKey hostKey: String, serverKey: String) -> Bool {
        prune()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes where pane.isConnected {
                guard let p = pane.activeProfile else { continue }
                if p.snapshotServerKey == serverKey || vm.hostCoordinationKey(for: p) == hostKey {
                    if pane.hasActiveTransferActivity {
                        return true
                    }
                }
            }
        }
        return false
    }

    func liveInteractiveClientCount(onHostKey hostKey: String) -> Int {
        pruneLeases()
        var distinct = Set<ObjectIdentifier>()
        for leases in clientPoolByServer.values {
            for lease in leases where lease.hostKey == hostKey {
                distinct.insert(lease.id)
            }
        }
        if !distinct.isEmpty {
            return distinct.count
        }
        return allConnectedPaneCount(onHostKey: hostKey)
    }

    func withInteractiveConnectGate<T>(hostKey: String, _ body: @MainActor () async throws -> T) async rethrows -> T {
        if interactiveConnectBusy.contains(hostKey) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                interactiveConnectWaiters[hostKey, default: []].append(cont)
            }
        } else {
            interactiveConnectBusy.insert(hostKey)
        }
        defer {
            if var queue = interactiveConnectWaiters[hostKey], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    interactiveConnectWaiters.removeValue(forKey: hostKey)
                } else {
                    interactiveConnectWaiters[hostKey] = queue
                }
                next.resume()
            } else {
                interactiveConnectBusy.remove(hostKey)
            }
        }
        return try await body()
    }

    func beginBackgroundWorkerConnect(hostKey: String, candidate: any RemoteClient) -> UUID {
        let token = UUID()
        inFlightBackgroundConnects[hostKey, default: [:]][token] = candidate
        return token
    }

    func endBackgroundWorkerConnect(hostKey: String, token: UUID) {
        inFlightBackgroundConnects[hostKey]?.removeValue(forKey: token)
        if inFlightBackgroundConnects[hostKey]?.isEmpty == true {
            inFlightBackgroundConnects.removeValue(forKey: hostKey)
        }
    }

    func claimAutoScanOwnership(serverKey: String, sessionID: UUID) -> Bool {
        prune()
        if let ownerID = activeAutoScanOwnerByServer[serverKey] {
            if ownerID == sessionID { return true }
            if let ownerPane = remotePane(id: ownerID), ownerPane.isConnected && ownerPane.isAutoScanning {
                return false
            }
        }
        activeAutoScanOwnerByServer[serverKey] = sessionID
        return true
    }

    func releaseAutoScanOwnership(serverKey: String, sessionID: UUID) {
        if activeAutoScanOwnerByServer[serverKey] == sessionID {
            activeAutoScanOwnerByServer.removeValue(forKey: serverKey)
        }
    }

    func activeBackgroundWorkerCount(onHostKey hostKey: String) -> Int {
        prune()
        var distinct = Set<ObjectIdentifier>()
        if let connecting = inFlightBackgroundConnects[hostKey] {
            for w in connecting.values {
                distinct.insert(ObjectIdentifier(w as AnyObject))
            }
        }
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for (sKey, workers) in vm.inFlightGlobalScanWorkersByServer where vm.inFlightServerScanHostKey[sKey] == hostKey {
                for w in workers { distinct.insert(ObjectIdentifier(w as AnyObject)) }
            }
            for pane in vm.remotePanes where pane.isConnected {
                if let p = pane.activeProfile, vm.hostCoordinationKey(for: p) == hostKey {
                    for w in pane.liveBackgroundWorkerClients() {
                        distinct.insert(ObjectIdentifier(w as AnyObject))
                    }
                }
            }
        }
        return distinct.count
    }

    func recordHostSessionLimitHit(hostKey: String, extraConnectingWorkers: Int = 0) {
        let active = max(1, liveInteractiveClientCount(onHostKey: hostKey) + activeBackgroundWorkerCount(onHostKey: hostKey) + extraConnectingWorkers)
        let updated = min(discoveredHostSessionLimit[hostKey] ?? Int.max, active)
        discoveredHostSessionLimit[hostKey] = updated
        if updated <= 1 {
            knownSingleSlotHosts.insert(hostKey)
        }
    }

    func resetHostSessionLimit(hostKey: String) {
        discoveredHostSessionLimit.removeValue(forKey: hostKey)
        knownSingleSlotHosts.remove(hostKey)
    }

    func isHostAtInteractiveCapacity(hostKey: String) -> Bool {
        if knownSingleSlotHosts.contains(hostKey) {
            return liveInteractiveClientCount(onHostKey: hostKey) >= 1
        }
        guard let limit = discoveredHostSessionLimit[hostKey] else { return false }
        return liveInteractiveClientCount(onHostKey: hostKey) >= limit
    }

    func availableBackgroundWorkerSlots(forHostKey hostKey: String, requested: Int, isFTPFamily: Bool) -> Int {
        guard requested > 0 else { return 0 }
        if knownSingleSlotHosts.contains(hostKey) {
            return liveInteractiveClientCount(onHostKey: hostKey) >= 1 ? 0 : min(1, requested)
        }
        if let limit = discoveredHostSessionLimit[hostKey] {
            let used = liveInteractiveClientCount(onHostKey: hostKey) + activeBackgroundWorkerCount(onHostKey: hostKey)
            return max(0, min(requested, limit - used))
        }
        if isFTPFamily && allConnectedPaneCount(onHostKey: hostKey) >= 2 {
            return min(1, requested)
        }
        return requested
    }

    func registerBackgroundTeardown(hostKey: String, workers: [any RemoteClient]) {
        guard !workers.isEmpty else { return }
        let token = UUID()
        let task = Task { [weak self] in
            for w in workers {
                await w.disconnect()
            }
            // Brief grace pause so strict session-limited servers reap closed TCP sockets before reuse.
            try? await Task.sleep(for: .milliseconds(160))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingHostTeardowns[hostKey]?.removeValue(forKey: token)
                if self.pendingHostTeardowns[hostKey]?.isEmpty == true {
                    self.pendingHostTeardowns.removeValue(forKey: hostKey)
                }
            }
        }
        pendingHostTeardowns[hostKey, default: [:]][token] = task
    }

    func awaitPendingBackgroundTeardown(forHostKey hostKey: String) async {
        while let pending = pendingHostTeardowns[hostKey], !pending.isEmpty {
            let tasks = Array(pending.values)
            for t in tasks {
                await t.value
            }
        }
    }

    func preemptAllBackgroundWorkers(forHostKey hostKey: String, preserveActiveTransfers: Bool = true) async {
        prune()
        if let connecting = inFlightBackgroundConnects.removeValue(forKey: hostKey), !connecting.isEmpty {
            registerBackgroundTeardown(hostKey: hostKey, workers: Array(connecting.values))
        }
        let vms = entries.values.compactMap(\.vm)
        for vm in vms {
            await vm.preemptGlobalSubscriptionScanForInteractiveConnect(forHostKey: hostKey)
            for pane in vm.remotePanes where pane.isConnected {
                if let p = pane.activeProfile, vm.hostCoordinationKey(for: p) == hostKey {
                    await pane.preemptAllBackgroundWorkersForOtherPaneConnect(preserveActiveTransfers: preserveActiveTransfers)
                }
            }
        }
        await awaitPendingBackgroundTeardown(forHostKey: hostKey)
    }

    func claimRemoteIndexOwnership(serverKey: String, sessionID: UUID) -> Bool {
        prune()
        if let ownerID = activeIndexOwnerByServer[serverKey] {
            if ownerID == sessionID { return true }
            if let ownerPane = remotePane(id: ownerID), ownerPane.isConnected && ownerPane.hasActiveRemoteIndexTask {
                return false
            }
        }
        activeIndexOwnerByServer[serverKey] = sessionID
        return true
    }

    func releaseRemoteIndexOwnership(serverKey: String, sessionID: UUID) {
        if activeIndexOwnerByServer[serverKey] == sessionID {
            activeIndexOwnerByServer.removeValue(forKey: serverKey)
        }
    }

    func activeIndexOwnerPane(forServerKey serverKey: String) -> RemotePaneSession? {
        prune()
        guard let ownerID = activeIndexOwnerByServer[serverKey],
              let pane = remotePane(id: ownerID),
              pane.isConnected else {
            return nil
        }
        return pane
    }

    func remotePane(id: UUID) -> RemotePaneSession? {
        prune()
        for box in entries.values {
            if let found = box.vm?.remotePanes.first(where: { $0.id == id }) {
                return found
            }
        }
        return nil
    }

    func syncRemoteIndexStateToSiblingPanes(serverKey: String, from source: RemotePaneSession) {
        prune()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes where pane.id != source.id && pane.isConnected && pane.activeProfile?.snapshotServerKey == serverKey {
                pane.applyExternalRemoteIndexState(from: source)
            }
        }
    }

    func hasSiblingActiveSubscriptionCheck(forServerKey serverKey: String, excludingSessionID: UUID) -> Bool {
        prune()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            if vm.remotePanes.contains(where: { $0.id != excludingSessionID && $0.isConnected && $0.activeProfile?.snapshotServerKey == serverKey && $0.isCheckingSubscriptions }) {
                return true
            }
        }
        return false
    }

    func broadcastRemoteMutation(serverKey: String?, path: String, originPaneID: UUID) {
        guard let serverKey else { return }
        for vm in allViewModels {
            vm.refreshPanesMatchingRemoteMutation(serverKey: serverKey, path: path, originPaneID: originPaneID)
        }
    }

    func broadcastAcknowledgedPaths(
        serverKey: String,
        acknowledgedItemsByPath: [String: [RemoteItem]],
        acknowledgedSubscriptionID: String?,
        originPaneID: UUID
    ) {
        for vm in allViewModels {
            vm.applySyncedAcknowledgement(
                serverKey: serverKey,
                acknowledgedItemsByPath: acknowledgedItemsByPath,
                acknowledgedSubscriptionID: acknowledgedSubscriptionID,
                originPaneID: originPaneID
            )
        }
    }

    var allViewModels: [WorkspaceViewModel] {
        prune()
        return entries.values.compactMap(\.vm)
    }

    func register(_ vm: WorkspaceViewModel) {
        prune()
        entries[vm.windowID] = WeakBox(vm)
    }

    func unregister(_ windowID: UUID) {
        entries.removeValue(forKey: windowID)
        prune()
    }

    func viewModel(for windowID: UUID) -> WorkspaceViewModel? {
        prune()
        return entries[windowID]?.vm
    }

    var activeWindowCount: Int {
        prune()
        return entries.count
    }

    var primaryViewModel: WorkspaceViewModel? {
        prune()
        return entries.values.compactMap(\.vm).first
    }

    func registerClientLease(serverKey: String, hostKey: String = "", client: any RemoteClient, sessionID: UUID) {
        pruneLeases()
        let objID = ObjectIdentifier(client as AnyObject)
        let resolvedHostKey = hostKey.isEmpty ? serverKey : hostKey
        var pool = clientPoolByServer[serverKey] ?? []
        if let idx = pool.firstIndex(where: { $0.id == objID }) {
            pool[idx].sessionIDs.insert(sessionID)
        } else {
            pool.append(ManagedClientLease(
                id: objID,
                serverKey: serverKey,
                hostKey: resolvedHostKey,
                client: client,
                sessionIDs: [sessionID],
                activeTransferCount: 0
            ))
        }
        clientPoolByServer[serverKey] = pool
    }

    func bestReusableClient(forServerKey serverKey: String, excludingSessionID: UUID? = nil) -> (any RemoteClient)? {
        pruneLeases()
        guard let pool = clientPoolByServer[serverKey], !pool.isEmpty else { return nil }
        let eligible = pool.filter { lease in
            if let excludingSessionID {
                return lease.sessionIDs.contains { $0 != excludingSessionID }
            }
            return !lease.sessionIDs.isEmpty
        }
        guard let best = eligible.min(by: { lhs, rhs in
            if lhs.activeTransferCount != rhs.activeTransferCount {
                return lhs.activeTransferCount < rhs.activeTransferCount
            }
            return lhs.sessionIDs.count < rhs.sessionIDs.count
        }) else {
            return nil
        }
        return best.client
    }

    func existingClient(forServerKey serverKey: String, excludingSessionID: UUID) -> (any RemoteClient)? {
        bestReusableClient(forServerKey: serverKey, excludingSessionID: excludingSessionID)
    }

    func idleBrowsingClient(forServerKey serverKey: String, preferred: any RemoteClient) -> any RemoteClient {
        pruneLeases()
        guard let pool = clientPoolByServer[serverKey], pool.count >= 2 else { return preferred }
        let prefID = ObjectIdentifier(preferred as AnyObject)
        let prefBusy = pool.first(where: { $0.id == prefID })?.activeTransferCount ?? 0
        guard prefBusy > 0 else { return preferred }
        if let idle = pool.first(where: { $0.id != prefID && $0.activeTransferCount == 0 }) {
            return idle.client
        }
        return preferred
    }

    func setClientTransferActive(serverKey: String, client: any RemoteClient, delta: Int) {
        let objID = ObjectIdentifier(client as AnyObject)
        guard var pool = clientPoolByServer[serverKey],
              let idx = pool.firstIndex(where: { $0.id == objID }) else { return }
        pool[idx].activeTransferCount = max(0, pool[idx].activeTransferCount + delta)
        clientPoolByServer[serverKey] = pool
    }

    /// Releases a session's lease on `client`.
    /// When the caller is the last holder of `client`, registers socket teardown inside `WorkspaceRegistry`
    /// and returns `false` so subsequent connects wait until the socket has cleanly closed.
    func releaseClientLease(serverKey: String, hostKey: String = "", client: any RemoteClient, sessionID: UUID) -> Bool {
        pruneLeases()
        let objID = ObjectIdentifier(client as AnyObject)
        var shouldClose = true
        var resolvedHostKey = hostKey.isEmpty ? serverKey : hostKey
        if var pool = clientPoolByServer[serverKey],
           let idx = pool.firstIndex(where: { $0.id == objID }) {
            resolvedHostKey = pool[idx].hostKey
            pool[idx].sessionIDs.remove(sessionID)
            if pool[idx].sessionIDs.isEmpty {
                pool.remove(at: idx)
                shouldClose = true
            } else {
                shouldClose = false
            }
            if pool.isEmpty {
                clientPoolByServer.removeValue(forKey: serverKey)
            } else {
                clientPoolByServer[serverKey] = pool
            }
        }

        let wasIndexOwner = (activeIndexOwnerByServer[serverKey] == sessionID)
        if wasIndexOwner {
            activeIndexOwnerByServer.removeValue(forKey: serverKey)
        }
        if activeAutoScanOwnerByServer[serverKey] == sessionID {
            activeAutoScanOwnerByServer.removeValue(forKey: serverKey)
        }

        prune()
        let remainingPanes = entries.values.compactMap(\.vm).flatMap(\.remotePanes)
            .filter { $0.id != sessionID && $0.isConnected && $0.activeProfile?.snapshotServerKey == serverKey }
        if !remainingPanes.isEmpty {
            if !remainingPanes.contains(where: { !$0.isSharedClientLease }) {
                remainingPanes[0].promoteFromSharedLease()
            } else if wasIndexOwner {
                remainingPanes[0].takeOverServerBackgroundDutiesIfNeeded()
            }
        }
        if shouldClose {
            registerBackgroundTeardown(hostKey: resolvedHostKey, workers: [client])
            return false
        }
        return false
    }

    func beginServerForegroundBusy(serverKey: String, hostKey: String = "") {
        serverForegroundBusyCounts[serverKey, default: 0] += 1
        if !hostKey.isEmpty {
            hostForegroundBusyCounts[hostKey, default: 0] += 1
        }
    }

    func endServerForegroundBusy(serverKey: String, hostKey: String = "") {
        let next = (serverForegroundBusyCounts[serverKey] ?? 0) - 1
        if next <= 0 {
            serverForegroundBusyCounts.removeValue(forKey: serverKey)
        } else {
            serverForegroundBusyCounts[serverKey] = next
        }
        if !hostKey.isEmpty {
            let hNext = (hostForegroundBusyCounts[hostKey] ?? 0) - 1
            if hNext <= 0 {
                hostForegroundBusyCounts.removeValue(forKey: hostKey)
            } else {
                hostForegroundBusyCounts[hostKey] = hNext
            }
        }
    }

    func isServerBusy(serverKey: String) -> Bool {
        (serverForegroundBusyCounts[serverKey] ?? 0) > 0
    }

    func isHostOrServerBusy(hostKey: String, serverKey: String) -> Bool {
        (serverForegroundBusyCounts[serverKey] ?? 0) > 0 || (hostForegroundBusyCounts[hostKey] ?? 0) > 0
    }

    func hasOtherConnectedPane(forServerKey serverKey: String, excludingSessionID: UUID) -> Bool {
        prune()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            if vm.remotePanes.contains(where: { $0.id != excludingSessionID && $0.isConnected && $0.activeProfile?.snapshotServerKey == serverKey }) {
                return true
            }
        }
        return false
    }

    func preemptAllGlobalSubscriptionScans(forHostKey hostKey: String) async {
        prune()
        let vms = entries.values.compactMap(\.vm)
        for vm in vms {
            await vm.preemptGlobalSubscriptionScanForInteractiveConnect(forHostKey: hostKey)
        }
    }

    func notifyForegroundActivity(
        onServerKey serverKey: String,
        hostKey: String = "",
        excludingSessionID: UUID,
        cooldownSeconds: TimeInterval = 8.0,
        yieldDedicatedWorkersForTransfer: Bool = false
    ) {
        prune()
        for (sKey, leases) in clientPoolByServer {
            for lease in leases where sKey == serverKey || (!hostKey.isEmpty && lease.hostKey == hostKey) {
                let c = lease.client
                Task { await c.signalBackgroundYield() }
            }
        }
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes where pane.id != excludingSessionID && pane.isConnected {
                guard let p = pane.activeProfile else { continue }
                let sameServer = (p.snapshotServerKey == serverKey)
                let sameHost = !hostKey.isEmpty && (vm.hostCoordinationKey(for: p) == hostKey)
                if sameServer || sameHost {
                    pane.noteExternalForegroundActivity(
                        cooldownSeconds: cooldownSeconds,
                        yieldDedicatedWorkers: yieldDedicatedWorkersForTransfer
                    )
                }
            }
        }
    }

    func allConnectedPaneCount(onHostKey hostKey: String) -> Int {
        prune()
        var count = 0
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes where pane.isConnected {
                if let p = pane.activeProfile, vm.hostCoordinationKey(for: p) == hostKey {
                    count += 1
                }
            }
        }
        return count
    }

    var localIndexBuildingSnapshot: (scanned: Int, progress: Double)? {
        if isLocalIndexBuildActive, let live = liveLocalIndexProgress {
            return live
        }
        prune()
        for box in entries.values {
            if let vm = box.vm, vm.isBuildingLocalIndex {
                return vm.liveLocalIndexBuildProgress
            }
        }
        return nil
    }

    func triggerLocalIndexRebuild(forceClear: Bool) {
        if let vm = primaryViewModel {
            if forceClear {
                vm.rebuildLocalSearchIndex()
            } else {
                vm.resumeLocalSearchIndex()
            }
        } else if forceClear {
            LocalSearchIndexStore.shared.clear(removeDiskCache: true)
            let store = LocalSearchIndexStore.shared
            let showHidden = AppSettings.shared.showHiddenLocalFiles
            let flag = CancelFlag()
            activeLocalIndexCancelFlag = flag
            isLocalIndexBuildActive = true
            let task = Task {
                await Task.detached(priority: .utility) {
                    store.buildWholeMacIndex(
                        priorityRoot: nil,
                        showHidden: showHidden,
                        resume: false,
                        isSilentRefresh: false,
                        isCancelled: { flag.isCancelled },
                        onProgress: { prog in
                            Task { @MainActor in
                                WorkspaceRegistry.shared.liveLocalIndexProgress = prog.isCompleted ? nil : (prog.scannedCount, prog.progress)
                            }
                        }
                    )
                }.value
                if WorkspaceRegistry.shared.activeLocalIndexCancelFlag === flag {
                    WorkspaceRegistry.shared.activeLocalIndexCancelFlag = nil
                    WorkspaceRegistry.shared.liveLocalIndexProgress = nil
                    WorkspaceRegistry.shared.isLocalIndexBuildActive = false
                    WorkspaceRegistry.shared.isLocalIndexSilentRefreshing = false
                    WorkspaceRegistry.shared.activeLocalIndexTask = nil
                }
            }
            activeLocalIndexTask = task
        }
    }

    func stopLocalIndexBuild() {
        activeLocalIndexCancelFlag?.cancel()
        activeLocalIndexCancelFlag = nil
        liveLocalIndexProgress = nil
        isLocalIndexBuildActive = false
        isLocalIndexSilentRefreshing = false
        prune()
        for box in entries.values {
            if let vm = box.vm {
                vm.stopLocalIndexing()
            }
        }
    }

    func clearLocalIndexCache() {
        stopLocalIndexBuild()
        prune()
        if let vm = primaryViewModel {
            vm.clearLocalSearchIndexCache()
        } else {
            LocalSearchIndexStore.shared.clear(removeDiskCache: true)
        }
    }

    private func pruneLeases() {
        prune()
        var liveSessionIDs = Set<UUID>()
        for box in entries.values {
            guard let vm = box.vm else { continue }
            for pane in vm.remotePanes {
                liveSessionIDs.insert(pane.id)
            }
        }
        for (key, var pool) in clientPoolByServer {
            pool = pool.compactMap { lease in
                var copy = lease
                copy.sessionIDs = copy.sessionIDs.intersection(liveSessionIDs)
                return copy.sessionIDs.isEmpty ? nil : copy
            }
            if pool.isEmpty {
                clientPoolByServer.removeValue(forKey: key)
            } else {
                clientPoolByServer[key] = pool
            }
        }
    }

    private func prune() {
        entries = entries.filter { $0.value.vm != nil }
    }
}
