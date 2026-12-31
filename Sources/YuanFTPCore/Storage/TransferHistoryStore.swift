import Foundation

/// Persists transfer queue history and communication logs locally under
/// `~/Library/Application Support/YuanFTP/` so history survives restarts until manually cleared.
public final class TransferHistoryStore: @unchecked Sendable {
    public static let shared = TransferHistoryStore()
    public static let maxTransfers = 500
    public static let maxLogs = 1500

    private let transfersURL: URL
    private let logsURL: URL
    private let lock = NSLock()

    public init(directoryURL: URL? = nil) {
        let dir: URL
        if let directoryURL {
            dir = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.transfersURL = dir.appendingPathComponent("transfers_history.json")
        self.logsURL = dir.appendingPathComponent("logs_history.json")
    }

    public func loadTransfers() -> [TransferTask] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: transfersURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var list = try? decoder.decode([TransferTask].self, from: data) else { return [] }
        // Any task that was queued/running when the app exited becomes cancelled on relaunch so it can be retried cleanly.
        for idx in list.indices {
            if list[idx].status == .queued || list[idx].status == .running {
                list[idx].status = .cancelled
                list[idx].bytesPerSecond = 0
            }
        }
        return list
    }

    public func saveTransfers(_ tasks: [TransferTask]) {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = Array(tasks.prefix(Self.maxTransfers))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(trimmed) else { return }
        let dir = transfersURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: transfersURL, options: .atomic)
    }

    public func clearTransfers() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: transfersURL)
    }

    public func loadLogs() -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: logsURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([LogEntry].self, from: data)) ?? []
    }

    public func saveLogs(_ logs: [LogEntry]) {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = Array(logs.suffix(Self.maxLogs))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(trimmed) else { return }
        let dir = logsURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: logsURL, options: .atomic)
    }

    public func clearLogs() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: logsURL)
    }
}
