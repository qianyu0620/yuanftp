import Foundation
import CoreServices
import Darwin
import CShim

public struct CompactLocalIndexEntry: Sendable, Hashable {
    public let path: String
    public let name: String
    public let parentPath: String
    public let isDirectory: Bool
    public let pinyinFull: String
    public let pinyinInitials: String

    public init(
        path: String,
        name: String,
        parentPath: String,
        isDirectory: Bool,
        pinyinFull: String = "",
        pinyinInitials: String = ""
    ) {
        self.path = path
        self.name = name
        self.parentPath = parentPath
        self.isDirectory = isDirectory
        self.pinyinFull = pinyinFull
        self.pinyinInitials = pinyinInitials
    }
}

public struct LocalSearchHit: Sendable, Hashable {
    public let path: String
    public let name: String
    public let parentPath: String
    public let isDirectory: Bool
    public let inPreferredRoot: Bool
    public let fromSpotlight: Bool
    public let score: Int

    public init(
        path: String,
        name: String,
        parentPath: String,
        isDirectory: Bool,
        inPreferredRoot: Bool,
        fromSpotlight: Bool,
        score: Int
    ) {
        self.path = path
        self.name = name
        self.parentPath = parentPath
        self.isDirectory = isDirectory
        self.inPreferredRoot = inPreferredRoot
        self.fromSpotlight = fromSpotlight
        self.score = score
    }
}

public struct LocalCrawlProgress: Sendable {
    public let phase: Int
    public let scannedCount: Int
    public let progress: Double
    public let currentPath: String
    public let isCompleted: Bool

    public init(phase: Int, scannedCount: Int, progress: Double, currentPath: String, isCompleted: Bool) {
        self.phase = phase
        self.scannedCount = scannedCount
        self.progress = progress
        self.currentPath = currentPath
        self.isCompleted = isCompleted
    }
}

/// Real-time macOS FSEvents watcher delivering coalesced filesystem change paths on a utility queue.
public final class LocalFileSystemMonitor: @unchecked Sendable {
    private final class WeakMonitorBox: @unchecked Sendable {
        weak var monitor: LocalFileSystemMonitor?
        init(_ monitor: LocalFileSystemMonitor) { self.monitor = monitor }
    }
    private let queue = DispatchQueue(label: "com.yuanftp.fsevents", qos: .utility)
    private let lock = NSLock()
    private var streamRef: FSEventStreamRef?
    private let onPathsChanged: @Sendable ([String]) -> Void
    private var pendingPaths = Set<String>()
    private var debounceWorkItem: DispatchWorkItem?

    public init(onPathsChanged: @escaping @Sendable ([String]) -> Void) {
        self.onPathsChanged = onPathsChanged
    }

    deinit {
        stop()
    }

    public func start(extraRoots: [String] = []) {
        stop()
        let fm = FileManager.default
        var roots: [String] = [NSHomeDirectory(), "/Applications", "/Volumes"]
        roots.append(contentsOf: extraRoots)
        var uniqueRoots: [String] = []
        var seen = Set<String>()
        for raw in roots {
            let norm = URL(fileURLWithPath: raw).standardizedFileURL.path
            if fm.fileExists(atPath: norm), seen.insert(norm).inserted {
                uniqueRoots.append(norm)
            }
        }
        guard !uniqueRoots.isEmpty else { return }

        let box = WeakMonitorBox(self)
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<WeakMonitorBox>.fromOpaque(ptr).retain()
                return UnsafeRawPointer(ptr)
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<WeakMonitorBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let box = Unmanaged<WeakMonitorBox>.fromOpaque(info).takeUnretainedValue()
            guard let monitor = box.monitor else { return }
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            let count = min(numEvents, cfPaths.count)
            guard count > 0 else { return }
            monitor.enqueue(paths: Array(cfPaths.prefix(count)))
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &ctx,
            uniqueRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else {
            Unmanaged<WeakMonitorBox>.fromOpaque(ctx.info!).release()
            return
        }
        // Balance the initial passRetained; FSEventStream retains via ctx.retain.
        Unmanaged<WeakMonitorBox>.fromOpaque(ctx.info!).release()

        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            lock.lock()
            streamRef = stream
            lock.unlock()
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    public func stop() {
        lock.lock()
        let stream = streamRef
        streamRef = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingPaths.removeAll()
        lock.unlock()

        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func enqueue(paths: [String]) {
        lock.lock()
        for p in paths {
            pendingPaths.insert(p)
        }
        if pendingPaths.count > 4000 {
            let batch = Array(pendingPaths)
            pendingPaths.removeAll(keepingCapacity: true)
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            lock.unlock()
            onPathsChanged(batch)
            return
        }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let batch = Array(self.pendingPaths)
            self.pendingPaths.removeAll(keepingCapacity: true)
            self.debounceWorkItem = nil
            self.lock.unlock()
            if !batch.isEmpty {
                self.onPathsChanged(batch)
            }
        }
        debounceWorkItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
}

/// Immutable, zero-copy `YFL4` snapshot backed either by `mmap(PROT_READ, MAP_PRIVATE)`
/// or by a heap-owned `YFL4RawBuffer` produced by the C `getattrlistbulk` crawler.
private final class YFL4Snapshot: @unchecked Sendable {
    private enum Backing {
        case mmap(ptr: UnsafeMutableRawPointer, length: Int)
        case cBuffer(YFL4RawBuffer)
    }

    private let backing: Backing
    let header: YFL4Header
    let rawPointer: UnsafePointer<UInt8>
    let byteLength: Int

    private let dirMapLock = NSLock()
    private var cachedDirEntryIndices: [String: [UInt32]]?

    private init(backing: Backing, header: YFL4Header, ptr: UnsafePointer<UInt8>, len: Int) {
        self.backing = backing
        self.header = header
        self.rawPointer = ptr
        self.byteLength = len
    }

    deinit {
        switch backing {
        case .mmap(let ptr, let length):
            munmap(ptr, length)
        case .cBuffer(var buf):
            yuan_yfl4_free_buffer(&buf)
        }
    }

    static func openMmap(url: URL) -> YFL4Snapshot? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= Int64(MemoryLayout<YFL4Header>.stride) else {
            Darwin.close(fd)
            return nil
        }
        let len = Int(st.st_size)
        guard let mapped = mmap(nil, len, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else {
            Darwin.close(fd)
            return nil
        }
        Darwin.close(fd)

        let bytePtr = mapped.assumingMemoryBound(to: UInt8.self)
        var hdr = YFL4Header()
        guard yuan_yfl4_validate_blob(bytePtr, len, &hdr) == 0 else {
            munmap(mapped, len)
            return nil
        }
        return YFL4Snapshot(backing: .mmap(ptr: mapped, length: len), header: hdr, ptr: bytePtr, len: len)
    }

    static func adopt(buffer: YFL4RawBuffer) -> YFL4Snapshot? {
        guard let data = buffer.data, buffer.size >= MemoryLayout<YFL4Header>.stride else {
            var mutable = buffer
            yuan_yfl4_free_buffer(&mutable)
            return nil
        }
        var hdr = YFL4Header()
        guard yuan_yfl4_validate_blob(data, buffer.size, &hdr) == 0 else {
            var mutable = buffer
            yuan_yfl4_free_buffer(&mutable)
            return nil
        }
        return YFL4Snapshot(backing: .cBuffer(buffer), header: hdr, ptr: UnsafePointer(data), len: buffer.size)
    }

    var dirCount: Int { Int(header.dirCount) }
    var entryCount: Int { Int(header.entryCount) }
    var showHidden: Bool { (header.flags & UInt32(YFL4_HDR_FLAG_SHOW_HIDDEN)) != 0 }
    var isCompleted: Bool { (header.flags & UInt32(YFL4_HDR_FLAG_COMPLETED)) != 0 }
    var lastUpdatedAt: TimeInterval { header.lastUpdatedAt }

    @inline(__always)
    func dirPath(at idx: UInt32) -> String {
        guard idx < header.dirCount else { return "" }
        let dirOffs = rawPointer.advanced(by: Int(header.dirOffsetsOff)).withMemoryRebound(to: UInt64.self, capacity: dirCount + 1) { $0 }
        let o0 = Int(dirOffs[Int(idx)])
        let o1 = Int(dirOffs[Int(idx) + 1])
        let len = o1 - o0
        guard len > 0 else { return "" }
        let buf = UnsafeBufferPointer(start: rawPointer.advanced(by: Int(header.dirArenaOff) + o0), count: len)
        return String(decoding: buf, as: UTF8.self)
    }

    @inline(__always)
    func entry(at idx: UInt32) -> YFL4Entry {
        let entriesPtr = rawPointer.advanced(by: Int(header.entriesOff)).withMemoryRebound(to: YFL4Entry.self, capacity: entryCount) { $0 }
        return entriesPtr[Int(idx)]
    }

    @inline(__always)
    func entryName(for e: YFL4Entry) -> String {
        guard UInt64(e.nameOff) + UInt64(e.nameLen) <= header.nameArenaLen else { return "" }
        let buf = UnsafeBufferPointer(start: rawPointer.advanced(by: Int(header.nameArenaOff) + Int(e.nameOff)), count: Int(e.nameLen))
        return String(decoding: buf, as: UTF8.self)
    }

    func entryIndices(inDir dirPath: String) -> [UInt32] {
        dirMapLock.lock()
        if let existing = cachedDirEntryIndices {
            let list = existing[dirPath] ?? []
            dirMapLock.unlock()
            return list
        }
        var map: [String: [UInt32]] = [:]
        map.reserveCapacity(min(dirCount, 128_000))
        var dirStrings: [String] = []
        dirStrings.reserveCapacity(dirCount)
        for d in 0..<dirCount {
            dirStrings.append(self.dirPath(at: UInt32(d)))
        }
        let entriesPtr = rawPointer.advanced(by: Int(header.entriesOff)).withMemoryRebound(to: YFL4Entry.self, capacity: entryCount) { $0 }
        for i in 0..<entryCount {
            let pIdx = Int(entriesPtr[i].parentIdx)
            if pIdx >= 0 && pIdx < dirStrings.count {
                map[dirStrings[pIdx], default: []].append(UInt32(i))
            }
        }
        cachedDirEntryIndices = map
        let list = map[dirPath] ?? []
        dirMapLock.unlock()
        return list
    }

    func directEntries(inDir dirPath: String) -> [String: (isDirectory: Bool, isHidden: Bool)] {
        let indices = entryIndices(inDir: dirPath)
        guard !indices.isEmpty else { return [:] }
        var result: [String: (isDirectory: Bool, isHidden: Bool)] = [:]
        result.reserveCapacity(indices.count)
        for idx in indices {
            let e = entry(at: idx)
            let name = entryName(for: e)
            result[name] = (
                isDirectory: (e.flags & UInt8(YFL4_FLAG_IS_DIR)) != 0,
                isHidden: (e.flags & UInt8(YFL4_FLAG_IS_HIDDEN)) != 0
            )
        }
        return result
    }

    func contains(parentDir: String, name: String) -> Bool {
        let indices = entryIndices(inDir: parentDir)
        guard !indices.isEmpty else { return false }
        let needle = Array(name.utf8)
        let nLen = needle.count
        for idx in indices {
            let e = entry(at: idx)
            if Int(e.nameLen) != nLen { continue }
            guard UInt64(e.nameOff) + UInt64(e.nameLen) <= header.nameArenaLen else { continue }
            let start = rawPointer.advanced(by: Int(header.nameArenaOff) + Int(e.nameOff))
            if needle.withUnsafeBytes({ memcmp(start, $0.baseAddress, nLen) == 0 }) {
                return true
            }
        }
        return false
    }

    func hasSubdirPrefix(_ prefix: String) -> Bool {
        let pfx = prefix + "/"
        for d in 0..<dirCount {
            let dp = dirPath(at: UInt32(d))
            if dp == prefix || dp.hasPrefix(pfx) { return true }
        }
        return false
    }
}

/// Ultra-fast whole-Mac local file index backed by:
/// 1. Native C parallel `getattrlistbulk(2)` crawler (`QOS_CLASS_UTILITY` + `IOPOL_THROTTLE`).
/// 2. Zero-copy `mmap` binary cache (`YFL4`, `local_index_v4.bin`).
/// 3. O(1) in-memory delta overlay for stutter-free real-time `FSEvents`/`kqueue` updates.
/// 4. Contiguous ASCII-folded C search scanner + lazy CoreFoundation Pinyin fallback.
public final class LocalSearchIndexStore: @unchecked Sendable {
    public static let didChangeNotification = Notification.Name("YuanFTPLocalIndexDidChange")

    public static let shared: LocalSearchIndexStore = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport
            .appendingPathComponent("YuanFTP", isDirectory: true)
            .appendingPathComponent("search_index", isDirectory: true)
        // Clean up legacy v2/v3 caches so only compact mmap YFL4 remains on disk.
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("local_index_v2.bin"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("local_index_v3.bin"))
        return LocalSearchIndexStore(storageURL: dir.appendingPathComponent("local_index_v4.bin"))
    }()

    private struct DeltaEntry: Equatable, Sendable {
        var isDirectory: Bool
        var isHidden: Bool
    }

    private struct DeltaOverlay: Sendable {
        var addedByDir: [String: [String: DeltaEntry]] = [:]
        var removedPaths: Set<String> = []
        var removedDirPrefixes: Set<String> = []
        var replacedDirs: Set<String> = []
        var netCountDelta: Int = 0

        var isEmpty: Bool {
            addedByDir.isEmpty && removedPaths.isEmpty && removedDirPrefixes.isEmpty && replacedDirs.isEmpty
        }

        func isRemoved(fullPath: String, parentPath: String) -> Bool {
            if replacedDirs.contains(parentPath) { return true }
            if removedPaths.contains(fullPath) { return true }
            if !removedDirPrefixes.isEmpty {
                for pfx in removedDirPrefixes {
                    if fullPath == pfx || fullPath.hasPrefix(pfx + "/") {
                        return true
                    }
                }
            }
            return false
        }
    }

    private static let globalSkipDirNames: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".Trash",
        ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "DerivedData", ".gradle", ".cargo", ".npm", ".cache",
        "__pycache__", ".venv", "Pods"
    ]

    private static let prunedAbsolutePrefixes: [String] = [
        "/System",
        "/dev",
        "/net",
        "/home",
        "/cores",
        "/private/var/vm",
        "/private/var/folders",
        "/private/var/db",
        "/private/var/run",
        "/private/var/tmp",
        "/private/tmp",
        "/.Spotlight-V100",
        "/.fseventsd",
        "/.Trashes",
        "/.DocumentRevisions-V100",
        "/.vol",
        "/Library/Caches",
        "/Library/Updates",
        "/Library/Logs",
        "/Library/Developer/CoreSimulator",
        "/usr/share",
        "/usr/lib",
        "/usr/libexec"
    ]

    private static let bundleExtensionsToStopAt: Set<String> = [
        "app", "framework", "bundle", "kext", "plugin", "xpc", "appex",
        "xcarchive", "xcodeproj", "xcworkspace", "photoslibrary",
        "musiclibrary", "tvlibrary", "vmwarevm", "parallels",
        "fcpbundle", "playground", "rtfd"
    ]

    private let storageURL: URL?
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.yuanftp.localindex.io", qos: .utility)

    private var baseSnapshot: YFL4Snapshot?
    private var delta = DeltaOverlay()
    private var completedRoots: Set<String> = []
    private var isCompletedFlag: Bool = false
    private var lastShowHiddenFlag: Bool = false
    private var updatedAtValue: TimeInterval = 0
    private var isDirty: Bool = false
    private var mutationGeneration: UInt64 = 0
    private var hasLoadedFromDisk: Bool = false
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var isActiveNonStagingCrawl: Bool = false
    private var crawlTouchedPaths: Set<String> = []

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if storageURL != nil {
            ioQueue.async { [weak self] in
                self?.cleanupOrphanTempFiles(minAgeSeconds: 120)
            }
        }
    }

    /// Removes stale `.tmp.*` temp files left behind by interrupted index writes.
    public func cleanupOrphanTempFiles(minAgeSeconds: TimeInterval = 120) {
        guard let url = storageURL else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".tmp."
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let now = Date()
        for name in names where name.hasPrefix(prefix) {
            let candidate = dir.appendingPathComponent(name)
            if minAgeSeconds > 0,
               let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               let mdate = attrs[.modificationDate] as? Date,
               now.timeIntervalSince(mdate) < minAgeSeconds {
                continue
            }
            try? fm.removeItem(at: candidate)
        }
    }

    /// Reads the 80-byte YFL4 header directly via `pread` without mapping the full index into RAM.
    public func peekDiskHeaderMetadata() -> (entryCount: Int, updatedAt: Date?, isCompleted: Bool, showHidden: Bool)? {
        lock.lock()
        let memCount = effectiveEntryCountLocked()
        let hasMem = (baseSnapshot != nil || memCount > 0)
        let memUpdated = updatedAtValue
        let memCompleted = isCompletedFlag
        let memHidden = lastShowHiddenFlag
        let url = storageURL
        lock.unlock()

        if hasMem {
            return (memCount, memUpdated > 0 ? Date(timeIntervalSince1970: memUpdated) : nil, memCompleted, memHidden)
        }
        guard let url else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= Int64(MemoryLayout<YFL4Header>.stride) else { return nil }
        var hdr = YFL4Header()
        let readBytes = withUnsafeMutableBytes(of: &hdr) { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return pread(fd, base, MemoryLayout<YFL4Header>.stride, 0)
        }
        guard readBytes == MemoryLayout<YFL4Header>.stride,
              hdr.magic == YFL4_MAGIC,
              hdr.version == YFL4_VERSION else {
            return nil
        }
        let updated = hdr.lastUpdatedAt > 0 ? Date(timeIntervalSince1970: hdr.lastUpdatedAt) : nil
        let completed = (hdr.flags & UInt32(YFL4_HDR_FLAG_COMPLETED)) != 0
        let showHidden = (hdr.flags & UInt32(YFL4_HDR_FLAG_SHOW_HIDDEN)) != 0
        return (Int(hdr.entryCount), updated, completed, showHidden)
    }

    public var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCompletedFlag
    }

    public var hasPartialIndex: Bool {
        lock.lock()
        defer { lock.unlock() }
        return effectiveEntryCountLocked() > 0 || !completedRoots.isEmpty
    }

    public var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return effectiveEntryCountLocked()
    }

    public var lastUpdatedAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return updatedAtValue > 0 ? Date(timeIntervalSince1970: updatedAtValue) : nil
    }

    public var cacheFileSizeBytes: Int64 {
        guard let url = storageURL else { return 0 }
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        return Int64(st.st_size)
    }

    public func matchesShowHidden(_ showHidden: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastShowHiddenFlag == showHidden
    }

    private func effectiveEntryCountLocked() -> Int {
        let base = baseSnapshot?.entryCount ?? 0
        return max(0, base + delta.netCountDelta)
    }

    private func postDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func clear(removeDiskCache: Bool = false) {
        lock.lock()
        baseSnapshot = nil
        delta = DeltaOverlay()
        completedRoots.removeAll()
        isCompletedFlag = false
        updatedAtValue = 0
        isDirty = false
        mutationGeneration &+= 1
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        let url = storageURL
        lock.unlock()

        if removeDiskCache, let url {
            ioQueue.sync {
                try? FileManager.default.removeItem(at: url)
                let dir = url.deletingLastPathComponent()
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("local_index_v3.bin"))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("local_index_v2.bin"))
                self.cleanupOrphanTempFiles(minAgeSeconds: 0)
            }
        }
        postDidChange()
    }

    // MARK: - Zero-Copy `mmap` Persistence (`YFL4`)

    @discardableResult
    public func loadFromDiskIfNeeded(force: Bool = false) -> Bool {
        guard let url = storageURL else { return false }
        lock.lock()
        if hasLoadedFromDisk && !force {
            let ok = effectiveEntryCountLocked() > 0
            lock.unlock()
            return ok
        }
        hasLoadedFromDisk = true
        lock.unlock()

        guard let snap = YFL4Snapshot.openMmap(url: url) else { return false }
        lock.lock()
        if baseSnapshot == nil || force {
            baseSnapshot = snap
            delta = DeltaOverlay()
            isCompletedFlag = snap.isCompleted
            lastShowHiddenFlag = snap.showHidden
            updatedAtValue = snap.lastUpdatedAt
            isDirty = false
        }
        let ok = effectiveEntryCountLocked() > 0
        lock.unlock()
        if ok {
            postDidChange()
        }
        return ok
    }

    public func saveToDiskNow() {
        guard let url = storageURL else { return }
        lock.lock()
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        lock.unlock()
        ioQueue.sync {
            self.persistCompactedLockedIO(to: url, forceWrite: true)
        }
    }

    public func flushIfDirty() {
        guard let url = storageURL else { return }
        lock.lock()
        let needWrite = isDirty || !delta.isEmpty
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        lock.unlock()
        guard needWrite || !FileManager.default.fileExists(atPath: url.path) else { return }
        ioQueue.sync {
            self.persistCompactedLockedIO(to: url, forceWrite: false)
        }
    }

    public func saveToDiskAsync(debouncedSeconds: TimeInterval = 20.0) {
        guard let url = storageURL else { return }
        lock.lock()
        pendingSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingSaveWorkItem = nil
            self.lock.unlock()
            self.persistCompactedLockedIO(to: url, forceWrite: false)
        }
        pendingSaveWorkItem = item
        lock.unlock()
        if debouncedSeconds > 0 {
            ioQueue.asyncAfter(deadline: .now() + debouncedSeconds, execute: item)
        } else {
            ioQueue.async(execute: item)
        }
    }

    private func persistCompactedLockedIO(to url: URL, forceWrite: Bool) {
        lock.lock()
        let snapshot = baseSnapshot
        let overlay = delta
        let showHidden = lastShowHiddenFlag
        let completed = isCompletedFlag
        let updatedAt = updatedAtValue > 0 ? updatedAtValue : Date().timeIntervalSince1970
        let dirty = isDirty
        let gen = mutationGeneration
        lock.unlock()

        if !dirty && overlay.isEmpty && !forceWrite && FileManager.default.fileExists(atPath: url.path) {
            return
        }
        guard snapshot != nil || !overlay.isEmpty else { return }

        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var writeOK = false
        if overlay.isEmpty, let snapshot {
            writeOK = (yuan_yfl4_write_atomic(url.path, snapshot.rawPointer, snapshot.byteLength) == 0)
        } else if let compacted = Self.compactToBuffer(
            base: snapshot,
            overlay: overlay,
            showHidden: showHidden,
            isCompleted: completed,
            updatedAt: updatedAt
        ) {
            var buf = compacted
            if let data = buf.data, buf.size > 0 {
                writeOK = (yuan_yfl4_write_atomic(url.path, data, buf.size) == 0)
            }
            yuan_yfl4_free_buffer(&buf)
        }

        if writeOK {
            if let mmapped = YFL4Snapshot.openMmap(url: url) {
                var shouldReschedule = false
                lock.lock()
                if mutationGeneration == gen {
                    baseSnapshot = mmapped
                    delta = DeltaOverlay()
                    isDirty = false
                } else if baseSnapshot != nil || !delta.isEmpty {
                    isDirty = true
                    shouldReschedule = true
                }
                lock.unlock()
                if shouldReschedule {
                    saveToDiskAsync(debouncedSeconds: 2.0)
                }
                postDidChange()
            } else {
                lock.lock()
                if mutationGeneration == gen {
                    isDirty = false
                }
                lock.unlock()
            }
        }
    }

    /// Normalizes a path by resolving symlinks only on the parent directory (never resolving the leaf symlink itself).
    private static func normalizePathPreservingLeafSymlink(_ rawPath: String) -> String {
        let std = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let norm = normalizePath(std)
        guard norm != "/" else { return "/" }
        let (parent, name) = splitParentAndName(norm)
        guard !name.isEmpty else { return norm }
        let resolvedParent = canonicalRootPath(parent)
        return (resolvedParent == "/") ? "/\(name)" : "\(resolvedParent)/\(name)"
    }

    // MARK: - O(1) Delta Overlay Mutations (Zero Full-Array Scans)

    public func upsertPath(_ rawPath: String, isDirectory: Bool) {
        let normPath = Self.normalizePathPreservingLeafSymlink(rawPath)
        guard normPath != "/" else { return }
        let (parentPath, name) = Self.splitParentAndName(normPath)
        guard !name.isEmpty else { return }
        let isHidden = name.hasPrefix(".") || Self.isHiddenPath(parentPath)

        lock.lock()
        let base = baseSnapshot
        var changed = false
        if isActiveNonStagingCrawl {
            crawlTouchedPaths.insert(normPath)
        }
        let maskedByRemovedPrefix = delta.removedDirPrefixes.contains {
            normPath == $0 || normPath.hasPrefix($0 + "/")
        }
        let wasRemoved = delta.removedPaths.remove(normPath) != nil
        if var existing = delta.addedByDir[parentPath]?[name] {
            if existing.isDirectory != isDirectory {
                if existing.isDirectory && !isDirectory {
                    let pfx = normPath + "/"
                    for dirKey in Array(delta.addedByDir.keys) where dirKey == normPath || dirKey.hasPrefix(pfx) {
                        if let sub = delta.addedByDir.removeValue(forKey: dirKey) {
                            delta.netCountDelta -= sub.count
                        }
                    }
                    if let base, base.hasSubdirPrefix(normPath) {
                        delta.removedDirPrefixes.insert(normPath)
                    }
                }
                existing.isDirectory = isDirectory
                delta.addedByDir[parentPath]?[name] = existing
                changed = true
            }
        } else {
            let baseEntriesInDir = (!maskedByRemovedPrefix && !delta.replacedDirs.contains(parentPath)) ? base?.directEntries(inDir: parentPath) : nil
            let baseInfo = baseEntriesInDir?[name]
            let existsInBase = (baseInfo != nil)
            if wasRemoved {
                if let baseInfo, baseInfo.isDirectory == isDirectory {
                    // Cleanly restored the existing base entry — do NOT also add to addedByDir.
                    delta.netCountDelta += 1
                    changed = true
                } else {
                    if existsInBase {
                        // Metadata changed from base; keep base entry suppressed while adding updated entry.
                        delta.removedPaths.insert(normPath)
                        if baseInfo?.isDirectory == true && !isDirectory {
                            delta.removedDirPrefixes.insert(normPath)
                        }
                    }
                    delta.addedByDir[parentPath, default: [:]][name] = DeltaEntry(isDirectory: isDirectory, isHidden: isHidden)
                    delta.netCountDelta += 1
                    changed = true
                }
            } else if let baseInfo, baseInfo.isDirectory != isDirectory {
                // Coalesced file <-> directory replacement over an existing base entry.
                if delta.removedPaths.insert(normPath).inserted {
                    delta.netCountDelta -= 1
                }
                if baseInfo.isDirectory && !isDirectory {
                    delta.removedDirPrefixes.insert(normPath)
                }
                delta.addedByDir[parentPath, default: [:]][name] = DeltaEntry(isDirectory: isDirectory, isHidden: isHidden)
                delta.netCountDelta += 1
                changed = true
            } else if !existsInBase {
                delta.addedByDir[parentPath, default: [:]][name] = DeltaEntry(isDirectory: isDirectory, isHidden: isHidden)
                delta.netCountDelta += 1
                changed = true
            }
        }
        if changed {
            updatedAtValue = Date().timeIntervalSince1970
            isDirty = true
            mutationGeneration &+= 1
        }
        lock.unlock()
    }

    public func removePath(_ rawPath: String) {
        let normPath = Self.normalizePathPreservingLeafSymlink(rawPath)
        guard normPath != "/" else { return }
        let (parentPath, name) = Self.splitParentAndName(normPath)
        guard !name.isEmpty else { return }

        lock.lock()
        var changed = false
        if isActiveNonStagingCrawl {
            crawlTouchedPaths.insert(normPath)
        }
        if let removed = delta.addedByDir[parentPath]?.removeValue(forKey: name) {
            if delta.addedByDir[parentPath]?.isEmpty == true {
                delta.addedByDir.removeValue(forKey: parentPath)
            }
            delta.netCountDelta -= 1
            changed = true
            if removed.isDirectory {
                let pfx = normPath + "/"
                for dirKey in Array(delta.addedByDir.keys) where dirKey == normPath || dirKey.hasPrefix(pfx) {
                    if let sub = delta.addedByDir.removeValue(forKey: dirKey) {
                        delta.netCountDelta -= sub.count
                    }
                }
            }
        }
        if let base = baseSnapshot {
            let inBase = (!delta.replacedDirs.contains(parentPath)) && base.contains(parentDir: parentPath, name: name)
            if inBase && delta.removedPaths.insert(normPath).inserted {
                delta.netCountDelta -= 1
                changed = true
            }
            if base.hasSubdirPrefix(normPath) {
                delta.removedDirPrefixes.insert(normPath)
                changed = true
            }
        }
        if changed {
            updatedAtValue = Date().timeIntervalSince1970
            isDirty = true
            mutationGeneration &+= 1
        }
        lock.unlock()
    }

    /// Reconciles a single directory against disk in O(entries_in_dir) using POSIX `opendir`/`readdir`.
    @discardableResult
    public func reconcileDirectory(_ rawDirPath: String, showHidden: Bool) -> Bool {
        let normDir = Self.normalizePathPreservingLeafSymlink(rawDirPath)
        guard normDir != "/" else { return false }
        if !showHidden && Self.isHiddenPath(normDir) { return false }

        var st = stat()
        guard lstat(normDir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            let before = entryCount
            removePath(normDir)
            let changed = (entryCount != before)
            if changed { saveToDiskAsync(debouncedSeconds: 20.0) }
            return changed
        }

        // Fast POSIX directory scan (zero Foundation resource dictionary overhead).
        guard let dp = opendir(normDir) else { return false }
        defer { closedir(dp) }
        let dfd = dirfd(dp)
        var freshEntries: [String: DeltaEntry] = [:]
        while let de = readdir(dp) {
            let name = withUnsafePointer(to: de.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name.isEmpty { continue }
            let hidden = name.hasPrefix(".")
            if !showHidden && hidden { continue }
            var isDir = false
            if de.pointee.d_type == DT_DIR {
                isDir = true
            } else if de.pointee.d_type == DT_UNKNOWN {
                var cst = stat()
                if fstatat(dfd, name, &cst, AT_SYMLINK_NOFOLLOW) == 0 && (cst.st_mode & S_IFMT) == S_IFDIR {
                    isDir = true
                }
            }
            if isDir && Self.globalSkipDirNames.contains(name) { continue }
            freshEntries[name] = DeltaEntry(isDirectory: isDir, isHidden: hidden)
        }

        lock.lock()
        if isActiveNonStagingCrawl {
            crawlTouchedPaths.insert(normDir)
        }
        let base = baseSnapshot
        let maskedByRemovedPrefix = delta.removedDirPrefixes.contains {
            normDir == $0 || normDir.hasPrefix($0 + "/")
        }
        var currentEntries: [String: DeltaEntry] = [:]
        var baseCountInDir = 0
        if delta.replacedDirs.contains(normDir) {
            currentEntries = delta.addedByDir[normDir] ?? [:]
        } else {
            if let base, !maskedByRemovedPrefix {
                let rawBase = base.directEntries(inDir: normDir)
                baseCountInDir = rawBase.count
                for (name, info) in rawBase {
                    if !showHidden && info.isHidden { continue }
                    let full = (normDir == "/") ? "/\(name)" : "\(normDir)/\(name)"
                    if delta.removedPaths.contains(full) { continue }
                    currentEntries[name] = DeltaEntry(isDirectory: info.isDirectory, isHidden: info.isHidden)
                }
            }
            if let overlayAdd = delta.addedByDir[normDir] {
                for (name, info) in overlayAdd {
                    if !showHidden && info.isHidden { continue }
                    currentEntries[name] = info
                }
            }
        }

        if currentEntries == freshEntries && !maskedByRemovedPrefix {
            lock.unlock()
            return false
        }

        // Remove any deleted subdirectories from base/delta subtrees.
        for (oldName, oldInfo) in currentEntries where freshEntries[oldName] == nil && oldInfo.isDirectory {
            let full = (normDir == "/") ? "/\(oldName)" : "\(normDir)/\(oldName)"
            delta.removedDirPrefixes.insert(full)
            let pfx = full + "/"
            for key in Array(delta.addedByDir.keys) where key == full || key.hasPrefix(pfx) {
                if let removedMap = delta.addedByDir.removeValue(forKey: key) {
                    delta.netCountDelta -= removedMap.count
                }
            }
        }

        // Clear any removedDirPrefixes covering this recreated directory so fresh entries are visible again.
        if maskedByRemovedPrefix {
            let subPfx = normDir + "/"
            for oldPfx in Array(delta.removedDirPrefixes) where oldPfx == normDir || oldPfx.hasPrefix(subPfx) {
                delta.removedDirPrefixes.remove(oldPfx)
            }
        }

        // Update netCountDelta cleanly when transitioning this dir to replacedDirs.
        if delta.replacedDirs.contains(normDir) {
            let prev = delta.addedByDir[normDir]?.count ?? 0
            delta.netCountDelta += (freshEntries.count - prev)
        } else {
            // Remove any prior per-file removedPaths for this directory since replacedDirs supersedes them.
            let pfx = normDir + "/"
            var removedInDir = 0
            for rp in Array(delta.removedPaths) {
                if rp.hasPrefix(pfx) {
                    let rest = rp.dropFirst(pfx.count)
                    if !rest.contains("/") {
                        delta.removedPaths.remove(rp)
                        removedInDir += 1
                    }
                }
            }
            let prevAdded = delta.addedByDir[normDir]?.count ?? 0
            // Subtract removedInDir because removePath already decremented netCountDelta for those entries.
            delta.netCountDelta += (freshEntries.count - (baseCountInDir - removedInDir + prevAdded))
            delta.replacedDirs.insert(normDir)
        }

        if freshEntries.isEmpty {
            delta.addedByDir.removeValue(forKey: normDir)
        } else {
            delta.addedByDir[normDir] = freshEntries
        }
        updatedAtValue = Date().timeIntervalSince1970
        isDirty = true
        mutationGeneration &+= 1
        lock.unlock()

        saveToDiskAsync(debouncedSeconds: 20.0)
        return true
    }

    /// O(1)-per-path incremental update handler for macOS `FSEvents` notifications.
    @discardableResult
    public func applyFilesystemChanges(paths: [String], showHidden: Bool) -> Bool {
        guard !paths.isEmpty else { return false }
        var didChange = false
        var dirsToReconcile = Set<String>()
        var uniqueNorm = Set<String>()

        for raw in paths {
            let norm = Self.normalizePathPreservingLeafSymlink(raw)
            if norm == "/" { continue }
            uniqueNorm.insert(norm)
        }

        for norm in uniqueNorm {
            if !showHidden && Self.isHiddenPath(norm) { continue }
            var st = stat()
            if lstat(norm, &st) != 0 {
                let before = entryCount
                removePath(norm)
                if entryCount != before { didChange = true }
                let (parent, _) = Self.splitParentAndName(norm)
                if parent != "/" { dirsToReconcile.insert(parent) }
                continue
            }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            if isDir {
                let (_, name) = Self.splitParentAndName(norm)
                if Self.globalSkipDirNames.contains(name) { continue }
                let before = entryCount
                upsertPath(norm, isDirectory: true)
                if entryCount != before { didChange = true }
                dirsToReconcile.insert(norm)
            } else {
                let before = entryCount
                upsertPath(norm, isDirectory: false)
                if entryCount != before { didChange = true }
            }
        }

        let dirArray = Array(dirsToReconcile)
        for dir in dirArray.prefix(128) {
            if reconcileDirectory(dir, showHidden: showHidden) {
                didChange = true
            }
        }
        if dirArray.count > 128 {
            let overflow = Array(dirArray.dropFirst(128))
            ioQueue.async { [weak self] in
                guard let self else { return }
                var overflowChanged = false
                for dir in overflow {
                    if self.reconcileDirectory(dir, showHidden: showHidden) {
                        overflowChanged = true
                    }
                }
                if overflowChanged {
                    self.saveToDiskAsync(debouncedSeconds: 10.0)
                    self.postDidChange()
                }
            }
        }

        if didChange {
            saveToDiskAsync(debouncedSeconds: 20.0)
        }
        return didChange
    }

    /// Fast bulk synthetic ingestion built directly into a contiguous `YFL4` blob.
    public func ingestSyntheticEntries(parentPath: String, names: [String], isDirectory: Bool = false) {
        let normParent = Self.normalizePath(parentPath)
        guard !names.isEmpty else { return }
        guard let syntheticBlob = Self.buildSingleDirYFL4(
            parentPath: normParent,
            names: names,
            isDirectory: isDirectory,
            showHidden: lastShowHiddenFlag,
            isCompleted: false,
            updatedAt: Date().timeIntervalSince1970
        ) else { return }

        lock.lock()
        let existing = baseSnapshot
        let showHidden = lastShowHiddenFlag
        let completed = isCompletedFlag
        lock.unlock()

        let mergedSnap: YFL4Snapshot?
        if let existing {
            mergedSnap = Self.mergeSnapshots(
                [existing, syntheticBlob],
                showHidden: showHidden,
                isCompleted: completed,
                updatedAt: Date().timeIntervalSince1970
            )
        } else {
            mergedSnap = syntheticBlob
        }

        if let mergedSnap {
            lock.lock()
            baseSnapshot = mergedSnap
            delta = DeltaOverlay()
            updatedAtValue = Date().timeIntervalSince1970
            isDirty = true
            mutationGeneration &+= 1
            lock.unlock()
        }
    }

    // MARK: - Parallel C `getattrlistbulk(2)` Whole-Mac Crawler

    public func buildWholeMacIndex(
        priorityRoot: String?,
        showHidden: Bool,
        customRoots: [String]? = nil,
        resume: Bool = true,
        isSilentRefresh: Bool = false,
        maxEntries: Int = 25_000_000,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (LocalCrawlProgress) -> Void
    ) {
        _ = maxEntries
        let useStaging = isSilentRefresh && !resume
        if !resume && !useStaging {
            clear(removeDiskCache: false)
        }

        let normPriority: String? = priorityRoot.map(Self.canonicalRootPath)
        let fm = FileManager.default

        // Build ordered root list (Phase 1 = priorityRoot, Phase 2 = user/system/custom roots).
        var phase1Roots: [String] = []
        var phase2Roots: [String] = []

        if let customRoots {
            if let normPriority, fm.fileExists(atPath: normPriority) {
                phase1Roots = [normPriority]
            }
            phase2Roots = customRoots
                .map(Self.canonicalRootPath)
                .filter { $0 != "/" && fm.fileExists(atPath: $0) }
        } else {
            if let normPriority, normPriority != "/", fm.fileExists(atPath: normPriority) {
                phase1Roots = [normPriority]
            }
            phase2Roots = Self.defaultWholeMacRoots(fm: fm)
        }

        // Deduplicate & skip roots already completed when resuming with matching showHidden flag.
        lock.lock()
        let prevShowHidden = lastShowHiddenFlag
        let canResumePrevious = !useStaging && resume && (prevShowHidden == showHidden)
        let prevCompletedRoots = canResumePrevious ? completedRoots : Set<String>()
        let prevSnapshot = canResumePrevious ? baseSnapshot : nil
        if !useStaging {
            lastShowHiddenFlag = showHidden
            isCompletedFlag = false
            isActiveNonStagingCrawl = true
            crawlTouchedPaths.removeAll()
        }
        lock.unlock()

        var existingSnaps: [YFL4Snapshot] = []
        if let prevSnapshot {
            existingSnaps.append(prevSnapshot)
        }
        var crawledSnaps: [YFL4Snapshot] = existingSnaps
        var newlyCompletedRoots: Set<String> = prevCompletedRoots
        var cumulativeCount = existingSnaps.reduce(0) { $0 + $1.entryCount }
        var finishedExcluded: [String] = []
        var wasCancelled = false

        final class CallbackBox: @unchecked Sendable {
            let isCancelled: () -> Bool
            let onProgress: (UInt64, String) -> Void
            init(isCancelled: @escaping () -> Bool, onProgress: @escaping (UInt64, String) -> Void) {
                self.isCancelled = isCancelled
                self.onProgress = onProgress
            }
        }

        let cancelCFn: yfl4_cancel_fn = { ctx in
            guard let ctx else { return 0 }
            let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
            return box.isCancelled() ? 1 : 0
        }

        let progressCFn: yfl4_progress_fn = { count, cpath, ctx in
            guard let ctx else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
            let path = cpath.map { String(cString: $0) } ?? ""
            box.onProgress(count, path)
        }

        let totalWork = max(1, phase1Roots.count + phase2Roots.count)
        var doneWork = 0

        func runRoot(_ root: String, phase: Int) {
            if isCancelled() {
                wasCancelled = true
                return
            }
            if newlyCompletedRoots.contains(root) && resume {
                finishedExcluded.append(root)
                doneWork += 1
                return
            }

            let baseDoneCount = cumulativeCount
            let box = CallbackBox(
                isCancelled: isCancelled,
                onProgress: { [useStaging] count, curPath in
                    if useStaging { return }
                    let frac = min(0.96, max(0.02, Double(doneWork) / Double(totalWork) + 0.15 / Double(totalWork)))
                    onProgress(LocalCrawlProgress(
                        phase: phase,
                        scannedCount: baseDoneCount + Int(count),
                        progress: frac,
                        currentPath: curPath,
                        isCompleted: false
                    ))
                }
            )
            let boxPtr = Unmanaged.passUnretained(box).toOpaque()

            var rawBuf = YFL4RawBuffer()
            let exC = finishedExcluded.map { strdup($0) }
            defer { exC.forEach { if let p = $0 { free(p) } } }

            let rc: Int32 = withExtendedLifetime(box) {
                exC.withUnsafeBufferPointer { exBuf in
                    let constPtr = exBuf.baseAddress.map { UnsafePointer<UnsafePointer<CChar>?>(OpaquePointer($0)) }
                    return root.withCString { cRoot in
                        yuan_yfl4_crawl_root(
                            cRoot,
                            showHidden ? 1 : 0,
                            0, // auto CPU workers (min(6, max(2, cores)))
                            constPtr,
                            exBuf.count,
                            cancelCFn,
                            progressCFn,
                            boxPtr,
                            &rawBuf
                        )
                    }
                }
            }

            let cancelledThisRoot = (rawBuf.wasCancelled != 0) || isCancelled()
            if rc == 0, let snap = YFL4Snapshot.adopt(buffer: rawBuf) {
                crawledSnaps.append(snap)
                cumulativeCount += snap.entryCount
                if !cancelledThisRoot {
                    newlyCompletedRoots.insert(root)
                    finishedExcluded.append(root)
                }
            } else {
                yuan_yfl4_free_buffer(&rawBuf)
            }

            doneWork += 1
            if cancelledThisRoot {
                wasCancelled = true
            }

            if !useStaging {
                let frac = min(0.98, max(0.02, Double(doneWork) / Double(totalWork)))
                onProgress(LocalCrawlProgress(
                    phase: phase,
                    scannedCount: cumulativeCount,
                    progress: frac,
                    currentPath: root,
                    isCompleted: false
                ))
            }
        }

        for r in phase1Roots {
            runRoot(r, phase: 1)
            if wasCancelled || isCancelled() {
                wasCancelled = true
                break
            }
        }

        if !wasCancelled && !isCancelled() {
            for r in phase2Roots {
                runRoot(r, phase: 2)
                if wasCancelled || isCancelled() {
                    wasCancelled = true
                    break
                }
            }
        }

        let completed = !wasCancelled && !isCancelled()
        let now = Date().timeIntervalSince1970
        let finalSnap: YFL4Snapshot?
        if crawledSnaps.count == 1 {
            if crawledSnaps[0].isCompleted == completed {
                finalSnap = crawledSnaps[0]
            } else {
                finalSnap = Self.mergeSnapshots(crawledSnaps, showHidden: showHidden, isCompleted: completed, updatedAt: now)
            }
        } else if crawledSnaps.count > 1 {
            finalSnap = Self.mergeSnapshots(crawledSnaps, showHidden: showHidden, isCompleted: completed, updatedAt: now)
        } else {
            finalSnap = nil
        }

        let finalCount: Int
        var pathsToReplay: [String] = []
        if useStaging {
            if completed, let finalSnap {
                lock.lock()
                baseSnapshot = finalSnap
                delta = DeltaOverlay()
                completedRoots = newlyCompletedRoots
                lastShowHiddenFlag = showHidden
                isCompletedFlag = true
                updatedAtValue = now
                isDirty = true
                mutationGeneration &+= 1
                finalCount = effectiveEntryCountLocked()
                lock.unlock()
                saveToDiskAsync(debouncedSeconds: 0.4)
            } else {
                lock.lock()
                finalCount = effectiveEntryCountLocked()
                lock.unlock()
            }
        } else {
            lock.lock()
            isActiveNonStagingCrawl = false
            pathsToReplay = Array(crawlTouchedPaths)
            crawlTouchedPaths.removeAll()
            if let finalSnap {
                baseSnapshot = finalSnap
                delta = DeltaOverlay()
            }
            completedRoots = newlyCompletedRoots
            lastShowHiddenFlag = showHidden
            isCompletedFlag = completed
            updatedAtValue = now
            isDirty = (finalSnap != nil)
            mutationGeneration &+= 1
            finalCount = effectiveEntryCountLocked()
            lock.unlock()
            if !pathsToReplay.isEmpty {
                _ = applyFilesystemChanges(paths: pathsToReplay, showHidden: showHidden)
            }
            if finalCount > 0 {
                saveToDiskAsync(debouncedSeconds: 0.4)
            }
        }

        postDidChange()
        onProgress(LocalCrawlProgress(
            phase: completed ? 0 : 3,
            scannedCount: finalCount,
            progress: completed ? 1.0 : min(0.98, max(0.05, Double(doneWork) / Double(totalWork))),
            currentPath: "",
            isCompleted: completed
        ))
    }

    private static func defaultWholeMacRoots(fm: FileManager) -> [String] {
        var roots: [String] = []
        let home = canonicalRootPath(NSHomeDirectory())
        if fm.fileExists(atPath: home) {
            roots.append(home)
        }
        if fm.fileExists(atPath: "/Applications") {
            roots.append("/Applications")
        }
        if fm.fileExists(atPath: "/Users/Shared") {
            roots.append("/Users/Shared")
        }
        let skipVolNames: Set<String> = ["Recovery", "Preboot", "VM", "Update", ".timemachine", "iSCPreboot", "Hardware", "xarts"]
        if let vols = try? fm.contentsOfDirectory(atPath: "/Volumes") {
            for name in vols.sorted() {
                if name.hasPrefix(".") || skipVolNames.contains(name) { continue }
                let volPath = "/Volumes/\(name)"
                var st = stat()
                guard lstat(volPath, &st) == 0 else { continue }
                // Skip symlinks pointing to "/" (e.g. "Macintosh HD -> /").
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    let resolved = URL(fileURLWithPath: volPath).resolvingSymlinksInPath().path
                    if resolved == "/" { continue }
                }
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    roots.append(volPath)
                }
            }
        }
        return roots
    }

    // MARK: - High-Speed C Arena + Delta Overlay Search

    public func search(
        query: String,
        preferredRoot: String?,
        showHidden: Bool,
        includeSpotlight: Bool = true,
        limit: Int = 250
    ) -> [LocalSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preparedQuery = FuzzyMatcher.prepare(trimmed) else { return [] }

        let normPref: String?
        let prefPrefix: String?
        let resolvedPref: String?
        let resolvedPrefPrefix: String?
        if let preferredRoot {
            let p = Self.normalizePath(URL(fileURLWithPath: preferredRoot).standardizedFileURL.path)
            normPref = p
            prefPrefix = (p == "/") ? "/" : p + "/"
            let rp = Self.canonicalRootPath(preferredRoot)
            resolvedPref = rp
            resolvedPrefPrefix = (rp == "/") ? "/" : rp + "/"
        } else {
            normPref = nil
            prefPrefix = nil
            resolvedPref = nil
            resolvedPrefPrefix = nil
        }

        func isInPreferred(_ path: String) -> Bool {
            if let normPref, let prefPrefix, path == normPref || path.hasPrefix(prefPrefix) { return true }
            if let resolvedPref, let resolvedPrefPrefix, path == resolvedPref || path.hasPrefix(resolvedPrefPrefix) { return true }
            return false
        }

        lock.lock()
        let snapshot = baseSnapshot
        let overlay = delta
        let indexReady = isCompletedFlag
        lock.unlock()

        let queryLower = trimmed.lowercased()
        let tokens = queryLower.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }

        var mergedByPath: [String: LocalSearchHit] = [:]
        let tokenIsAlpha: [UInt8] = tokens.map { tok in
            tok.utf8.contains { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) } ? 1 : 0
        }
        let anyASCIIAlpha = tokenIsAlpha.contains(1)

        // 1. Contiguous C scan over mmap/arena YFL4 blob (< 5 ms for 500k entries).
        if let snapshot {
            let cTokens = tokens.map { strdup($0) }
            let tokenLens = tokens.map { $0.utf8.count }
            defer { cTokens.forEach { if let p = $0 { free(p) } } }

            let maxDirect = max(limit * 2, 500)
            var directHits = [YFL4SearchHit](repeating: YFL4SearchHit(), count: maxDirect)
            let maxPyCandidates = anyASCIIAlpha ? min(snapshot.entryCount, 200_000) : 0
            var pyCandidates = [UInt32](repeating: 0, count: maxPyCandidates)
            var pyCount: Int = 0

            let cPref = resolvedPref ?? normPref ?? ""
            let directCount: Int = withExtendedLifetime(snapshot) {
                cTokens.withUnsafeBufferPointer { tokBuf in
                    let tokPtr = tokBuf.baseAddress.map { UnsafePointer<UnsafePointer<CChar>?>(OpaquePointer($0)) }
                    return tokenLens.withUnsafeBufferPointer { lenBuf in
                        tokenIsAlpha.withUnsafeBufferPointer { alphaBuf in
                            cPref.withCString { prefPtr in
                                directHits.withUnsafeMutableBufferPointer { hitBuf in
                                    pyCandidates.withUnsafeMutableBufferPointer { pyBuf in
                                        yuan_yfl4_search(
                                            snapshot.rawPointer,
                                            snapshot.byteLength,
                                            tokPtr,
                                            lenBuf.baseAddress,
                                            alphaBuf.baseAddress,
                                            tokens.count,
                                            cPref.isEmpty ? nil : prefPtr,
                                            cPref.utf8.count,
                                            showHidden ? 1 : 0,
                                            hitBuf.baseAddress,
                                            hitBuf.count,
                                            maxPyCandidates > 0 ? pyBuf.baseAddress : nil,
                                            maxPyCandidates,
                                            &pyCount
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            for i in 0..<directCount {
                let h = directHits[i]
                let e = snapshot.entry(at: h.entryIdx)
                let parentPath = snapshot.dirPath(at: e.parentIdx)
                let name = snapshot.entryName(for: e)
                let fullPath = (parentPath == "/") ? "/\(name)" : "\(parentPath)/\(name)"
                if overlay.isRemoved(fullPath: fullPath, parentPath: parentPath) { continue }
                let isDir = (e.flags & UInt8(YFL4_FLAG_IS_DIR)) != 0
                let inPref = isInPreferred(fullPath)
                let finalScore: Int
                if tokens.count > 8 {
                    guard let verifiedScore = FuzzyMatcher.score(prepared: preparedQuery, name: name, path: fullPath) else { continue }
                    finalScore = verifiedScore
                } else {
                    finalScore = FuzzyMatcher.score(prepared: preparedQuery, name: name, path: fullPath) ?? Int(h.score)
                }
                mergedByPath[fullPath] = LocalSearchHit(
                    path: fullPath,
                    name: name,
                    parentPath: parentPath,
                    isDirectory: isDir,
                    inPreferredRoot: inPref,
                    fromSpotlight: false,
                    score: finalScore
                )
            }

            // Lazy Pinyin evaluation on non-ASCII entries & directories.
            if anyASCIIAlpha && pyCount > 0 {
                var dirPyCache: [UInt32: (full: String, initials: String)] = [:]
                for i in 0..<pyCount {
                    let eIdx = pyCandidates[i]
                    let e = snapshot.entry(at: eIdx)
                    let parentPath = snapshot.dirPath(at: e.parentIdx)
                    let name = snapshot.entryName(for: e)
                    let fullPath = (parentPath == "/") ? "/\(name)" : "\(parentPath)/\(name)"
                    if overlay.isRemoved(fullPath: fullPath, parentPath: parentPath) { continue }
                    if mergedByPath[fullPath] != nil { continue }

                    let dPy: (full: String, initials: String)
                    if let cached = dirPyCache[e.parentIdx] {
                        dPy = cached
                    } else if parentPath.utf8.contains(where: { $0 >= 0x80 }) {
                        let k = FuzzyMatcher.pinyinKeys(for: parentPath)
                        dirPyCache[e.parentIdx] = k
                        dPy = k
                    } else {
                        dPy = (full: "", initials: "")
                        dirPyCache[e.parentIdx] = dPy
                    }

                    let hasNonASCII = (e.flags & UInt8(YFL4_FLAG_NON_ASCII)) != 0
                    let py: (full: String, initials: String) = hasNonASCII ? FuzzyMatcher.pinyinKeys(for: name) : (full: "", initials: "")
                    guard let s = FuzzyMatcher.score(
                        prepared: preparedQuery,
                        name: name,
                        path: fullPath,
                        pinyinFull: py.full,
                        pinyinInitials: py.initials,
                        pathPinyinFull: dPy.full + py.full,
                        pathPinyinInitials: dPy.initials + py.initials
                    ) else { continue }
                    let isDir = (e.flags & UInt8(YFL4_FLAG_IS_DIR)) != 0
                    let inPref = isInPreferred(fullPath)
                    mergedByPath[fullPath] = LocalSearchHit(
                        path: fullPath,
                        name: name,
                        parentPath: parentPath,
                        isDirectory: isDir,
                        inPreferredRoot: inPref,
                        fromSpotlight: false,
                        score: s
                    )
                }
            }
        }

        // 2. Score tiny O(1) delta overlay entries.
        if !overlay.addedByDir.isEmpty {
            for (parentPath, map) in overlay.addedByDir {
                if !showHidden && Self.isHiddenPath(parentPath) { continue }
                let dirNeedsPy = anyASCIIAlpha && parentPath.utf8.contains(where: { $0 >= 0x80 })
                let dPy: (full: String, initials: String) = dirNeedsPy ? FuzzyMatcher.pinyinKeys(for: parentPath) : (full: "", initials: "")
                for (name, info) in map {
                    if !showHidden && info.isHidden { continue }
                    let fullPath = (parentPath == "/") ? "/\(name)" : "\(parentPath)/\(name)"
                    let hasNonASCII = name.utf8.contains(where: { $0 >= 0x80 })
                    let py: (full: String, initials: String) = (anyASCIIAlpha && hasNonASCII) ? FuzzyMatcher.pinyinKeys(for: name) : (full: "", initials: "")
                    guard let s = FuzzyMatcher.score(
                        prepared: preparedQuery,
                        name: name,
                        path: fullPath,
                        pinyinFull: py.full,
                        pinyinInitials: py.initials,
                        pathPinyinFull: dPy.full + py.full,
                        pathPinyinInitials: dPy.initials + py.initials
                    ) else { continue }
                    let inPref = isInPreferred(fullPath)
                    mergedByPath[fullPath] = LocalSearchHit(
                        path: fullPath,
                        name: name,
                        parentPath: parentPath,
                        isDirectory: info.isDirectory,
                        inPreferredRoot: inPref,
                        fromSpotlight: false,
                        score: s
                    )
                }
            }
        }

        // 3. Optional macOS Spotlight fallback when cache is empty or sparse.
        let needSpotlight = includeSpotlight && (snapshot == nil || (!indexReady && mergedByPath.count < 25) || mergedByPath.count < 15)
        if needSpotlight {
            let spotHits = Self.spotlightSearch(
                query: trimmed,
                showHidden: showHidden,
                limit: limit,
                allowSubsequence: mergedByPath.isEmpty
            )
            for h in spotHits {
                let inPref = isInPreferred(h.path)
                let adjusted = LocalSearchHit(
                    path: h.path,
                    name: h.name,
                    parentPath: h.parentPath,
                    isDirectory: h.isDirectory,
                    inPreferredRoot: inPref,
                    fromSpotlight: true,
                    score: h.score
                )
                if let existing = mergedByPath[h.path] {
                    if adjusted.score > existing.score {
                        mergedByPath[h.path] = adjusted
                    }
                } else {
                    mergedByPath[h.path] = adjusted
                }
            }
        }

        var sorted = Array(mergedByPath.values)
        sorted.sort { lhs, rhs in
            if lhs.inPreferredRoot != rhs.inPreferredRoot { return lhs.inPreferredRoot }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let targetLimit = max(1, limit)
        if storageURL != nil {
            var verified: [LocalSearchHit] = []
            verified.reserveCapacity(min(targetLimit, sorted.count))
            for hit in sorted {
                if Darwin.access(hit.path, F_OK) == 0 {
                    verified.append(hit)
                    if verified.count >= targetLimit { break }
                }
            }
            return verified
        }
        return Array(sorted.prefix(targetLimit))
    }

    // MARK: - Spotlight Fallback

    public static func spotlightSearch(query: String, showHidden: Bool, limit: Int = 250, allowSubsequence: Bool = true) -> [LocalSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preparedQuery = FuzzyMatcher.prepare(trimmed) else { return [] }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }

        var rawHits = runMDQuery(tokens: tokens, useSubsequenceWildcard: false, maxCount: max(120, limit))
        if allowSubsequence && rawHits.isEmpty && tokens.count == 1 && tokens[0].count >= 2 && tokens[0].count <= 5 {
            let subHits = runMDQuery(tokens: tokens, useSubsequenceWildcard: true, maxCount: min(100, limit))
            var seen = Set(rawHits)
            for p in subHits where seen.insert(p).inserted {
                rawHits.append(p)
            }
        }

        var results: [LocalSearchHit] = []
        results.reserveCapacity(min(rawHits.count, limit))
        for path in rawHits {
            let (parent, name) = splitParentAndName(path)
            if name.isEmpty { continue }
            if !showHidden && isHiddenPath(path) { continue }
            guard let s = FuzzyMatcher.score(prepared: preparedQuery, name: name, path: path) else { continue }
            var st = stat()
            let isDir = (lstat(path, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFDIR)
            results.append(LocalSearchHit(
                path: path,
                name: name,
                parentPath: parent,
                isDirectory: isDir,
                inPreferredRoot: false,
                fromSpotlight: true,
                score: s
            ))
        }
        return results
    }

    private static func runMDQuery(tokens: [String], useSubsequenceWildcard: Bool, maxCount: Int) -> [String] {
        let predicates: [String] = tokens.map { tok in
            let pattern: String
            if useSubsequenceWildcard {
                let chars = tok.map { escapeMDQueryChar($0) }
                pattern = "*" + chars.joined(separator: "*") + "*"
            } else {
                let escaped = tok.map { escapeMDQueryChar($0) }.joined()
                pattern = "*\(escaped)*"
            }
            return "kMDItemFSName == \"\(pattern)\"cd"
        }
        let queryString = predicates.joined(separator: " && ")
        guard let mdq = MDQueryCreate(kCFAllocatorDefault, queryString as CFString, nil, nil) else {
            return []
        }
        MDQuerySetMaxCount(mdq, maxCount)
        let ok = MDQueryExecute(mdq, CFOptionFlags(kMDQuerySynchronous.rawValue))
        guard ok else { return [] }
        let count = MDQueryGetResultCount(mdq)
        guard count > 0 else { return [] }

        var paths: [String] = []
        paths.reserveCapacity(count)
        for i in 0..<count {
            guard let rawItem = MDQueryGetResultAtIndex(mdq, i) else { continue }
            let mdItem = unsafeBitCast(rawItem, to: MDItem.self)
            if let pathCF = MDItemCopyAttribute(mdItem, kMDItemPath) as? String {
                paths.append(pathCF)
            }
        }
        return paths
    }

    private static func escapeMDQueryChar(_ ch: Character) -> String {
        switch ch {
        case "\\": return "\\\\"
        case "\"": return "\\\""
        case "*": return "\\*"
        case "?": return "\\?"
        default: return String(ch)
        }
    }

    // MARK: - YFL4 Binary Builders & Merge Helpers

    private static func mergeSnapshots(
        _ snaps: [YFL4Snapshot],
        showHidden: Bool,
        isCompleted: Bool,
        updatedAt: TimeInterval
    ) -> YFL4Snapshot? {
        guard !snaps.isEmpty else { return nil }
        let ptrs: [UnsafePointer<UInt8>?] = snaps.map { Optional($0.rawPointer) }
        let sizes: [Int] = snaps.map { $0.byteLength }
        var out = YFL4RawBuffer()
        let rc = withExtendedLifetime(snaps) {
            ptrs.withUnsafeBufferPointer { pBuf in
                sizes.withUnsafeBufferPointer { sBuf in
                    yuan_yfl4_merge_blobs(
                        pBuf.baseAddress,
                        sBuf.baseAddress,
                        snaps.count,
                        showHidden ? 1 : 0,
                        isCompleted ? 1 : 0,
                        updatedAt,
                        &out
                    )
                }
            }
        }
        guard rc == 0 else {
            yuan_yfl4_free_buffer(&out)
            return nil
        }
        return YFL4Snapshot.adopt(buffer: out)
    }

    private static func compactToBuffer(
        base: YFL4Snapshot?,
        overlay: DeltaOverlay,
        showHidden: Bool,
        isCompleted: Bool,
        updatedAt: TimeInterval
    ) -> YFL4RawBuffer? {
        var dirPaths: [String] = []
        var dirIndex: [String: UInt32] = [:]
        var entries: [YFL4Entry] = []
        var nameArena = Data()

        func internDir(_ path: String) -> UInt32 {
            if let existing = dirIndex[path] { return existing }
            let idx = UInt32(dirPaths.count)
            dirPaths.append(path)
            dirIndex[path] = idx
            return idx
        }

        func appendEntry(parent: String, name: String, flags: UInt8) {
            let utf8 = name.utf8
            let nLen = utf8.count
            guard nLen > 0 && nLen <= Int(UInt16.max) else { return }
            guard nameArena.count + nLen < Int(UInt32.max) else { return }
            let pIdx = internDir(parent)
            let off = UInt32(nameArena.count)
            nameArena.append(contentsOf: utf8)
            entries.append(YFL4Entry(parentIdx: pIdx, nameOff: off, nameLen: UInt16(nLen), flags: flags, reserved: 0))
        }

        if let base {
            entries.reserveCapacity(base.entryCount + 128)
            for i in 0..<base.entryCount {
                let e = base.entry(at: UInt32(i))
                let parentPath = base.dirPath(at: e.parentIdx)
                let name = base.entryName(for: e)
                let fullPath = (parentPath == "/") ? "/\(name)" : "\(parentPath)/\(name)"
                if overlay.isRemoved(fullPath: fullPath, parentPath: parentPath) { continue }
                appendEntry(parent: parentPath, name: name, flags: e.flags)
            }
        }

        for (parentPath, map) in overlay.addedByDir {
            for (name, info) in map {
                var flags: UInt8 = 0
                if info.isDirectory { flags |= UInt8(YFL4_FLAG_IS_DIR) }
                if info.isHidden { flags |= UInt8(YFL4_FLAG_IS_HIDDEN) }
                if name.utf8.contains(where: { $0 >= 0x80 }) { flags |= UInt8(YFL4_FLAG_NON_ASCII) }
                appendEntry(parent: parentPath, name: name, flags: flags)
            }
        }

        return packYFL4Buffer(
            dirPaths: dirPaths,
            entries: entries,
            nameArena: nameArena,
            showHidden: showHidden,
            isCompleted: isCompleted,
            updatedAt: updatedAt
        )
    }

    private static func buildSingleDirYFL4(
        parentPath: String,
        names: [String],
        isDirectory: Bool,
        showHidden: Bool,
        isCompleted: Bool,
        updatedAt: TimeInterval
    ) -> YFL4Snapshot? {
        var entries: [YFL4Entry] = []
        entries.reserveCapacity(names.count)
        var nameArena = Data()
        nameArena.reserveCapacity(names.count * 16)
        for name in names {
            let utf8 = name.utf8
            let nLen = utf8.count
            guard nLen > 0 && nLen <= Int(UInt16.max) else { continue }
            var flags: UInt8 = isDirectory ? UInt8(YFL4_FLAG_IS_DIR) : 0
            if name.hasPrefix(".") { flags |= UInt8(YFL4_FLAG_IS_HIDDEN) }
            if utf8.contains(where: { $0 >= 0x80 }) { flags |= UInt8(YFL4_FLAG_NON_ASCII) }
            let off = UInt32(nameArena.count)
            nameArena.append(contentsOf: utf8)
            entries.append(YFL4Entry(parentIdx: 0, nameOff: off, nameLen: UInt16(nLen), flags: flags, reserved: 0))
        }
        guard let buf = packYFL4Buffer(
            dirPaths: [parentPath],
            entries: entries,
            nameArena: nameArena,
            showHidden: showHidden,
            isCompleted: isCompleted,
            updatedAt: updatedAt
        ) else { return nil }
        return YFL4Snapshot.adopt(buffer: buf)
    }

    private static func packYFL4Buffer(
        dirPaths: [String],
        entries: [YFL4Entry],
        nameArena: Data,
        showHidden: Bool,
        isCompleted: Bool,
        updatedAt: TimeInterval
    ) -> YFL4RawBuffer? {
        @inline(__always) func align8(_ v: Int) -> Int { (v + 7) & ~7 }

        var dirOffsets: [UInt64] = []
        dirOffsets.reserveCapacity(dirPaths.count + 1)
        var dirArena = Data()
        dirArena.reserveCapacity(dirPaths.count * 32)
        for d in dirPaths {
            dirOffsets.append(UInt64(dirArena.count))
            dirArena.append(contentsOf: d.utf8)
        }
        dirOffsets.append(UInt64(dirArena.count))

        let hdrSize = MemoryLayout<YFL4Header>.stride
        let dirOffsetsOff = align8(hdrSize)
        let dirOffsetsBytes = dirOffsets.count * MemoryLayout<UInt64>.stride
        let dirArenaOff = align8(dirOffsetsOff + dirOffsetsBytes)
        let entriesOff = align8(dirArenaOff + dirArena.count)
        let entriesBytes = entries.count * MemoryLayout<YFL4Entry>.stride
        let nameArenaOff = align8(entriesOff + entriesBytes)
        let totalSize = align8(nameArenaOff + nameArena.count)

        guard let rawMem = calloc(1, totalSize) else { return nil }
        let bytes = rawMem.assumingMemoryBound(to: UInt8.self)

        var hdr = YFL4Header()
        hdr.magic = UInt32(YFL4_MAGIC)
        hdr.version = UInt32(YFL4_VERSION)
        hdr.flags = (showHidden ? UInt32(YFL4_HDR_FLAG_SHOW_HIDDEN) : 0) |
                    (isCompleted ? UInt32(YFL4_HDR_FLAG_COMPLETED) : 0)
        hdr.lastUpdatedAt = updatedAt
        hdr.dirCount = UInt32(dirPaths.count)
        hdr.entryCount = UInt32(entries.count)
        hdr.dirOffsetsOff = UInt64(dirOffsetsOff)
        hdr.dirArenaOff = UInt64(dirArenaOff)
        hdr.dirArenaLen = UInt64(dirArena.count)
        hdr.entriesOff = UInt64(entriesOff)
        hdr.nameArenaOff = UInt64(nameArenaOff)
        hdr.nameArenaLen = UInt64(nameArena.count)
        hdr.totalFileSize = UInt64(totalSize)

        memcpy(bytes, &hdr, hdrSize)
        dirOffsets.withUnsafeBytes { if let p = $0.baseAddress, $0.count > 0 { memcpy(bytes.advanced(by: dirOffsetsOff), p, $0.count) } }
        dirArena.withUnsafeBytes { if let p = $0.baseAddress, $0.count > 0 { memcpy(bytes.advanced(by: dirArenaOff), p, $0.count) } }
        entries.withUnsafeBytes { if let p = $0.baseAddress, $0.count > 0 { memcpy(bytes.advanced(by: entriesOff), p, $0.count) } }
        nameArena.withUnsafeBytes { if let p = $0.baseAddress, $0.count > 0 { memcpy(bytes.advanced(by: nameArenaOff), p, $0.count) } }

        return YFL4RawBuffer(data: bytes, size: totalSize, dirCount: UInt32(dirPaths.count), entryCount: UInt32(entries.count), wasCancelled: 0)
    }

    // MARK: - Path Utilities

    private static func isHiddenPath(_ path: String) -> Bool {
        for comp in path.split(separator: "/") {
            if comp.hasPrefix(".") { return true }
        }
        return false
    }

    private static func normalizePath(_ rawPath: String) -> String {
        if rawPath.count > 1 && rawPath.hasSuffix("/") {
            return String(rawPath.dropLast())
        }
        return rawPath
    }

    private static func canonicalRootPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        return normalizePath(url.path)
    }

    private static func splitParentAndName(_ normPath: String) -> (parent: String, name: String) {
        guard let slash = normPath.lastIndex(of: "/") else {
            return ("/", normPath)
        }
        let name = String(normPath[normPath.index(after: slash)...])
        if slash == normPath.startIndex {
            return ("/", name)
        }
        return (String(normPath[..<slash]), name)
    }
}
