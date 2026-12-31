import Foundation
import CryptoKit

public struct IndexedRemoteEntry: Identifiable, Codable, Hashable, Sendable {
    public let name: String
    public let rawNameBytes: Data
    public let path: String
    public let parentPath: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let symlinkTarget: String?
    public let size: Int64
    public let modifiedAt: Date?
    public let permissions: String?
    public let pinyinFull: String
    public let pinyinInitials: String
    public let pathPinyinFull: String
    public let pathPinyinInitials: String

    public var id: String {
        RemoteItem.makeDisambiguatedID(path: path, name: name, rawNameBytes: rawNameBytes)
    }

    public init(from item: RemoteItem) {
        self.init(from: item, parentPinyinFull: "", parentPinyinInitials: "")
    }

    public init(from item: RemoteItem, parentPinyinFull: String, parentPinyinInitials: String) {
        let normalizedPath = ListingParser.normalizeRemotePath(item.path)
        self.name = item.name
        self.rawNameBytes = item.rawNameBytes
        self.path = normalizedPath
        self.parentPath = ListingParser.parentRemotePath(of: normalizedPath)
        self.isDirectory = item.isDirectory
        self.isSymlink = item.isSymlink
        self.symlinkTarget = item.symlinkTarget
        self.size = item.size
        self.modifiedAt = item.modifiedAt
        self.permissions = item.permissions
        // Lazy Pinyin: computed on demand during ASCII searches instead of blocking bulk crawls on @MainActor.
        self.pinyinFull = ""
        self.pinyinInitials = ""
        self.pathPinyinFull = ""
        self.pathPinyinInitials = ""
    }

    private enum CodingKeys: String, CodingKey {
        case name, rawNameBytes, path, parentPath, isDirectory, isSymlink, symlinkTarget, size, modifiedAt, permissions
        case pinyinFull, pinyinInitials, pathPinyinFull, pathPinyinInitials
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.rawNameBytes = try c.decode(Data.self, forKey: .rawNameBytes)
        self.path = try c.decode(String.self, forKey: .path)
        self.parentPath = try c.decode(String.self, forKey: .parentPath)
        self.isDirectory = try c.decode(Bool.self, forKey: .isDirectory)
        self.isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
        self.symlinkTarget = try c.decodeIfPresent(String.self, forKey: .symlinkTarget)
        self.size = try c.decode(Int64.self, forKey: .size)
        self.modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt)
        self.permissions = try c.decodeIfPresent(String.self, forKey: .permissions)
        self.pinyinFull = try c.decodeIfPresent(String.self, forKey: .pinyinFull) ?? ""
        self.pinyinInitials = try c.decodeIfPresent(String.self, forKey: .pinyinInitials) ?? ""
        self.pathPinyinFull = try c.decodeIfPresent(String.self, forKey: .pathPinyinFull) ?? ""
        self.pathPinyinInitials = try c.decodeIfPresent(String.self, forKey: .pathPinyinInitials) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(rawNameBytes, forKey: .rawNameBytes)
        try c.encode(path, forKey: .path)
        try c.encode(parentPath, forKey: .parentPath)
        try c.encode(isDirectory, forKey: .isDirectory)
        if isSymlink { try c.encode(isSymlink, forKey: .isSymlink) }
        try c.encodeIfPresent(symlinkTarget, forKey: .symlinkTarget)
        try c.encode(size, forKey: .size)
        try c.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try c.encodeIfPresent(permissions, forKey: .permissions)
        if !pinyinFull.isEmpty { try c.encode(pinyinFull, forKey: .pinyinFull) }
        if !pinyinInitials.isEmpty { try c.encode(pinyinInitials, forKey: .pinyinInitials) }
        if !pathPinyinFull.isEmpty { try c.encode(pathPinyinFull, forKey: .pathPinyinFull) }
        if !pathPinyinInitials.isEmpty { try c.encode(pathPinyinInitials, forKey: .pathPinyinInitials) }
    }

    public func toRemoteItem(calculatedSize: Int64? = nil) -> RemoteItem {
        RemoteItem(
            name: name,
            rawNameBytes: rawNameBytes,
            path: path,
            isDirectory: isDirectory,
            isSymlink: isSymlink,
            symlinkTarget: symlinkTarget,
            size: size,
            calculatedSize: (isDirectory && !isSymlink) ? calculatedSize : nil,
            modifiedAt: modifiedAt,
            permissions: permissions
        )
    }
}

public struct RemoteIndexQueueItem: Codable, Hashable, Sendable {
    public let path: String
    public let depth: Int

    public init(path: String, depth: Int) {
        self.path = path
        self.depth = depth
    }
}

public struct RemoteIndexCheckpoint: Codable, Sendable {
    public var schemaVersion: Int?
    public var priorityRoot: String
    public var phase: Int
    public var phase1Queue: [RemoteIndexQueueItem]
    public var phase2Queue: [RemoteIndexQueueItem]
    public var visitedDirs: [String]
    public var phase2SeenDirs: [String]
    public var phase1Done: Int
    public var phase2Done: Int
    public var isCompleted: Bool

    public init(
        schemaVersion: Int? = RemoteSearchIndexStore.currentCheckpointVersion,
        priorityRoot: String,
        phase: Int,
        phase1Queue: [RemoteIndexQueueItem],
        phase2Queue: [RemoteIndexQueueItem],
        visitedDirs: [String],
        phase2SeenDirs: [String],
        phase1Done: Int,
        phase2Done: Int,
        isCompleted: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.priorityRoot = priorityRoot
        self.phase = phase
        self.phase1Queue = phase1Queue
        self.phase2Queue = phase2Queue
        self.visitedDirs = visitedDirs
        self.phase2SeenDirs = phase2SeenDirs
        self.phase1Done = phase1Done
        self.phase2Done = phase2Done
        self.isCompleted = isCompleted
    }
}

public struct RemoteIndexStats: Sendable {
    public let directoryCount: Int
    public let itemCount: Int
    public let updatedAt: Date?
    public let isCompleted: Bool
    public let hasResumableCheckpoint: Bool
    public let pendingDirectoryCount: Int

    public init(
        directoryCount: Int,
        itemCount: Int,
        updatedAt: Date?,
        isCompleted: Bool = false,
        hasResumableCheckpoint: Bool = false,
        pendingDirectoryCount: Int = 0
    ) {
        self.directoryCount = directoryCount
        self.itemCount = itemCount
        self.updatedAt = updatedAt
        self.isCompleted = isCompleted
        self.hasResumableCheckpoint = hasResumableCheckpoint
        self.pendingDirectoryCount = pendingDirectoryCount
    }
}

private struct RemoteIndexMetaSnapshot: Codable, Sendable {
    var serverKey: String
    var updatedAt: Date
    var directoryCount: Int
    var itemCount: Int
    var checkpoint: RemoteIndexCheckpoint?
}

private struct RemoteIndexSnapshot: Codable, Sendable {
    var serverKey: String
    var updatedAt: Date
    var entriesByDir: [String: [IndexedRemoteEntry]]
    var folderSizes: [String: Int64]?
    var checkpoint: RemoteIndexCheckpoint?
    var cachedItemCount: Int?
}

/// Reference-type in-memory container so mutating `entriesByDir` under `lock` keeps
/// dictionary storage uniquely referenced (`refCount == 1`) with zero Copy-on-Write copies.
private final class ServerIndexState: @unchecked Sendable {
    let serverKey: String
    var updatedAt: Date
    var entriesByDir: [String: [IndexedRemoteEntry]]
    var directFileBytesByDir: [String: Int64] = [:]
    var directFileCountByDir: [String: Int] = [:]
    var childDirsByDir: [String: [String]] = [:]
    var subtreeBytesByDir: [String: Int64] = [:]
    var subtreeFileCountByDir: [String: Int] = [:]
    var cachedFullFolderSizes: [String: Int64]?
    var checkpoint: RemoteIndexCheckpoint?
    var cachedItemCount: Int
    var mutationGeneration: UInt64 = 0

    init(
        serverKey: String,
        updatedAt: Date = Date(),
        entriesByDir: [String: [IndexedRemoteEntry]] = [:],
        folderSizes: [String: Int64]? = nil,
        checkpoint: RemoteIndexCheckpoint? = nil,
        cachedItemCount: Int = 0
    ) {
        self.serverKey = serverKey
        self.updatedAt = updatedAt
        self.entriesByDir = entriesByDir
        self.cachedFullFolderSizes = folderSizes
        self.checkpoint = checkpoint
        self.cachedItemCount = cachedItemCount
    }

    func toSnapshot(folderSizes: [String: Int64]? = nil) -> RemoteIndexSnapshot {
        RemoteIndexSnapshot(
            serverKey: serverKey,
            updatedAt: updatedAt,
            entriesByDir: entriesByDir,
            folderSizes: folderSizes ?? cachedFullFolderSizes,
            checkpoint: checkpoint,
            cachedItemCount: cachedItemCount
        )
    }

    func toMeta() -> RemoteIndexMetaSnapshot {
        RemoteIndexMetaSnapshot(
            serverKey: serverKey,
            updatedAt: updatedAt,
            directoryCount: entriesByDir.count,
            itemCount: cachedItemCount,
            checkpoint: checkpoint
        )
    }
}

/// Persists per-server remote directory trees and aggregated recursive folder sizes
/// using compact binary `YRI2` files plus decoupled lightweight `.meta.json` checkpoints
/// so UI metadata queries never decode multi-megabyte index trees on the Main Thread.
public final class RemoteSearchIndexStore: @unchecked Sendable {
    public static let shared = RemoteSearchIndexStore()
    public static let currentCheckpointVersion = 4

    private let baseDirectory: URL
    private let lock = NSLock()
    private let loadingLocksGuard = NSLock()
    private var loadingLocks: [String: NSLock] = [:]
    private let ioQueue = DispatchQueue(label: "com.yuanftp.remoteindex.io", qos: .utility)
    private let metaQueue = DispatchQueue(label: "com.yuanftp.remoteindex.meta", qos: .utility)
    private var states: [String: ServerIndexState] = [:]
    private var metaCache: [String: RemoteIndexMetaSnapshot] = [:]
    private var pendingAsyncSaves: [String: DispatchWorkItem] = [:]
    private var pendingMetaSaves: [String: DispatchWorkItem] = [:]

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.baseDirectory = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseDirectory = appSupport
                .appendingPathComponent("YuanFTP", isDirectory: true)
                .appendingPathComponent("search_index", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }

    private func loadingLock(for serverKey: String) -> NSLock {
        loadingLocksGuard.lock()
        defer { loadingLocksGuard.unlock() }
        if let existing = loadingLocks[serverKey] {
            return existing
        }
        let created = NSLock()
        loadingLocks[serverKey] = created
        return created
    }

    private func updateMetaLocked(from state: ServerIndexState) {
        metaCache[state.serverKey] = state.toMeta()
    }

    private func adjustAncestorsLocked(in state: ServerIndexState, fromDir normDir: String, deltaBytes: Int64, deltaFiles: Int) {
        guard deltaBytes != 0 || deltaFiles != 0 else { return }
        var cursor = normDir
        while true {
            let nextBytes = (state.subtreeBytesByDir[cursor] ?? 0) + deltaBytes
            let nextFiles = (state.subtreeFileCountByDir[cursor] ?? 0) + deltaFiles
            if nextFiles <= 0 && nextBytes <= 0 {
                state.subtreeBytesByDir.removeValue(forKey: cursor)
                state.subtreeFileCountByDir.removeValue(forKey: cursor)
            } else {
                state.subtreeBytesByDir[cursor] = max(0, nextBytes)
                state.subtreeFileCountByDir[cursor] = max(0, nextFiles)
            }
            if cursor == "/" { break }
            let parent = ListingParser.parentRemotePath(of: cursor)
            if parent == cursor { break }
            cursor = parent
        }
    }

    private func applyDirectoryStatsLocked(in state: ServerIndexState, dir normDir: String, newEntries: [IndexedRemoteEntry]) {
        var newBytes: Int64 = 0
        var newFiles = 0
        var newChildren: [String] = []
        for entry in newEntries {
            if entry.isDirectory {
                if !entry.isSymlink {
                    newChildren.append(entry.path)
                }
            } else {
                newFiles += 1
                newBytes += max(0, entry.size)
            }
        }
        let oldBytes = state.directFileBytesByDir[normDir] ?? 0
        let oldFiles = state.directFileCountByDir[normDir] ?? 0
        if newBytes == 0 && newFiles == 0 {
            state.directFileBytesByDir.removeValue(forKey: normDir)
            state.directFileCountByDir.removeValue(forKey: normDir)
        } else {
            state.directFileBytesByDir[normDir] = newBytes
            state.directFileCountByDir[normDir] = newFiles
        }
        if newChildren.isEmpty {
            state.childDirsByDir.removeValue(forKey: normDir)
        } else {
            state.childDirsByDir[normDir] = newChildren
        }
        adjustAncestorsLocked(in: state, fromDir: normDir, deltaBytes: newBytes - oldBytes, deltaFiles: newFiles - oldFiles)
    }

    private func removeDirectoryStatsLocked(in state: ServerIndexState, dir normDir: String) {
        let oldBytes = state.directFileBytesByDir.removeValue(forKey: normDir) ?? 0
        let oldFiles = state.directFileCountByDir.removeValue(forKey: normDir) ?? 0
        state.childDirsByDir.removeValue(forKey: normDir)
        adjustAncestorsLocked(in: state, fromDir: normDir, deltaBytes: -oldBytes, deltaFiles: -oldFiles)
    }

    private static func rebuildRollups(for state: ServerIndexState) {
        state.directFileBytesByDir.removeAll(keepingCapacity: true)
        state.directFileCountByDir.removeAll(keepingCapacity: true)
        state.childDirsByDir.removeAll(keepingCapacity: true)
        state.subtreeBytesByDir.removeAll(keepingCapacity: true)
        state.subtreeFileCountByDir.removeAll(keepingCapacity: true)

        for (rawDir, entries) in state.entriesByDir {
            let normDir = ListingParser.normalizeRemotePath(rawDir)
            var dirBytes: Int64 = 0
            var dirFiles = 0
            var children: [String] = []
            for entry in entries {
                if entry.isDirectory {
                    if !entry.isSymlink {
                        children.append(entry.path)
                    }
                } else {
                    dirFiles += 1
                    dirBytes += max(0, entry.size)
                }
            }
            if dirBytes > 0 || dirFiles > 0 {
                state.directFileBytesByDir[normDir] = dirBytes
                state.directFileCountByDir[normDir] = dirFiles
                var cursor = normDir
                while true {
                    state.subtreeBytesByDir[cursor, default: 0] += dirBytes
                    state.subtreeFileCountByDir[cursor, default: 0] += dirFiles
                    if cursor == "/" { break }
                    let parent = ListingParser.parentRemotePath(of: cursor)
                    if parent == cursor { break }
                    cursor = parent
                }
            }
            if !children.isEmpty {
                state.childDirsByDir[normDir] = children
            }
        }
    }

    private func computeVisibleFolderSizesLocked(in state: ServerIndexState, dirPaths: [String]) -> [String: Int64] {
        var result: [String: Int64] = [:]
        if let full = state.cachedFullFolderSizes {
            for raw in dirPaths {
                let norm = ListingParser.normalizeRemotePath(raw)
                if let val = full[norm] {
                    result[norm] = val
                }
            }
            return result
        }
        for raw in dirPaths {
            let norm = ListingParser.normalizeRemotePath(raw)
            let bytes = state.subtreeBytesByDir[norm] ?? 0
            let files = state.subtreeFileCountByDir[norm] ?? 0
            if files > 0 || bytes > 0 {
                result[norm] = bytes
                continue
            }
            // Only mark a zero-file folder as `0 B` when its crawled subtree is completely known (bounded check).
            guard state.entriesByDir[norm] != nil else { continue }
            var queue: [String] = [norm]
            var qIdx = 0
            var seen = Set<String>([norm])
            var completeAndEmpty = true
            let maxCheckNodes = 512
            while qIdx < queue.count {
                if seen.count > maxCheckNodes {
                    completeAndEmpty = false
                    break
                }
                let cur = queue[qIdx]
                qIdx += 1
                guard state.entriesByDir[cur] != nil else {
                    completeAndEmpty = false
                    break
                }
                if (state.directFileCountByDir[cur] ?? 0) > 0 {
                    completeAndEmpty = false
                    break
                }
                if let children = state.childDirsByDir[cur] {
                    for child in children where seen.insert(child).inserted {
                        queue.append(child)
                    }
                }
            }
            if completeAndEmpty {
                result[norm] = 0
            }
        }
        return result
    }

    @discardableResult
    public func updateDirectory(serverKey: String, dirPath: String, items: [RemoteItem], persist: Bool = true) -> Bool {
        let normalizedDir = ListingParser.normalizeRemotePath(dirPath)
        let indexed = items.map {
            IndexedRemoteEntry(from: $0, parentPinyinFull: "", parentPinyinInitials: "")
        }
        let newChildDirs = Set(indexed.filter { $0.isDirectory && !$0.isSymlink }.map(\.path))

        // Ensure any existing on-disk index is loaded without holding `self.lock`.
        _ = ensureLoaded(serverKey: serverKey)

        lock.lock()
        let state: ServerIndexState
        if let existing = states[serverKey] {
            state = existing
        } else {
            let created = ServerIndexState(
                serverKey: serverKey,
                updatedAt: Date(),
                entriesByDir: [:],
                checkpoint: metaCache[serverKey]?.checkpoint,
                cachedItemCount: 0
            )
            states[serverKey] = created
            state = created
        }

        let didChange: Bool
        if let oldEntries = state.entriesByDir[normalizedDir] {
            if oldEntries.count != indexed.count {
                didChange = true
            } else {
                didChange = zip(oldEntries, indexed).contains { lhs, rhs in
                    lhs.path != rhs.path ||
                    lhs.rawNameBytes != rhs.rawNameBytes ||
                    lhs.isDirectory != rhs.isDirectory ||
                    lhs.isSymlink != rhs.isSymlink ||
                    lhs.size != rhs.size ||
                    lhs.modifiedAt != rhs.modifiedAt
                }
            }
            state.cachedItemCount -= oldEntries.count
            // Prune orphan subtrees for any child directories removed from `normalizedDir`.
            for oldEntry in oldEntries where oldEntry.isDirectory && !oldEntry.isSymlink && !newChildDirs.contains(oldEntry.path) {
                state.cachedItemCount -= removeSubtreeLocked(in: state, pathPrefix: oldEntry.path, removeSelfFromParent: false)
            }
        } else {
            didChange = true
        }

        state.entriesByDir[normalizedDir] = indexed
        applyDirectoryStatsLocked(in: state, dir: normalizedDir, newEntries: indexed)
        state.cachedItemCount = max(0, state.cachedItemCount + indexed.count)
        state.updatedAt = Date()
        if didChange {
            state.mutationGeneration &+= 1
            state.cachedFullFolderSizes = nil
        }
        updateMetaLocked(from: state)

        if persist {
            let metaDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: nil)
            lock.unlock()
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: metaDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            var toSave = rawSnapshot
            toSave.folderSizes = computed
            ioQueue.sync {
                self.saveToDisk(toSave)
            }
        } else {
            lock.unlock()
        }
        return didChange
    }

    public func cachedItemsIfLoaded(serverKey: String, dirPath: String) -> [RemoteItem]? {
        let norm = ListingParser.normalizeRemotePath(dirPath)
        lock.lock()
        defer { lock.unlock() }
        guard let entries = states[serverKey]?.entriesByDir[norm] else { return nil }
        return entries.map { $0.toRemoteItem() }
    }

    public func preloadAsync(serverKey: String) async {
        if isLoadedInMemory(serverKey: serverKey) { return }
        await Task.detached(priority: .utility) { [weak self] in
            _ = self?.ensureLoaded(serverKey: serverKey)
        }.value
    }

    public func cachedItems(serverKey: String, dirPath: String) -> [RemoteItem]? {
        let norm = ListingParser.normalizeRemotePath(dirPath)
        _ = ensureLoaded(serverKey: serverKey)
        lock.lock()
        defer { lock.unlock() }
        guard let entries = states[serverKey]?.entriesByDir[norm] else { return nil }
        return entries.map { $0.toRemoteItem() }
    }

    public func upsertItem(serverKey: String, item: RemoteItem, persist: Bool = false) {
        let normPath = ListingParser.normalizeRemotePath(item.path)
        let parentDir = ListingParser.parentRemotePath(of: normPath)
        let parentPinyin = FuzzyMatcher.pinyinKeys(for: parentDir)
        let newEntry = IndexedRemoteEntry(from: item, parentPinyinFull: parentPinyin.full, parentPinyinInitials: parentPinyin.initials)

        _ = ensureLoaded(serverKey: serverKey)

        lock.lock()
        let state: ServerIndexState
        if let existing = states[serverKey] {
            state = existing
        } else {
            let created = ServerIndexState(
                serverKey: serverKey,
                updatedAt: Date(),
                entriesByDir: [:],
                checkpoint: metaCache[serverKey]?.checkpoint,
                cachedItemCount: 0
            )
            states[serverKey] = created
            state = created
        }
        var list = state.entriesByDir[parentDir] ?? []
        let samePathCount = list.filter { $0.path == normPath }.count
        let matchIndex: Int?
        if let exactIdx = list.firstIndex(where: { $0.id == newEntry.id }) {
            matchIndex = exactIdx
        } else if samePathCount <= 1 {
            let newUTF8 = Data(item.name.utf8)
            matchIndex = list.firstIndex(where: {
                $0.path == normPath && ($0.rawNameBytes == newEntry.rawNameBytes || newEntry.rawNameBytes == newUTF8)
            })
        } else {
            matchIndex = nil
        }
        if let idx = matchIndex {
            list[idx] = newEntry
        } else {
            list.append(newEntry)
            state.cachedItemCount += 1
        }
        state.entriesByDir[parentDir] = list
        applyDirectoryStatsLocked(in: state, dir: parentDir, newEntries: list)
        if item.isDirectory && !item.isSymlink && state.entriesByDir[normPath] == nil {
            state.entriesByDir[normPath] = []
        }
        state.cachedItemCount = max(0, state.cachedItemCount)
        state.mutationGeneration &+= 1
        state.cachedFullFolderSizes = nil
        state.updatedAt = Date()
        updateMetaLocked(from: state)

        if persist {
            let metaDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: nil)
            lock.unlock()
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: metaDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            var disk = rawSnapshot
            disk.folderSizes = computed
            ioQueue.sync {
                self.saveToDisk(disk)
            }
        } else {
            lock.unlock()
        }
    }

    public func renameEntry(
        serverKey: String,
        oldItem: RemoteItem,
        newPath: String,
        newName: String,
        newRawNameBytes: Data? = nil,
        persist: Bool = false
    ) {
        let normOld = ListingParser.normalizeRemotePath(oldItem.path)
        let normNew = ListingParser.normalizeRemotePath(newPath)
        let parentDir = ListingParser.parentRemotePath(of: normOld)
        let newParentDir = ListingParser.parentRemotePath(of: normNew)
        let renamedItem = RemoteItem(
            name: newName,
            rawNameBytes: newRawNameBytes ?? Data(newName.utf8),
            path: normNew,
            isDirectory: oldItem.isDirectory,
            isSymlink: oldItem.isSymlink,
            symlinkTarget: oldItem.symlinkTarget,
            size: oldItem.size,
            modifiedAt: oldItem.modifiedAt,
            permissions: oldItem.permissions
        )
        let newParentPy = FuzzyMatcher.pinyinKeys(for: newParentDir)
        let newEntry = IndexedRemoteEntry(from: renamedItem, parentPinyinFull: newParentPy.full, parentPinyinInitials: newParentPy.initials)

        guard ensureLoaded(serverKey: serverKey) != nil else { return }

        lock.lock()
        guard let state = states[serverKey] else {
            lock.unlock()
            return
        }
        if var oldList = state.entriesByDir[parentDir] {
            let oldEntryID = oldItem.id
            if let exactIdx = oldList.firstIndex(where: { $0.id == oldEntryID }) {
                oldList.remove(at: exactIdx)
                state.cachedItemCount -= 1
            } else if let fallbackIdx = oldList.firstIndex(where: { $0.path == normOld }) {
                oldList.remove(at: fallbackIdx)
                state.cachedItemCount -= 1
            }
            state.entriesByDir[parentDir] = oldList
            applyDirectoryStatsLocked(in: state, dir: parentDir, newEntries: oldList)
        }
        var targetList = state.entriesByDir[newParentDir] ?? []
        let overwritten = targetList.filter { $0.path == normNew }
        for ov in overwritten where ov.isDirectory && !ov.isSymlink {
            state.cachedItemCount -= removeSubtreeLocked(in: state, pathPrefix: ov.path, removeSelfFromParent: false)
        }
        targetList.removeAll { $0.path == normNew }
        state.cachedItemCount -= overwritten.count
        targetList.append(newEntry)
        state.cachedItemCount += 1
        state.entriesByDir[newParentDir] = targetList
        applyDirectoryStatsLocked(in: state, dir: newParentDir, newEntries: targetList)

        if oldItem.isDirectory && !oldItem.isSymlink {
            let oldPrefix = normOld + "/"
            var moved: [String: [IndexedRemoteEntry]] = [:]
            var keysToRemove: [String] = []
            for (dirKey, dirEntries) in state.entriesByDir {
                if dirKey == normOld || dirKey.hasPrefix(oldPrefix) {
                    keysToRemove.append(dirKey)
                    let rewrittenKey = normNew + String(dirKey.dropFirst(normOld.count))
                    let rewrittenPy = FuzzyMatcher.pinyinKeys(for: rewrittenKey)
                    let rewrittenEntries = dirEntries.map { e -> IndexedRemoteEntry in
                        let updatedPath = normNew + String(e.path.dropFirst(normOld.count))
                        let item = RemoteItem(
                            name: e.name,
                            rawNameBytes: e.rawNameBytes,
                            path: updatedPath,
                            isDirectory: e.isDirectory,
                            isSymlink: e.isSymlink,
                            symlinkTarget: e.symlinkTarget,
                            size: e.size,
                            modifiedAt: e.modifiedAt,
                            permissions: e.permissions
                        )
                        return IndexedRemoteEntry(from: item, parentPinyinFull: rewrittenPy.full, parentPinyinInitials: rewrittenPy.initials)
                    }
                    moved[rewrittenKey] = rewrittenEntries
                }
            }
            for k in keysToRemove {
                state.entriesByDir.removeValue(forKey: k)
            }
            for (k, v) in moved {
                state.entriesByDir[k] = v
            }
            Self.rebuildRollups(for: state)
        }
        state.cachedItemCount = max(0, state.cachedItemCount)
        state.mutationGeneration &+= 1
        state.cachedFullFolderSizes = nil
        state.updatedAt = Date()
        updateMetaLocked(from: state)

        if persist {
            let metaDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: nil)
            lock.unlock()
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: metaDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            var disk = rawSnapshot
            disk.folderSizes = computed
            ioQueue.sync {
                self.saveToDisk(disk)
            }
        } else {
            lock.unlock()
        }
    }

    public func removeEntry(serverKey: String, item: RemoteItem, persist: Bool = true) {
        if item.isDirectory && !item.isSymlink {
            removeSubtree(serverKey: serverKey, pathPrefix: item.path, persist: persist)
            return
        }
        let normPath = ListingParser.normalizeRemotePath(item.path)
        let parentDir = ListingParser.parentRemotePath(of: normPath)
        let targetID = item.id
        guard ensureLoaded(serverKey: serverKey) != nil else { return }
        lock.lock()
        guard let state = states[serverKey] else {
            lock.unlock()
            return
        }
        var removedCount = 0
        if var list = state.entriesByDir[parentDir] {
            if let exactIdx = list.firstIndex(where: { $0.id == targetID }) {
                list.remove(at: exactIdx)
                removedCount = 1
            } else if let fallbackIdx = list.firstIndex(where: { $0.path == normPath }) {
                list.remove(at: fallbackIdx)
                removedCount = 1
            }
            state.entriesByDir[parentDir] = list
            applyDirectoryStatsLocked(in: state, dir: parentDir, newEntries: list)
        }
        if removedCount > 0 {
            state.cachedItemCount = max(0, state.cachedItemCount - removedCount)
            state.mutationGeneration &+= 1
            state.cachedFullFolderSizes = nil
        }
        state.updatedAt = Date()
        updateMetaLocked(from: state)

        if persist {
            let metaDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: nil)
            lock.unlock()
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: metaDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            var toSave = rawSnapshot
            toSave.folderSizes = computed
            ioQueue.sync {
                self.saveToDisk(toSave)
            }
        } else {
            lock.unlock()
        }
    }

    public func removeSubtree(serverKey: String, pathPrefix: String, persist: Bool = true) {
        let normPrefix = ListingParser.normalizeRemotePath(pathPrefix)
        guard ensureLoaded(serverKey: serverKey) != nil else { return }
        lock.lock()
        guard let state = states[serverKey] else {
            lock.unlock()
            return
        }
        let removed = removeSubtreeLocked(in: state, pathPrefix: normPrefix, removeSelfFromParent: true)
        state.cachedItemCount = max(0, state.cachedItemCount - removed)
        state.mutationGeneration &+= 1
        state.cachedFullFolderSizes = nil
        state.updatedAt = Date()
        updateMetaLocked(from: state)

        if persist {
            let metaDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: nil)
            lock.unlock()
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: metaDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            var toSave = rawSnapshot
            toSave.folderSizes = computed
            ioQueue.sync {
                self.saveToDisk(toSave)
            }
        } else {
            lock.unlock()
        }
    }

    public func isLoadedInMemory(serverKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states[serverKey] != nil
    }

    /// Returns cached folder sizes strictly from memory without triggering disk load or recursive recomputation.
    public func peekCachedFolderSizes(for serverKey: String) -> [String: Int64]? {
        lock.lock()
        defer { lock.unlock() }
        return states[serverKey]?.cachedFullFolderSizes
    }

    /// O(|dirPaths|) in-memory lookup using incremental subtree rollups (returns nil if not loaded yet).
    public func peekVisibleFolderSizes(serverKey: String, dirPaths: [String]) -> [String: Int64]? {
        lock.lock()
        defer { lock.unlock() }
        guard let state = states[serverKey] else { return nil }
        return computeVisibleFolderSizesLocked(in: state, dirPaths: dirPaths)
    }

    /// Fast O(|dirPaths|) lookup of folder sizes for only the visible directory items without recomputing the whole tree.
    public func visibleFolderSizes(serverKey: String, dirPaths: [String]) -> [String: Int64] {
        guard ensureLoaded(serverKey: serverKey) != nil else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        guard let state = states[serverKey] else { return [:] }
        return computeVisibleFolderSizesLocked(in: state, dirPaths: dirPaths)
    }

    public func visibleFolderSizesAsync(serverKey: String, dirPaths: [String]) async -> [String: Int64] {
        await Task.detached(priority: .utility) { [weak self] in
            self?.visibleFolderSizes(serverKey: serverKey, dirPaths: dirPaths) ?? [:]
        }.value
    }

    public func folderSizes(for serverKey: String) -> [String: Int64] {
        guard ensureLoaded(serverKey: serverKey) != nil else { return [:] }
        lock.lock()
        guard let state = states[serverKey] else {
            lock.unlock()
            return [:]
        }
        if let cached = state.cachedFullFolderSizes {
            lock.unlock()
            return cached
        }
        let crawledDirs = Set(state.entriesByDir.keys)
        let directBytes = state.directFileBytesByDir
        let directFiles = state.directFileCountByDir
        let childDirs = state.childDirsByDir
        let subtreeBytes = state.subtreeBytesByDir
        let subtreeFiles = state.subtreeFileCountByDir
        let snapGen = state.mutationGeneration
        lock.unlock()

        let computed = Self.computeFolderSizesFromMetadata(
            crawledDirs: crawledDirs,
            directBytes: directBytes,
            directFiles: directFiles,
            childDirs: childDirs,
            subtreeBytes: subtreeBytes,
            subtreeFiles: subtreeFiles
        )
        lock.lock()
        if let latest = states[serverKey], latest.cachedFullFolderSizes == nil, latest.mutationGeneration == snapGen {
            latest.cachedFullFolderSizes = computed
        }
        lock.unlock()
        return computed
    }

    public func folderSize(serverKey: String, path: String) -> Int64? {
        let norm = ListingParser.normalizeRemotePath(path)
        return visibleFolderSizes(serverKey: serverKey, dirPaths: [norm])[norm]
    }

    public func folderSizesAsync(for serverKey: String) async -> [String: Int64] {
        await Task.detached(priority: .utility) { [weak self] in
            self?.folderSizes(for: serverKey) ?? [:]
        }.value
    }

    public func flush(serverKey: String) {
        lock.lock()
        pendingAsyncSaves.removeValue(forKey: serverKey)?.cancel()
        guard let state = states[serverKey] else {
            lock.unlock()
            return
        }
        let cachedSizes = state.cachedFullFolderSizes
        let crawledDirs = Set(state.entriesByDir.keys)
        let directBytes = state.directFileBytesByDir
        let directFiles = state.directFileCountByDir
        let childDirs = state.childDirsByDir
        let subtreeBytes = state.subtreeBytesByDir
        let subtreeFiles = state.subtreeFileCountByDir
        let snapGen = state.mutationGeneration
        let rawSnapshot = state.toSnapshot(folderSizes: cachedSizes)
        lock.unlock()

        let sizesToSave: [String: Int64]
        if let cachedSizes {
            sizesToSave = cachedSizes
        } else {
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: crawledDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            sizesToSave = computed
        }
        var toSave = rawSnapshot
        toSave.folderSizes = sizesToSave
        ioQueue.sync {
            self.saveToDisk(toSave)
        }
    }

    /// Debounced background disk write with NO self-rescheduling loop during active crawls.
    public func flushAsync(serverKey: String, debounceSeconds: TimeInterval = 8.0) {
        lock.lock()
        guard states[serverKey] != nil else {
            lock.unlock()
            return
        }
        pendingAsyncSaves.removeValue(forKey: serverKey)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingAsyncSaves.removeValue(forKey: serverKey)
            guard let state = self.states[serverKey] else {
                self.lock.unlock()
                return
            }
            let cachedSizes = state.cachedFullFolderSizes
            let crawledDirs = Set(state.entriesByDir.keys)
            let directBytes = state.directFileBytesByDir
            let directFiles = state.directFileCountByDir
            let childDirs = state.childDirsByDir
            let subtreeBytes = state.subtreeBytesByDir
            let subtreeFiles = state.subtreeFileCountByDir
            let snapGen = state.mutationGeneration
            let rawSnapshot = state.toSnapshot(folderSizes: cachedSizes)
            self.lock.unlock()

            let finalSizes: [String: Int64]
            if let cachedSizes {
                finalSizes = cachedSizes
            } else {
                let computed = Self.computeFolderSizesFromMetadata(
                    crawledDirs: crawledDirs,
                    directBytes: directBytes,
                    directFiles: directFiles,
                    childDirs: childDirs,
                    subtreeBytes: subtreeBytes,
                    subtreeFiles: subtreeFiles
                )
                self.lock.lock()
                if let latest = self.states[serverKey], latest.mutationGeneration == snapGen {
                    latest.cachedFullFolderSizes = computed
                }
                self.lock.unlock()
                finalSizes = computed
            }
            var toSave = rawSnapshot
            toSave.folderSizes = finalSizes
            self.saveToDisk(toSave)
        }
        pendingAsyncSaves[serverKey] = work
        lock.unlock()
        ioQueue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    public func flushAllPendingSaves() {
        lock.lock()
        let pendingKeys = Array(pendingAsyncSaves.keys)
        for work in pendingAsyncSaves.values {
            work.cancel()
        }
        pendingAsyncSaves.removeAll()
        let pendingMetaKeys = Array(pendingMetaSaves.keys)
        for work in pendingMetaSaves.values {
            work.cancel()
        }
        pendingMetaSaves.removeAll()
        lock.unlock()
        for key in pendingKeys {
            flush(serverKey: key)
        }
        for key in pendingMetaKeys where !pendingKeys.contains(key) {
            lock.lock()
            let meta = metaCache[key]
            lock.unlock()
            if let meta {
                metaQueue.sync {
                    self.saveMetaToDisk(meta)
                }
            }
        }
    }

    public func statsAsync(for serverKey: String) async -> RemoteIndexStats {
        await Task.detached(priority: .utility) { [weak self] in
            self?.stats(for: serverKey) ?? RemoteIndexStats(directoryCount: 0, itemCount: 0, updatedAt: nil)
        }.value
    }

    public func loadCheckpoint(for serverKey: String) -> RemoteIndexCheckpoint? {
        guard var cp = loadMetaFast(serverKey: serverKey)?.checkpoint else { return nil }
        if (cp.schemaVersion ?? 1) < Self.currentCheckpointVersion && cp.isCompleted {
            cp.isCompleted = false
        }
        return cp
    }

    public func saveCheckpoint(_ checkpoint: RemoteIndexCheckpoint?, for serverKey: String, persist: Bool = true) {
        lock.lock()
        let now = Date()
        var meta: RemoteIndexMetaSnapshot
        if let inMem = states[serverKey] {
            inMem.checkpoint = checkpoint
            inMem.updatedAt = now
            meta = inMem.toMeta()
        } else if var existingMeta = metaCache[serverKey] {
            existingMeta.checkpoint = checkpoint
            existingMeta.updatedAt = now
            meta = existingMeta
        } else {
            meta = RemoteIndexMetaSnapshot(
                serverKey: serverKey,
                updatedAt: now,
                directoryCount: 0,
                itemCount: 0,
                checkpoint: checkpoint
            )
        }
        metaCache[serverKey] = meta
        lock.unlock()
        if persist {
            metaQueue.sync {
                self.saveMetaToDisk(meta)
            }
        }
    }

    public func saveCheckpointAsync(_ checkpoint: RemoteIndexCheckpoint?, for serverKey: String, debounceSeconds: TimeInterval = 1.5) {
        saveCheckpoint(checkpoint, for: serverKey, persist: false)
        lock.lock()
        pendingMetaSaves.removeValue(forKey: serverKey)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingMetaSaves.removeValue(forKey: serverKey)
            let meta = self.metaCache[serverKey]
            self.lock.unlock()
            if let meta {
                self.saveMetaToDisk(meta)
            }
        }
        pendingMetaSaves[serverKey] = work
        lock.unlock()
        metaQueue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    public func stats(for serverKey: String) -> RemoteIndexStats {
        guard let meta = loadMetaFast(serverKey: serverKey) else {
            return RemoteIndexStats(directoryCount: 0, itemCount: 0, updatedAt: nil)
        }
        let cp = meta.checkpoint
        let pending = (cp?.phase1Queue.count ?? 0) + (cp?.phase2Queue.count ?? 0)
        let upgradedLegacyCompleted = (cp != nil)
            && ((cp?.schemaVersion ?? 1) < Self.currentCheckpointVersion)
            && (cp?.isCompleted == true)
        let completed = upgradedLegacyCompleted ? false : (cp?.isCompleted ?? false)
        let resumable = (cp != nil) && !completed
        return RemoteIndexStats(
            directoryCount: meta.directoryCount,
            itemCount: meta.itemCount,
            updatedAt: meta.updatedAt,
            isCompleted: completed,
            hasResumableCheckpoint: resumable,
            pendingDirectoryCount: pending
        )
    }

    public func search(
        serverKey: String,
        query: String,
        preferredScopePrefix: String? = nil,
        scopePrefix: String? = nil,
        limit: Int = 250
    ) -> [IndexedRemoteEntry] {
        searchInternal(
            serverKey: serverKey,
            query: query,
            preferredScopePrefix: preferredScopePrefix,
            scopePrefix: scopePrefix,
            limit: limit
        ).entries
    }

    public func searchItems(
        serverKey: String,
        query: String,
        preferredScopePrefix: String? = nil,
        scopePrefix: String? = nil,
        limit: Int = 250
    ) -> [RemoteItem] {
        let result = searchInternal(
            serverKey: serverKey,
            query: query,
            preferredScopePrefix: preferredScopePrefix,
            scopePrefix: scopePrefix,
            limit: limit
        )
        return result.entries.map { entry in
            entry.toRemoteItem(calculatedSize: result.folderSizes[entry.path])
        }
    }

    private func searchInternal(
        serverKey: String,
        query: String,
        preferredScopePrefix: String?,
        scopePrefix: String?,
        limit: Int
    ) -> (entries: [IndexedRemoteEntry], folderSizes: [String: Int64]) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prepared = FuzzyMatcher.prepare(trimmed) else { return ([], [:]) }

        guard ensureLoaded(serverKey: serverKey) != nil else { return ([], [:]) }

        lock.lock()
        guard let state = states[serverKey] else {
            lock.unlock()
            return ([], [:])
        }
        let cachedSizes = state.cachedFullFolderSizes
        let entriesSnapshot = state.entriesByDir
        let crawledDirs = Set(entriesSnapshot.keys)
        let directBytes = state.directFileBytesByDir
        let directFiles = state.directFileCountByDir
        let childDirs = state.childDirsByDir
        let subtreeBytes = state.subtreeBytesByDir
        let subtreeFiles = state.subtreeFileCountByDir
        let snapGen = state.mutationGeneration
        lock.unlock()

        let sizes: [String: Int64]
        if let cachedSizes {
            sizes = cachedSizes
        } else {
            let computed = Self.computeFolderSizesFromMetadata(
                crawledDirs: crawledDirs,
                directBytes: directBytes,
                directFiles: directFiles,
                childDirs: childDirs,
                subtreeBytes: subtreeBytes,
                subtreeFiles: subtreeFiles
            )
            lock.lock()
            if let latest = states[serverKey], latest.cachedFullFolderSizes == nil, latest.mutationGeneration == snapGen {
                latest.cachedFullFolderSizes = computed
            }
            lock.unlock()
            sizes = computed
        }

        let normalizedScope: String?
        if let scopePrefix {
            let norm = ListingParser.normalizeRemotePath(scopePrefix)
            normalizedScope = (norm == "/") ? nil : norm
        } else {
            normalizedScope = nil
        }

        let normalizedPreferred: String?
        if let preferredScopePrefix {
            let norm = ListingParser.normalizeRemotePath(preferredScopePrefix)
            normalizedPreferred = (norm == "/") ? nil : norm
        } else {
            normalizedPreferred = nil
        }

        var seenIDs = Set<String>()
        var scored: [(entry: IndexedRemoteEntry, inPreferredScope: Bool, score: Int)] = []
        let queryLower = trimmed.lowercased()
        let queryHasASCIIAlnum = queryLower.utf8.contains { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) }
        let tokenBytes = queryLower.split(whereSeparator: { $0.isWhitespace }).map { Array($0.utf8) }
        var parentPyCache: [String: (full: String, initials: String)] = [:]

        for entries in entriesSnapshot.values {
            for entry in entries {
                if let scope = normalizedScope {
                    let prefix = scope + "/"
                    if entry.path != scope && !entry.path.hasPrefix(prefix) {
                        continue
                    }
                }
                guard seenIDs.insert(entry.id).inserted else { continue }

                // Fast UTF-8 ASCII-folded substring check first; compute Pinyin lazily only when needed.
                let directHit = tokenBytes.allSatisfy {
                    Self.utf8ASCIIFoldedContains(haystack: entry.name, needleLowerBytes: $0) ||
                    Self.utf8ASCIIFoldedContains(haystack: entry.parentPath, needleLowerBytes: $0)
                }
                let pyFull: String
                let pyInit: String
                let pathPyFull: String
                let pathPyInit: String
                if directHit || !queryHasASCIIAlnum {
                    pyFull = entry.pinyinFull
                    pyInit = entry.pinyinInitials
                    pathPyFull = entry.pathPinyinFull
                    pathPyInit = entry.pathPinyinInitials
                } else {
                    if !entry.pinyinFull.isEmpty {
                        pyFull = entry.pinyinFull
                        pyInit = entry.pinyinInitials
                    } else if entry.name.utf8.contains(where: { $0 >= 0x80 }) {
                        let k = FuzzyMatcher.pinyinKeys(for: entry.name)
                        pyFull = k.full
                        pyInit = k.initials
                    } else {
                        pyFull = ""
                        pyInit = ""
                    }
                    if !entry.pathPinyinFull.isEmpty {
                        pathPyFull = entry.pathPinyinFull
                        pathPyInit = entry.pathPinyinInitials
                    } else if entry.parentPath.utf8.contains(where: { $0 >= 0x80 }) {
                        let pk: (full: String, initials: String)
                        if let cached = parentPyCache[entry.parentPath] {
                            pk = cached
                        } else {
                            let c = FuzzyMatcher.pinyinKeys(for: entry.parentPath)
                            parentPyCache[entry.parentPath] = c
                            pk = c
                        }
                        pathPyFull = pk.full + pyFull
                        pathPyInit = pk.initials + pyInit
                    } else {
                        pathPyFull = pyFull
                        pathPyInit = pyInit
                    }
                }

                if let s = FuzzyMatcher.score(
                    prepared: prepared,
                    name: entry.name,
                    path: entry.path,
                    pinyinFull: pyFull,
                    pinyinInitials: pyInit,
                    pathPinyinFull: pathPyFull,
                    pathPinyinInitials: pathPyInit
                ) {
                    let inPreferred: Bool
                    if let pref = normalizedPreferred {
                        inPreferred = (entry.path == pref || entry.path.hasPrefix(pref + "/"))
                    } else {
                        inPreferred = true
                    }
                    scored.append((entry, inPreferred, s))
                }
            }
        }

        scored.sort { lhs, rhs in
            if lhs.inPreferredScope != rhs.inPreferredScope { return lhs.inPreferredScope }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending
        }
        return (Array(scored.prefix(max(1, limit)).map(\.entry)), sizes)
    }

    private func saveMetaToDisk(_ meta: RemoteIndexMetaSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(meta) else { return }
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? data.write(to: metaFileURL(for: meta.serverKey), options: .atomic)
    }

    private func saveToDisk(_ snapshot: RemoteIndexSnapshot) {
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let yriData = Self.encodeYRI2(snapshot)
        let yriURL = yri2FileURL(for: snapshot.serverKey)
        do {
            try yriData.write(to: yriURL, options: .atomic)
            let meta = RemoteIndexMetaSnapshot(
                serverKey: snapshot.serverKey,
                updatedAt: snapshot.updatedAt,
                directoryCount: snapshot.entriesByDir.count,
                itemCount: snapshot.cachedItemCount ?? snapshot.entriesByDir.values.reduce(0) { $0 + $1.count },
                checkpoint: snapshot.checkpoint
            )
            saveMetaToDisk(meta)
            // Remove superseded legacy JSON only after compact YRI2 + meta are persisted safely.
            let legacyURL = fileURL(for: snapshot.serverKey)
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                try? FileManager.default.removeItem(at: legacyURL)
            }
        } catch {
            // Do not delete legacy file on write failure.
        }
    }

    public func clear(serverKey: String) {
        lock.lock()
        pendingAsyncSaves.removeValue(forKey: serverKey)?.cancel()
        pendingMetaSaves.removeValue(forKey: serverKey)?.cancel()
        states.removeValue(forKey: serverKey)
        metaCache.removeValue(forKey: serverKey)
        let jsonURL = fileURL(for: serverKey)
        let yriURL = yri2FileURL(for: serverKey)
        let mURL = metaFileURL(for: serverKey)
        lock.unlock()
        ioQueue.sync {
            try? FileManager.default.removeItem(at: jsonURL)
            try? FileManager.default.removeItem(at: yriURL)
        }
        metaQueue.sync {
            try? FileManager.default.removeItem(at: mURL)
        }
    }

    // MARK: - Folder Size Aggregation & Pruning

    @discardableResult
    private func removeSubtreeLocked(in state: ServerIndexState, pathPrefix: String, removeSelfFromParent: Bool) -> Int {
        if pathPrefix == "/" {
            let removed = state.entriesByDir.values.reduce(0) { $0 + $1.count }
            state.entriesByDir.removeAll()
            state.directFileBytesByDir.removeAll()
            state.directFileCountByDir.removeAll()
            state.childDirsByDir.removeAll()
            state.subtreeBytesByDir.removeAll()
            state.subtreeFileCountByDir.removeAll()
            return removed
        }
        let childPrefix = pathPrefix + "/"
        var removed = 0
        var keysToRemove: [String] = []
        for key in state.entriesByDir.keys {
            if key == pathPrefix || key.hasPrefix(childPrefix) {
                keysToRemove.append(key)
            }
        }
        for key in keysToRemove {
            removed += state.entriesByDir[key]?.count ?? 0
            state.entriesByDir.removeValue(forKey: key)
            removeDirectoryStatsLocked(in: state, dir: key)
        }
        if removeSelfFromParent {
            let parentDir = ListingParser.parentRemotePath(of: pathPrefix)
            if var list = state.entriesByDir[parentDir] {
                let before = list.count
                list.removeAll { $0.path == pathPrefix && $0.isDirectory }
                let delta = before - list.count
                if delta > 0 {
                    state.entriesByDir[parentDir] = list
                    applyDirectoryStatsLocked(in: state, dir: parentDir, newEntries: list)
                    removed += delta
                }
            }
        }
        return removed
    }

    private static func utf8ASCIIFoldedContains(haystack: String, needleLowerBytes: [UInt8]) -> Bool {
        let nCount = needleLowerBytes.count
        if nCount == 0 { return true }
        var hay = haystack
        return hay.withUTF8 { hBuf in
            let hCount = hBuf.count
            if nCount > hCount { return false }
            let firstNeedle = needleLowerBytes[0]
            let limit = hCount - nCount
            var i = 0
            while i <= limit {
                var hb = hBuf[i]
                if hb >= 0x41 && hb <= 0x5A { hb &+= 0x20 }
                if hb == firstNeedle {
                    var matched = true
                    var j = 1
                    while j < nCount {
                        var b = hBuf[i &+ j]
                        if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                        if b != needleLowerBytes[j] {
                            matched = false
                            break
                        }
                        j &+= 1
                    }
                    if matched { return true }
                }
                i &+= 1
            }
            return false
        }
    }

    private static func computeFolderSizesFromMetadata(
        crawledDirs: Set<String>,
        directBytes: [String: Int64],
        directFiles: [String: Int],
        childDirs: [String: [String]],
        subtreeBytes: [String: Int64],
        subtreeFiles: [String: Int]
    ) -> [String: Int64] {
        var totals: [String: Int64] = subtreeBytes
        for (dir, files) in subtreeFiles where files > 0 && totals[dir] == nil {
            totals[dir] = 0
        }

        // Bottom-up pass using only lightweight metadata (never touching IndexedRemoteEntry arrays)
        // so genuinely empty crawled directory subtrees resolve to 0 B while un-crawled children stay nil ("--").
        let sortedDirs: [(dir: String, depth: Int)] = crawledDirs
            .map { d in
                let depth = (d == "/") ? 0 : d.utf8.reduce(0) { $1 == 0x2F ? $0 + 1 : $0 }
                return (d, depth)
            }
            .sorted { $0.depth > $1.depth }

        var completeDirs = Set<String>()
        completeDirs.reserveCapacity(sortedDirs.count)
        for item in sortedDirs {
            let dir = item.dir
            let children = childDirs[dir]
            let allChildrenComplete: Bool
            if let children, !children.isEmpty {
                allChildrenComplete = children.allSatisfy { completeDirs.contains($0) }
            } else {
                allChildrenComplete = true
            }
            if allChildrenComplete {
                completeDirs.insert(dir)
                if (subtreeFiles[dir] ?? 0) == 0 && totals[dir] == nil {
                    totals[dir] = directBytes[dir] ?? 0
                    if (directFiles[dir] ?? 0) == 0 {
                        totals[dir] = 0
                    }
                }
            }
        }
        return totals
    }

    // MARK: - Persistence & Compact Binary YRI2 Format

    private func fileHashPrefix(for serverKey: String) -> String {
        let digest = SHA256.hash(data: Data(serverKey.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(24))
    }

    private func fileURL(for serverKey: String) -> URL {
        baseDirectory.appendingPathComponent("\(fileHashPrefix(for: serverKey)).json")
    }

    private func yri2FileURL(for serverKey: String) -> URL {
        baseDirectory.appendingPathComponent("\(fileHashPrefix(for: serverKey)).yri2")
    }

    private func metaFileURL(for serverKey: String) -> URL {
        baseDirectory.appendingPathComponent("\(fileHashPrefix(for: serverKey)).meta.json")
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func encodeYRI2(_ snapshot: RemoteIndexSnapshot) -> Data {
        var data = Data()
        let estimatedBytes = max(256, (snapshot.cachedItemCount ?? 100) * 56 + snapshot.entriesByDir.count * 48)
        data.reserveCapacity(estimatedBytes)

        // Header: "YRI2" + version(1) + updatedAt(Double bits) + dirCount + cachedItemCount
        data.append(contentsOf: [0x59, 0x52, 0x49, 0x32])
        appendLE(UInt32(1), to: &data)
        appendLE(snapshot.updatedAt.timeIntervalSince1970.bitPattern, to: &data)
        appendLE(UInt32(snapshot.entriesByDir.count), to: &data)
        let totalItems = snapshot.cachedItemCount ?? snapshot.entriesByDir.values.reduce(0) { $0 + $1.count }
        appendLE(UInt32(max(0, totalItems)), to: &data)

        for (dirPath, entries) in snapshot.entriesByDir {
            let dirBytes = Array(dirPath.utf8)
            appendLE(UInt32(dirBytes.count), to: &data)
            data.append(contentsOf: dirBytes)
            appendLE(UInt32(entries.count), to: &data)

            for e in entries {
                let nameBytes = Array(e.name.utf8)
                let hasDistinctRaw = !e.rawNameBytes.isEmpty && (e.rawNameBytes.count != nameBytes.count || !e.rawNameBytes.elementsEqual(nameBytes))
                let hasPerm = (e.permissions?.isEmpty == false)
                let hasSym = (e.symlinkTarget?.isEmpty == false)

                var flags: UInt8 = 0
                if e.isDirectory { flags |= 0x01 }
                if e.isSymlink { flags |= 0x02 }
                if hasDistinctRaw { flags |= 0x04 }
                if e.modifiedAt != nil { flags |= 0x08 }
                if hasPerm { flags |= 0x10 }
                if hasSym { flags |= 0x20 }

                data.append(flags)
                appendLE(e.size, to: &data)
                if let m = e.modifiedAt {
                    appendLE(m.timeIntervalSince1970.bitPattern, to: &data)
                }
                let nLen = min(nameBytes.count, Int(UInt16.max))
                appendLE(UInt16(nLen), to: &data)
                data.append(contentsOf: nameBytes.prefix(nLen))
                if hasDistinctRaw {
                    let rLen = min(e.rawNameBytes.count, Int(UInt16.max))
                    appendLE(UInt16(rLen), to: &data)
                    data.append(contentsOf: e.rawNameBytes.prefix(rLen))
                }
                if hasPerm, let perm = e.permissions {
                    let pBytes = Array(perm.utf8)
                    let pLen = min(pBytes.count, Int(UInt16.max))
                    appendLE(UInt16(pLen), to: &data)
                    data.append(contentsOf: pBytes.prefix(pLen))
                }
                if hasSym, let sym = e.symlinkTarget {
                    let sBytes = Array(sym.utf8)
                    let sLen = min(sBytes.count, Int(UInt16.max))
                    appendLE(UInt16(sLen), to: &data)
                    data.append(contentsOf: sBytes.prefix(sLen))
                }
            }
        }

        if let sizes = snapshot.folderSizes {
            data.append(1)
            appendLE(UInt32(sizes.count), to: &data)
            for (path, size) in sizes {
                let pBytes = Array(path.utf8)
                appendLE(UInt32(pBytes.count), to: &data)
                data.append(contentsOf: pBytes)
                appendLE(size, to: &data)
            }
        } else {
            data.append(0)
        }

        return data
    }

    private static func decodeYRI2(_ data: Data, serverKey: String, checkpoint: RemoteIndexCheckpoint?) -> RemoteIndexSnapshot? {
        return data.withUnsafeBytes { rawBuf -> RemoteIndexSnapshot? in
            guard rawBuf.count >= 24, let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            guard base[0] == 0x59, base[1] == 0x52, base[2] == 0x49, base[3] == 0x32 else { return nil }
            var off = 4
            let totalLen = rawBuf.count

            func readUInt8() -> UInt8? {
                guard off + 1 <= totalLen else { return nil }
                let v = base[off]
                off += 1
                return v
            }
            func readUInt16() -> UInt16? {
                guard off + 2 <= totalLen else { return nil }
                var v: UInt16 = 0
                memcpy(&v, base + off, 2)
                off += 2
                return UInt16(littleEndian: v)
            }
            func readUInt32() -> UInt32? {
                guard off + 4 <= totalLen else { return nil }
                var v: UInt32 = 0
                memcpy(&v, base + off, 4)
                off += 4
                return UInt32(littleEndian: v)
            }
            func readUInt64() -> UInt64? {
                guard off + 8 <= totalLen else { return nil }
                var v: UInt64 = 0
                memcpy(&v, base + off, 8)
                off += 8
                return UInt64(littleEndian: v)
            }
            func readInt64() -> Int64? {
                readUInt64().map { Int64(bitPattern: $0) }
            }
            func readBytes(_ count: Int) -> Data? {
                guard count >= 0, off + count <= totalLen else { return nil }
                let d = Data(bytes: base + off, count: count)
                off += count
                return d
            }
            func readString(_ count: Int) -> String? {
                guard count >= 0, off + count <= totalLen else { return nil }
                let ptr = UnsafeBufferPointer(start: base + off, count: count)
                off += count
                return String(decoding: ptr, as: UTF8.self)
            }

            guard let version = readUInt32(), version == 1,
                  let tsBits = readUInt64(),
                  let dirCount = readUInt32(),
                  let cachedItems = readUInt32() else { return nil }

            let updatedAt = Date(timeIntervalSince1970: Double(bitPattern: tsBits))
            var entriesByDir: [String: [IndexedRemoteEntry]] = [:]
            entriesByDir.reserveCapacity(min(Int(dirCount), 100_000))
            var actualItemCount = 0

            for _ in 0..<dirCount {
                guard let dLen = readUInt32(),
                      let dirPath = readString(Int(dLen)),
                      let eCount = readUInt32() else { return nil }

                var list: [IndexedRemoteEntry] = []
                list.reserveCapacity(Int(eCount))
                for _ in 0..<eCount {
                    guard let flags = readUInt8(),
                          let size = readInt64() else { return nil }
                    let isDir = (flags & 0x01) != 0
                    let isSym = (flags & 0x02) != 0
                    let hasRaw = (flags & 0x04) != 0
                    let hasMod = (flags & 0x08) != 0
                    let hasPerm = (flags & 0x10) != 0
                    let hasSymTarget = (flags & 0x20) != 0

                    var modDate: Date?
                    if hasMod {
                        guard let mBits = readUInt64() else { return nil }
                        modDate = Date(timeIntervalSince1970: Double(bitPattern: mBits))
                    }
                    guard let nLen = readUInt16(),
                          let name = readString(Int(nLen)) else { return nil }

                    let rawBytes: Data
                    if hasRaw {
                        guard let rLen = readUInt16(), let rb = readBytes(Int(rLen)) else { return nil }
                        rawBytes = rb
                    } else {
                        rawBytes = Data(name.utf8)
                    }
                    var perm: String?
                    if hasPerm {
                        guard let pLen = readUInt16(), let ps = readString(Int(pLen)) else { return nil }
                        perm = ps
                    }
                    var symTarget: String?
                    if hasSymTarget {
                        guard let sLen = readUInt16(), let ss = readString(Int(sLen)) else { return nil }
                        symTarget = ss
                    }
                    let fullPath = ListingParser.joinRemotePath(dirPath, child: name)
                    let item = RemoteItem(
                        name: name,
                        rawNameBytes: rawBytes,
                        path: fullPath,
                        isDirectory: isDir,
                        isSymlink: isSym,
                        symlinkTarget: symTarget,
                        size: size,
                        modifiedAt: modDate,
                        permissions: perm
                    )
                    list.append(IndexedRemoteEntry(from: item))
                }
                entriesByDir[dirPath] = list
                actualItemCount += list.count
            }

            guard let hasSizes = readUInt8() else { return nil }
            var folderSizes: [String: Int64]?
            if hasSizes == 1 {
                guard let sCount = readUInt32() else { return nil }
                var map: [String: Int64] = [:]
                map.reserveCapacity(min(Int(sCount), 100_000))
                for _ in 0..<sCount {
                    guard let pLen = readUInt32(),
                          let pStr = readString(Int(pLen)),
                          let sz = readInt64() else { return nil }
                    map[pStr] = sz
                }
                folderSizes = map
            }

            return RemoteIndexSnapshot(
                serverKey: serverKey,
                updatedAt: updatedAt,
                entriesByDir: entriesByDir,
                folderSizes: folderSizes,
                checkpoint: checkpoint,
                cachedItemCount: max(actualItemCount, Int(cachedItems))
            )
        }
    }

    private func loadMetaFast(serverKey: String) -> RemoteIndexMetaSnapshot? {
        lock.lock()
        if let inMem = states[serverKey] {
            let m = inMem.toMeta()
            metaCache[serverKey] = m
            lock.unlock()
            return m
        }
        if let cachedMeta = metaCache[serverKey] {
            lock.unlock()
            return cachedMeta
        }
        let mURL = metaFileURL(for: serverKey)
        let legacyURL = fileURL(for: serverKey)
        lock.unlock()

        if let data = try? Data(contentsOf: mURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let decoded = try? decoder.decode(RemoteIndexMetaSnapshot.self, from: data) {
                lock.lock()
                if metaCache[serverKey] == nil {
                    metaCache[serverKey] = decoded
                }
                let result = metaCache[serverKey]
                lock.unlock()
                return result
            }
        }

        // Only legacy JSON exists (no `.meta.json` yet): fall back to full load once, which populates metaCache.
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            if let loaded = ensureLoaded(serverKey: serverKey) {
                lock.lock()
                let meta = loaded.toMeta()
                lock.unlock()
                return meta
            }
        }
        return nil
    }

    @discardableResult
    private func ensureLoaded(serverKey: String) -> ServerIndexState? {
        lock.lock()
        if let existing = states[serverKey] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let lLock = loadingLock(for: serverKey)
        lLock.lock()
        defer { lLock.unlock() }

        lock.lock()
        if let existing = states[serverKey] {
            lock.unlock()
            return existing
        }
        let metaFromMem = metaCache[serverKey]
        lock.unlock()

        let mURL = metaFileURL(for: serverKey)
        let yriURL = yri2FileURL(for: serverKey)
        let legacyURL = fileURL(for: serverKey)

        var loadedMeta = metaFromMem
        if loadedMeta == nil, let mData = try? Data(contentsOf: mURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loadedMeta = try? decoder.decode(RemoteIndexMetaSnapshot.self, from: mData)
        }

        var decoded: RemoteIndexSnapshot?
        if let yriData = try? Data(contentsOf: yriURL) {
            decoded = Self.decodeYRI2(yriData, serverKey: serverKey, checkpoint: loadedMeta?.checkpoint)
        }
        if decoded == nil, let jsonData = try? Data(contentsOf: legacyURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            decoded = try? decoder.decode(RemoteIndexSnapshot.self, from: jsonData)
        }
        guard let valid = decoded else {
            if let loadedMeta {
                lock.lock()
                if metaCache[serverKey] == nil { metaCache[serverKey] = loadedMeta }
                lock.unlock()
            }
            return nil
        }

        let totalItems = valid.cachedItemCount ?? valid.entriesByDir.values.reduce(0) { $0 + $1.count }
        let newState = ServerIndexState(
            serverKey: serverKey,
            updatedAt: valid.updatedAt,
            entriesByDir: valid.entriesByDir,
            folderSizes: valid.folderSizes,
            checkpoint: valid.checkpoint,
            cachedItemCount: totalItems
        )
        Self.rebuildRollups(for: newState)
        if newState.cachedFullFolderSizes == nil {
            newState.cachedFullFolderSizes = Self.computeFolderSizesFromMetadata(
                crawledDirs: Set(newState.entriesByDir.keys),
                directBytes: newState.directFileBytesByDir,
                directFiles: newState.directFileCountByDir,
                childDirs: newState.childDirsByDir,
                subtreeBytes: newState.subtreeBytesByDir,
                subtreeFiles: newState.subtreeFileCountByDir
            )
        }

        lock.lock()
        if let already = states[serverKey] {
            lock.unlock()
            return already
        }
        states[serverKey] = newState
        updateMetaLocked(from: newState)
        lock.unlock()
        return newState
    }
}
