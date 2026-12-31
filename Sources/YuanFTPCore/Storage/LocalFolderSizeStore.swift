import Foundation

public struct CachedLocalFolderSize: Codable, Sendable {
    public let sizeBytes: Int64
    public let dirMtime: TimeInterval
    public let updatedAt: TimeInterval

    public init(sizeBytes: Int64, dirMtime: TimeInterval, updatedAt: TimeInterval) {
        self.sizeBytes = sizeBytes
        self.dirMtime = dirMtime
        self.updatedAt = updatedAt
    }
}

/// Persists calculated total byte sizes for local directories keyed by standardized path,
/// invalidated automatically whenever a directory's own modification timestamp changes.
public final class LocalFolderSizeStore: @unchecked Sendable {
    public static let shared = LocalFolderSizeStore()
    private static let maxEntries = 8_000
    private let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.yuanftp.localfoldersize.io", qos: .utility)
    private var entries: [String: CachedLocalFolderSize] = [:]
    private var isDirty = false
    private var mutationGeneration: UInt64 = 0
    private var persistedGeneration: UInt64 = 0

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("local_folder_sizes.json")
        }
        load()
    }

    public func lookup(path: String, currentMtime: Date?) -> (size: Int64, isFresh: Bool)? {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        guard let cached = entries[key] else { return nil }
        let isFresh: Bool
        if let currentMtime {
            isFresh = abs(currentMtime.timeIntervalSince1970 - cached.dirMtime) < 1.0
        } else {
            isFresh = true
        }
        return (cached.sizeBytes, isFresh)
    }

    public func store(size: Int64, forPath path: String, dirMtime: Date?, persist: Bool = true) {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        let now = Date().timeIntervalSince1970
        let entry = CachedLocalFolderSize(
            sizeBytes: max(0, size),
            dirMtime: dirMtime?.timeIntervalSince1970 ?? 0,
            updatedAt: now
        )

        lock.lock()
        entries[key] = entry
        isDirty = true
        mutationGeneration &+= 1
        let gen = mutationGeneration
        if entries.count > Self.maxEntries {
            let dropCount = entries.count - Self.maxEntries + 500
            let oldestKeys = entries
                .sorted { $0.value.updatedAt < $1.value.updatedAt }
                .prefix(dropCount)
                .map(\.key)
            for k in oldestKeys {
                entries.removeValue(forKey: k)
            }
        }
        if persist {
            let snapshot = entries
            let url = fileURL
            isDirty = false
            lock.unlock()
            ioQueue.sync { [weak self] in
                Self.writeIfLatest(snapshot, gen: gen, to: url, store: self)
            }
        } else {
            lock.unlock()
        }
    }

    public func flushAsync() {
        lock.lock()
        guard isDirty else {
            lock.unlock()
            return
        }
        let snapshot = entries
        let gen = mutationGeneration
        isDirty = false
        let url = fileURL
        lock.unlock()

        ioQueue.async { [weak self] in
            Self.writeIfLatest(snapshot, gen: gen, to: url, store: self)
        }
    }

    public func flush() {
        lock.lock()
        let snapshot = entries
        let gen = mutationGeneration
        let shouldWrite = isDirty || persistedGeneration != mutationGeneration
        isDirty = false
        let url = fileURL
        lock.unlock()

        ioQueue.sync { [weak self] in
            guard shouldWrite else { return }
            Self.writeIfLatest(snapshot, gen: gen, to: url, store: self)
        }
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        isDirty = false
        mutationGeneration &+= 1
        let gen = mutationGeneration
        let url = fileURL
        lock.unlock()
        ioQueue.sync { [weak self] in
            self?.lock.lock()
            self?.persistedGeneration = max(self?.persistedGeneration ?? 0, gen)
            self?.lock.unlock()
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func writeIfLatest(
        _ snapshot: [String: CachedLocalFolderSize],
        gen: UInt64,
        to fileURL: URL,
        store: LocalFolderSizeStore?
    ) {
        if let store {
            store.lock.lock()
            if gen < store.persistedGeneration {
                store.lock.unlock()
                return
            }
            store.persistedGeneration = gen
            store.lock.unlock()
        }
        writeEntries(snapshot, to: fileURL)
    }

    /// Recursively computes the total logical size of all regular files inside `url`
    /// without following directory symlinks. Returns `nil` when cancelled.
    public static func calculateDirectorySize(
        at url: URL,
        maxEntries: Int = 200_000,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> Int64? {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return nil
        }

        var total: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            if count % 256 == 0 && isCancelled() {
                return nil
            }
            if count > maxEntries {
                // Do not return a partial byte sum that callers would cache as exact.
                return nil
            }
            guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)) else { continue }
            if vals.isSymbolicLink == true {
                continue
            }
            if vals.isRegularFile == true, let fSize = vals.fileSize {
                total += Int64(fSize)
            }
        }
        if isCancelled() { return nil }
        return total
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: CachedLocalFolderSize].self, from: data) else {
            return
        }
        entries = decoded
    }

    private func saveLocked() {
        let snapshot = entries
        isDirty = false
        let url = fileURL
        Self.writeEntries(snapshot, to: url)
    }

    private static func writeEntries(_ snapshot: [String: CachedLocalFolderSize], to fileURL: URL) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
