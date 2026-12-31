import Foundation

/// Coordinates concurrent segmented multi-endpoint downloads across independent worker connections.
/// Keeps the main browsing connection completely idle and falls back cleanly on unsupported servers.
public enum MultiEndpointDownloader {
    public static func computeSegments(
        totalSize: Int64,
        endpointCount: Int,
        minBytesPerSegment: Int64 = 256 * 1024
    ) -> [(start: Int64, length: Int64)] {
        guard totalSize > 0 else { return [] }
        let safeMin = max(1, minBytesPerSegment)
        guard totalSize >= safeMin * 2 else { return [] }

        let desired = max(2, min(8, endpointCount))
        let maxPossible = Int(min(Int64(desired), totalSize / safeMin))
        guard maxPossible >= 2 else { return [] }

        let base = totalSize / Int64(maxPossible)
        var segments: [(start: Int64, length: Int64)] = []
        segments.reserveCapacity(maxPossible)
        var offset: Int64 = 0
        for i in 0..<maxPossible {
            let len = (i == maxPossible - 1) ? (totalSize - offset) : base
            segments.append((start: offset, length: len))
            offset += len
        }
        return segments
    }

    private final class ProgressAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var perSegment: [Int64]
        private let totalBytes: Int64
        private let callback: ProgressCallback

        init(segmentCount: Int, totalBytes: Int64, callback: @escaping ProgressCallback) {
            self.perSegment = Array(repeating: 0, count: segmentCount)
            self.totalBytes = totalBytes
            self.callback = callback
        }

        func update(segmentIndex: Int, bytesDone: Int64) {
            lock.lock()
            perSegment[segmentIndex] = bytesDone
            let sum = perSegment.reduce(0, +)
            lock.unlock()
            callback(sum, totalBytes)
        }
    }

    public static func download(
        profile: ConnectionProfile,
        secret: String,
        timeoutSeconds: Int,
        workerSeed: RemoteWorkerSeed? = nil,
        item: RemoteItem,
        to localURL: URL,
        endpointCount: Int,
        minBytesPerSegment: Int64 = 256 * 1024,
        maxAllowedEndpoints: Int? = nil,
        onSessionLimitHit: (@Sendable (Int) async -> Void)? = nil,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> (bytesReceived: Int64, usedEndpoints: Int) {
        let cappedEndpoints = maxAllowedEndpoints.map { min(endpointCount, $0) } ?? endpointCount
        guard cappedEndpoints >= 1 else {
            throw YuanFTPError.protocolError(421, "当前服务器并发连接已满")
        }

        let dir = localURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let stagingURL = localURL.appendingPathExtension("yuanpart-\(UUID().uuidString.prefix(6))")
        fm.createFile(atPath: stagingURL.path, contents: nil)
        guard let preAlloc = try? FileHandle(forWritingTo: stagingURL) else {
            try? fm.removeItem(at: stagingURL)
            throw YuanFTPError.ioError("无法创建多端点临时文件")
        }
        do {
            try preAlloc.truncate(atOffset: UInt64(max(0, item.size)))
            try preAlloc.close()
        } catch {
            try? preAlloc.close()
            try? fm.removeItem(at: stagingURL)
            throw error
        }

        // Connect workers sequentially so hitting a server session limit (e.g. 2 sessions/IP)
        // degrades gracefully to 1 dedicated worker instead of failing the entire transfer.
        let desiredCount = cappedEndpoints == 1 ? 1 : max(2, min(8, cappedEndpoints))
        var connectedWorkers: [any RemoteClient] = []
        var firstConnectError: Error?
        for idx in 0..<desiredCount {
            if Task.isCancelled {
                for w in connectedWorkers { await w.disconnect() }
                try? fm.removeItem(at: stagingURL)
                throw CancellationError()
            }
            if idx > 0 {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let worker = RemoteClientFactory.makeClient(profile: profile, timeoutSeconds: timeoutSeconds)
            do {
                _ = try await worker.connectAsWorker(secret: secret, seed: workerSeed) { _, _ in }
                connectedWorkers.append(worker)
            } catch {
                await worker.disconnect()
                if firstConnectError == nil {
                    firstConnectError = error
                }
                if RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                    await onSessionLimitHit?(connectedWorkers.count)
                }
                break
            }
        }

        guard !connectedWorkers.isEmpty else {
            try? fm.removeItem(at: stagingURL)
            throw firstConnectError ?? YuanFTPError.connectionFailed("无法建立多端点下载连接")
        }

        func disconnectAll(_ workers: [any RemoteClient]) async {
            for w in workers {
                await w.disconnect()
            }
        }

        do {
            let totalReceived: Int64
            let usedEndpoints: Int
            let segments = connectedWorkers.count >= 2
                ? computeSegments(
                    totalSize: item.size,
                    endpointCount: connectedWorkers.count,
                    minBytesPerSegment: minBytesPerSegment
                )
                : []

            if segments.count < 2 {
                // Single dedicated worker downloads the full file while keeping the main browsing channel idle.
                let primary = connectedWorkers[0]
                for extra in connectedWorkers.dropFirst() {
                    await extra.disconnect()
                }
                connectedWorkers = [primary]
                log(.info, "已启用独立通道下载：\(item.name)（保持浏览窗口流畅）")
                totalReceived = try await primary.downloadFile(
                    item: item,
                    to: stagingURL,
                    resumeOffset: 0,
                    progress: progress,
                    log: log
                )
                usedEndpoints = 1
                await primary.disconnect()
                connectedWorkers = []
            } else {
                let activeWorkers = Array(connectedWorkers.prefix(segments.count))
                for extra in connectedWorkers.dropFirst(segments.count) {
                    await extra.disconnect()
                }
                connectedWorkers = activeWorkers

                let accumulator = ProgressAccumulator(
                    segmentCount: segments.count,
                    totalBytes: item.size,
                    callback: progress
                )
                log(.info, "启动多端点加速下载：\(item.name)（\(segments.count) 路并发连接）")

                totalReceived = try await withThrowingTaskGroup(of: Int64.self) { group in
                    for (index, pair) in zip(segments, activeWorkers).enumerated() {
                        let (seg, worker) = pair
                        group.addTask {
                            do {
                                let received = try await worker.downloadRange(
                                    item: item,
                                    startOffset: seg.start,
                                    length: seg.length,
                                    to: stagingURL,
                                    writeOffset: seg.start,
                                    progress: { segDone in
                                        accumulator.update(segmentIndex: index, bytesDone: segDone)
                                    },
                                    log: log
                                )
                                await worker.disconnect()
                                return received
                            } catch {
                                await worker.disconnect()
                                throw error
                            }
                        }
                    }
                    var sum: Int64 = 0
                    for try await partBytes in group {
                        sum += partBytes
                    }
                    return sum
                }
                connectedWorkers = []
                usedEndpoints = segments.count
            }

            guard item.size <= 0 || totalReceived == item.size else {
                throw YuanFTPError.ioError("多端点校验字节不一致：收到 \(totalReceived) B，预期 \(item.size) B")
            }

            if fm.fileExists(atPath: localURL.path) {
                _ = try fm.replaceItemAt(localURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: localURL)
            }
            if AppSettings.shared.threadSafePreserveRemoteTimestamp, let mdate = item.modifiedAt {
                TimeCalibrator.applyModificationDate(mdate, toLocalURL: localURL)
            }
            return (totalReceived, usedEndpoints)
        } catch {
            await disconnectAll(connectedWorkers)
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }
}
