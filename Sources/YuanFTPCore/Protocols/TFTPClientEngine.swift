import Foundation
import CShim

/// RFC 1350 + RFC 2347/2348/2349 UDP TFTP client (supports `blksize`, `tsize`, `timeout` negotiation & TID port latching).
public actor TFTPClientEngine: RemoteClient {
    public let profile: ConnectionProfile
    public private(set) var currentPath: String = "/"
    public private(set) var diagnostics = ServerDiagnostics(
        detectedEncoding: .utf8,
        activeEncoding: .utf8,
        isEncodingTentativeASCII: false,
        detectedFormat: .unknown,
        timezoneNote: "TFTP 无目录元数据"
    )

    private let timeoutSeconds: Int
    private let queue = DispatchQueue(label: "com.yuanftp.tftp.io", qos: .userInitiated)
    private var isConnected = false

    private enum Opcode: UInt16 {
        case rrq = 1
        case wrq = 2
        case data = 3
        case ack = 4
        case error = 5
        case oack = 6
    }

    public init(profile: ConnectionProfile, timeoutSeconds: Int = 3) {
        self.profile = profile
        self.timeoutSeconds = max(1, min(10, timeoutSeconds))
    }

    public func connect(secret: String, log: @escaping LogCallback) async throws -> String {
        // Validate host resolves for UDP.
        var addr = sockaddr_storage()
        var addrLen: socklen_t = 0
        var family: Int32 = 0
        let rc = profile.host.withCString { cHost in
            yuan_resolve_udp(cHost, UInt16(clamping: profile.port), &addr, &addrLen, &family)
        }
        guard rc == 0 else {
            throw YuanFTPError.connectionFailed("无法解析 TFTP 服务器地址：\(profile.host)")
        }
        isConnected = true
        currentPath = "/"
        log(.info, "TFTP 就绪（无状态 UDP）：\(profile.host):\(profile.port) · 模式=\(profile.tftpMode.rawValue) · blksize=\(profile.tftpBlockSize)")
        return "/"
    }

    public func disconnect() async {
        isConnected = false
    }

    public func listDirectory(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        // TFTP does not support directory listing by protocol design.
        return DirectoryListingResult(path: "/", items: [], diagnostics: diagnostics)
    }

    public func downloadFile(
        item: RemoteItem,
        to localURL: URL,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        let remoteFile = item.path.hasPrefix("/") ? String(item.path.dropFirst()) : item.path
        return try await getFile(remoteFilename: remoteFile, to: localURL, progress: progress, log: log)
    }

    private static func sameEndpoint(_ a: sockaddr_storage, _ b: sockaddr_storage) -> Bool {
        var sa = a
        var sb = b
        guard sa.ss_family == sb.ss_family else { return false }
        if sa.ss_family == sa_family_t(AF_INET) {
            return withUnsafeBytes(of: &sa) { pa in
                withUnsafeBytes(of: &sb) { pb in
                    let ia = pa.load(as: sockaddr_in.self)
                    let ib = pb.load(as: sockaddr_in.self)
                    return ia.sin_port == ib.sin_port && ia.sin_addr.s_addr == ib.sin_addr.s_addr
                }
            }
        } else if sa.ss_family == sa_family_t(AF_INET6) {
            return withUnsafeBytes(of: &sa) { pa in
                withUnsafeBytes(of: &sb) { pb in
                    var ia = pa.load(as: sockaddr_in6.self)
                    var ib = pb.load(as: sockaddr_in6.self)
                    return ia.sin6_port == ib.sin6_port && memcmp(&ia.sin6_addr, &ib.sin6_addr, 16) == 0
                }
            }
        }
        return false
    }

    /// Waits for UDP readability in 50ms slices so cancellation aborts immediately.
    /// Returns >0 when ready, 0 on timeout, <0 on fatal error.
    private static func waitUDPReadable(fd: Int32, timeoutMs: Int32, flag: CancelFlag) throws -> Int32 {
        var left = max(0, timeoutMs)
        while left > 0 {
            if flag.isCancelled { throw CancellationError() }
            let slice = min(left, 50)
            let pr = yuan_poll_fd(fd, 0, slice)
            if flag.isCancelled { throw CancellationError() }
            if pr > 0 { return pr }
            if pr < 0 {
                if errno == EINTR { continue }
                return pr
            }
            left -= slice
        }
        return 0
    }

    public func getFile(
        remoteFilename: String,
        to localURL: URL,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        guard !remoteFilename.isEmpty else {
            throw YuanFTPError.invalidInput("请输入远端文件名")
        }

        let host = profile.host
        let port = profile.port
        let mode = profile.tftpMode.rawValue
        let configuredBlockSize = profile.tftpBlockSize
        let timeoutSec = self.timeoutSeconds

        let receivedTotal: Int64 = try await runCancellableBlocking(on: queue) { flag in
            var serverAddr = sockaddr_storage()
            var serverLen: socklen_t = 0
            var family: Int32 = 0
            let r = host.withCString { cHost in
                yuan_resolve_udp(cHost, UInt16(clamping: port), &serverAddr, &serverLen, &family)
            }
            guard r == 0 else {
                throw YuanFTPError.connectionFailed("无法解析 TFTP 主机 \(host)")
            }

            let fd = yuan_udp_socket(Int32(timeoutSec * 1000), family == AF_INET6 ? 1 : 0)
            guard fd >= 0 else {
                throw YuanFTPError.connectionFailed("无法创建 UDP Socket")
            }
            defer { Darwin.close(fd) }

            let requestedBlockSize = max(512, min(65464, configuredBlockSize))
            var blockSize = 512
            let request = Self.buildRequestPacket(
                opcode: .rrq,
                filename: remoteFilename,
                mode: mode,
                options: requestedBlockSize > 512 ? [("blksize", "\(requestedBlockSize)"), ("tsize", "0"), ("timeout", "\(timeoutSec)")] : [("tsize", "0")]
            )

            let dir = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: localURL.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: localURL) else {
                throw YuanFTPError.ioError("无法写入本地文件")
            }
            defer { try? handle.close() }

            log(.sent, "TFTP RRQ \(remoteFilename) (\(mode), blksize=\(requestedBlockSize))")

            var peerAddr = serverAddr
            var peerLen = serverLen
            var tidLatched = false
            var allowOACK = true
            var expectedBlock: UInt16 = 1
            var totalExpected: Int64 = 0
            var received: Int64 = 0
            var lastAckPacket = request
            var recvBuf = [UInt8](repeating: 0, count: max(65536, requestedBlockSize + 64))

            func sendPacket(_ pkt: Data, to addr: inout sockaddr_storage, len: socklen_t) throws {
                let sent = pkt.withUnsafeBytes { raw -> Int in
                    withUnsafePointer(to: &addr) { aPtr in
                        aPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            yuan_udp_send(fd, raw.baseAddress, pkt.count, saPtr, len)
                        }
                    }
                }
                if sent < 0 {
                    throw YuanFTPError.ioError("UDP 发送失败：\(String(cString: strerror(errno)))")
                }
            }

            try sendPacket(request, to: &peerAddr, len: peerLen)

            var retries = 0
            let maxRetries = 5
            var retryDeadline = Date().addingTimeInterval(Double(timeoutSec))

            while true {
                if flag.isCancelled { throw CancellationError() }
                let remMs = Int32(max(1, retryDeadline.timeIntervalSinceNow * 1000))
                if retryDeadline.timeIntervalSinceNow <= 0 {
                    retries += 1
                    if retries > maxRetries {
                        throw YuanFTPError.timeout("TFTP 接收超时（重试 \(maxRetries) 次失败）")
                    }
                    try sendPacket(lastAckPacket, to: &peerAddr, len: peerLen)
                    retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                    continue
                }
                let pr = try Self.waitUDPReadable(fd: fd, timeoutMs: remMs, flag: flag)
                if pr == 0 {
                    retries += 1
                    if retries > maxRetries {
                        throw YuanFTPError.timeout("TFTP 接收超时（重试 \(maxRetries) 次失败）")
                    }
                    try sendPacket(lastAckPacket, to: &peerAddr, len: peerLen)
                    retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                    continue
                }
                if pr < 0 {
                    throw YuanFTPError.ioError("UDP 轮询错误：\(String(cString: strerror(errno)))")
                }
                var fromAddr = sockaddr_storage()
                var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = recvBuf.withUnsafeMutableBytes { raw in
                    yuan_udp_recv(fd, raw.baseAddress, raw.count, &fromAddr, &fromLen)
                }
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                        continue
                    }
                    throw YuanFTPError.ioError("UDP 接收错误：\(String(cString: strerror(errno)))")
                }
                guard n >= 4 else { continue }
                if tidLatched && !Self.sameEndpoint(fromAddr, peerAddr) {
                    continue
                }

                let op = (UInt16(recvBuf[0]) << 8) | UInt16(recvBuf[1])
                switch Opcode(rawValue: op) {
                case .oack:
                    if !allowOACK {
                        if tidLatched && expectedBlock == 1 {
                            try sendPacket(lastAckPacket, to: &peerAddr, len: peerLen)
                        }
                        continue
                    }
                    if !tidLatched {
                        peerAddr = fromAddr
                        peerLen = fromLen
                        tidLatched = true
                    }
                    retries = 0
                    allowOACK = false
                    let opts = Self.parseOptions(Array(recvBuf[2..<n]))
                    if let bs = opts["blksize"].flatMap(Int.init), bs >= 8 && bs <= requestedBlockSize {
                        blockSize = bs
                    } else {
                        blockSize = 512
                    }
                    if let ts = opts["tsize"].flatMap(Int64.init), ts > 0 {
                        totalExpected = ts
                    }
                    log(.received, "TFTP OACK (blksize=\(blockSize), tsize=\(totalExpected))")
                    let ack0 = Self.buildAckPacket(block: 0)
                    lastAckPacket = ack0
                    try sendPacket(ack0, to: &peerAddr, len: peerLen)
                    retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                    progress(0, totalExpected)

                case .data:
                    let block = (UInt16(recvBuf[2]) << 8) | UInt16(recvBuf[3])
                    if block == expectedBlock {
                        if !tidLatched {
                            peerAddr = fromAddr
                            peerLen = fromLen
                            tidLatched = true
                        }
                        retries = 0
                        allowOACK = false
                        let payload = Data(recvBuf[4..<n])
                        if !payload.isEmpty {
                            try handle.write(contentsOf: payload)
                            received += Int64(payload.count)
                        }
                        let ack = Self.buildAckPacket(block: block)
                        lastAckPacket = ack
                        try sendPacket(ack, to: &peerAddr, len: peerLen)
                        expectedBlock &+= 1
                        retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                        progress(received, totalExpected)
                        if payload.count < blockSize {
                            log(.received, "TFTP 下载完成：\(remoteFilename)（\(received) B）")
                            return received
                        }
                    } else if tidLatched && block == expectedBlock &- 1 {
                        retries = 0
                        try sendPacket(lastAckPacket, to: &peerAddr, len: peerLen)
                        retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                    }

                case .error:
                    let errCode = (UInt16(recvBuf[2]) << 8) | UInt16(recvBuf[3])
                    let msgData = Data(recvBuf[4..<n]).prefix { $0 != 0 }
                    let msg = String(data: msgData, encoding: .utf8) ?? "未知错误"
                    throw YuanFTPError.protocolError(Int(errCode), "TFTP 错误：\(msg)")

                default:
                    continue
                }
            }
        }
        return receivedTotal
    }

    public func uploadFile(
        from localURL: URL,
        toRemotePath remotePath: String,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> UploadOutcome {
        let remoteFile = remotePath.hasPrefix("/") ? String(remotePath.dropFirst()) : remotePath
        let bytes = try await putFile(from: localURL, remoteFilename: remoteFile, progress: progress, log: log)
        return UploadOutcome(remotePath: remoteFile, bytesSent: bytes, verifiedByServer: true, verificationNote: "TFTP 全部数据块已 ACK（\(bytes) B）")
    }

    public func putFile(
        from localURL: URL,
        remoteFilename: String,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        guard !remoteFilename.isEmpty else {
            throw YuanFTPError.invalidInput("请输入远端文件名")
        }
        let resolvedLocalURL = localURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedLocalURL.path)
        let totalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let host = profile.host
        let port = profile.port
        let mode = profile.tftpMode.rawValue
        let configuredBlockSize = profile.tftpBlockSize
        let timeoutSec = self.timeoutSeconds

        let sentTotal: Int64 = try await runCancellableBlocking(on: queue) { flag in
            var serverAddr = sockaddr_storage()
            var serverLen: socklen_t = 0
            var family: Int32 = 0
            let r = host.withCString { cHost in
                yuan_resolve_udp(cHost, UInt16(clamping: port), &serverAddr, &serverLen, &family)
            }
            guard r == 0 else {
                throw YuanFTPError.connectionFailed("无法解析 TFTP 主机 \(host)")
            }

            let fd = yuan_udp_socket(Int32(timeoutSec * 1000), family == AF_INET6 ? 1 : 0)
            guard fd >= 0 else {
                throw YuanFTPError.connectionFailed("无法创建 UDP Socket")
            }
            defer { Darwin.close(fd) }

            let requestedBlockSize = max(512, min(65464, configuredBlockSize))
            var blockSize = 512
            let request = Self.buildRequestPacket(
                opcode: .wrq,
                filename: remoteFilename,
                mode: mode,
                options: requestedBlockSize > 512 ? [("blksize", "\(requestedBlockSize)"), ("tsize", "\(totalSize)"), ("timeout", "\(timeoutSec)")] : [("tsize", "\(totalSize)")]
            )

            guard let handle = try? FileHandle(forReadingFrom: resolvedLocalURL) else {
                throw YuanFTPError.ioError("无法读取本地文件")
            }
            defer { try? handle.close() }

            var peerAddr = serverAddr
            var peerLen = serverLen
            var tidLatched = false
            var recvBuf = [UInt8](repeating: 0, count: 4096)

            func sendPacket(_ pkt: Data, to addr: inout sockaddr_storage, len: socklen_t) throws {
                let sent = pkt.withUnsafeBytes { raw -> Int in
                    withUnsafePointer(to: &addr) { aPtr in
                        aPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            yuan_udp_send(fd, raw.baseAddress, pkt.count, saPtr, len)
                        }
                    }
                }
                if sent < 0 {
                    throw YuanFTPError.ioError("UDP 发送失败")
                }
            }

            func waitAckOrOack(expectedBlock: UInt16, allowOACK: Bool, resendPacket: Data) throws -> (isOACK: Bool, options: [String: String]) {
                var retries = 0
                var retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                while true {
                    if flag.isCancelled { throw CancellationError() }
                    let remMs = Int32(max(1, retryDeadline.timeIntervalSinceNow * 1000))
                    if retryDeadline.timeIntervalSinceNow <= 0 {
                        retries += 1
                        if retries > 5 {
                            throw YuanFTPError.timeout("TFTP 等待 ACK 超时")
                        }
                        try sendPacket(resendPacket, to: &peerAddr, len: peerLen)
                        retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                        continue
                    }
                    let pr = try Self.waitUDPReadable(fd: fd, timeoutMs: remMs, flag: flag)
                    if pr == 0 {
                        retries += 1
                        if retries > 5 {
                            throw YuanFTPError.timeout("TFTP 等待 ACK 超时")
                        }
                        try sendPacket(resendPacket, to: &peerAddr, len: peerLen)
                        retryDeadline = Date().addingTimeInterval(Double(timeoutSec))
                        continue
                    }
                    if pr < 0 {
                        throw YuanFTPError.ioError("UDP 轮询失败")
                    }
                    var fromAddr = sockaddr_storage()
                    var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    let n = recvBuf.withUnsafeMutableBytes { raw in
                        yuan_udp_recv(fd, raw.baseAddress, raw.count, &fromAddr, &fromLen)
                    }
                    if n < 0 {
                        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                            continue
                        }
                        throw YuanFTPError.ioError("UDP 接收失败")
                    }
                    guard n >= 4 else { continue }
                    if tidLatched && !Self.sameEndpoint(fromAddr, peerAddr) {
                        continue
                    }
                    let op = (UInt16(recvBuf[0]) << 8) | UInt16(recvBuf[1])
                    if op == Opcode.oack.rawValue {
                        if allowOACK {
                            if !tidLatched {
                                peerAddr = fromAddr
                                peerLen = fromLen
                                tidLatched = true
                            }
                            return (true, Self.parseOptions(Array(recvBuf[2..<n])))
                        } else if tidLatched && expectedBlock == 1 {
                            try sendPacket(resendPacket, to: &peerAddr, len: peerLen)
                        }
                    } else if op == Opcode.ack.rawValue {
                        let b = (UInt16(recvBuf[2]) << 8) | UInt16(recvBuf[3])
                        if b == expectedBlock {
                            if !tidLatched {
                                peerAddr = fromAddr
                                peerLen = fromLen
                                tidLatched = true
                            }
                            return (false, [:])
                        }
                    } else if op == Opcode.error.rawValue {
                        let code = (UInt16(recvBuf[2]) << 8) | UInt16(recvBuf[3])
                        let msgData = Data(recvBuf[4..<n]).prefix { $0 != 0 }
                        let msg = String(data: msgData, encoding: .utf8) ?? "错误"
                        throw YuanFTPError.protocolError(Int(code), "TFTP 错误：\(msg)")
                    }
                }
            }

            log(.sent, "TFTP WRQ \(remoteFilename) (\(totalSize) B, blksize=\(requestedBlockSize))")
            try sendPacket(request, to: &peerAddr, len: peerLen)
            let initResp = try waitAckOrOack(expectedBlock: 0, allowOACK: true, resendPacket: request)
            if initResp.isOACK {
                if let bs = initResp.options["blksize"].flatMap(Int.init), bs >= 8 && bs <= requestedBlockSize {
                    blockSize = bs
                } else {
                    blockSize = 512
                }
                log(.received, "TFTP OACK (blksize=\(blockSize))")
            } else {
                blockSize = 512
            }

            var block: UInt16 = 1
            var sentAcc: Int64 = 0
            progress(0, totalSize)

            while true {
                if flag.isCancelled { throw CancellationError() }
                let chunk = try handle.read(upToCount: blockSize) ?? Data()
                var pkt = Data(capacity: 4 + chunk.count)
                pkt.append(UInt8(Opcode.data.rawValue >> 8))
                pkt.append(UInt8(Opcode.data.rawValue & 0xFF))
                pkt.append(UInt8(block >> 8))
                pkt.append(UInt8(block & 0xFF))
                pkt.append(chunk)

                try sendPacket(pkt, to: &peerAddr, len: peerLen)
                _ = try waitAckOrOack(expectedBlock: block, allowOACK: false, resendPacket: pkt)

                sentAcc += Int64(chunk.count)
                progress(sentAcc, totalSize)
                block &+= 1
                if chunk.count < blockSize {
                    break
                }
            }

            log(.info, "TFTP 上传完成：\(remoteFilename)（\(sentAcc) B）")
            return sentAcc
        }
        return sentTotal
    }

    public func createDirectory(path: String, log: @escaping LogCallback) async throws {
        throw YuanFTPError.notSupported("TFTP 协议不支持创建目录")
    }

    public func deleteItem(item: RemoteItem, log: @escaping LogCallback) async throws {
        throw YuanFTPError.notSupported("TFTP 协议不支持删除文件")
    }

    public func renameItem(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        throw YuanFTPError.notSupported("TFTP 协议不支持重命名文件")
    }

    public func sendRawCommand(_ command: String, log: @escaping LogCallback) async throws -> String {
        throw YuanFTPError.notSupported("TFTP 协议不支持原始控制命令")
    }

    // MARK: - Packet Helpers

    private static func buildRequestPacket(opcode: Opcode, filename: String, mode: String, options: [(String, String)]) -> Data {
        var pkt = Data()
        pkt.append(UInt8(opcode.rawValue >> 8))
        pkt.append(UInt8(opcode.rawValue & 0xFF))
        pkt.append(contentsOf: filename.precomposedStringWithCanonicalMapping.utf8)
        pkt.append(0)
        pkt.append(contentsOf: mode.utf8)
        pkt.append(0)
        for (k, v) in options {
            pkt.append(contentsOf: k.utf8)
            pkt.append(0)
            pkt.append(contentsOf: v.utf8)
            pkt.append(0)
        }
        return pkt
    }

    private static func buildAckPacket(block: UInt16) -> Data {
        Data([
            UInt8(Opcode.ack.rawValue >> 8),
            UInt8(Opcode.ack.rawValue & 0xFF),
            UInt8(block >> 8),
            UInt8(block & 0xFF)
        ])
    }

    static func parseOptions(_ bytes: [UInt8]) -> [String: String] {
        var strings: [String] = []
        var cur: [UInt8] = []
        for b in bytes {
            if b == 0 {
                strings.append(String(bytes: cur, encoding: .utf8) ?? "")
                cur.removeAll(keepingCapacity: true)
            } else {
                cur.append(b)
            }
        }
        var dict: [String: String] = [:]
        var i = 0
        while i + 1 < strings.count {
            let key = strings[i].lowercased()
            if !key.isEmpty {
                dict[key] = strings[i + 1]
            }
            i += 2
        }
        return dict
    }
}
