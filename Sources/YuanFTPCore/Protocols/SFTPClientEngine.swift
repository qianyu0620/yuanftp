import Foundation
import CShim

public actor SFTPClientEngine: RemoteClient {
    public let profile: ConnectionProfile
    public private(set) var currentPath: String = "/"
    public private(set) var diagnostics = ServerDiagnostics(
        detectedEncoding: .utf8,
        activeEncoding: .utf8,
        isEncodingTentativeASCII: false,
        detectedFormat: .sftp,
        timezoneNote: "UTC → 本机时区",
        supportsUTF8: true
    )

    private struct SendablePointer: @unchecked Sendable {
        let raw: OpaquePointer
    }

    private static let libssh2InitOnce: Void = {
        _ = libssh2_init(0)
    }()

    private let timeoutMs: Int32
    private let queue = DispatchQueue(label: "com.yuanftp.sftp.io", qos: .userInitiated)
    private var sockFD: Int32 = -1
    private var session: OpaquePointer?
    private var sftp: OpaquePointer?
    private var isConnected = false
    private var lastSecret: String = ""
    private var hasEverConnected = false
    private var userDisconnected = false
    private var disconnectEpoch: UInt64 = 0

    // Priority Channel Gate (prevents actor re-entrancy races and concurrent handle overwrites)
    private enum ChannelPriority { case foreground, background }
    private struct ChannelWaiter {
        let id: UUID
        let priority: ChannelPriority
        let cont: CheckedContinuation<Void, Error>
    }
    private var channelBusy = false
    private var foregroundDemandCount = 0
    private var foregroundWaiters: [ChannelWaiter] = []
    private var backgroundWaiters: [ChannelWaiter] = []
    private var activeCancelFlag: CancelFlag?
    private var activeBackgroundYieldFlag: CancelFlag?

    public func signalBackgroundYield() async {
        activeBackgroundYieldFlag?.cancel()
    }

    public init(profile: ConnectionProfile, timeoutSeconds: Int = 15) {
        self.profile = profile
        self.timeoutMs = Int32(max(5, timeoutSeconds) * 1000)
    }

    private static func teardownHandlesOnQueue(fd: Int32, sftpPtr: OpaquePointer?, sessPtr: OpaquePointer?) {
        if fd >= 0 {
            if let sftpPtr {
                let deadline = Date().addingTimeInterval(0.15)
                while Date() < deadline {
                    let rc = libssh2_sftp_shutdown(sftpPtr)
                    if rc != LIBSSH2_ERROR_EAGAIN { break }
                    _ = yuan_poll_fd(fd, 0, 20)
                }
            }
            if let sessPtr {
                let deadline = Date().addingTimeInterval(0.15)
                while Date() < deadline {
                    let rc = libssh2_session_disconnect_ex(sessPtr, 11, "bye", "")
                    if rc != LIBSSH2_ERROR_EAGAIN { break }
                    _ = yuan_poll_fd(fd, 1, 20)
                }
            }
            // Force EOF/EPIPE on kernel socket while keeping fd allocated so subsequent
            // libssh2 teardown loops finish without EAGAIN leaks or fd recycling races.
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        if let sftpPtr {
            for _ in 0..<64 {
                if libssh2_sftp_shutdown(sftpPtr) != LIBSSH2_ERROR_EAGAIN { break }
            }
        }
        if let sessPtr {
            for _ in 0..<64 {
                if libssh2_session_free(sessPtr) != LIBSSH2_ERROR_EAGAIN { break }
            }
        }
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    deinit {
        let fd = sockFD
        let sf = sftp
        let s = session
        if fd >= 0 || s != nil || sf != nil {
            Self.teardownHandlesOnQueue(fd: fd, sftpPtr: sf, sessPtr: s)
        }
    }

    private func cancelQueuedWaiter(id: UUID, priority: ChannelPriority) {
        if priority == .foreground {
            if let idx = foregroundWaiters.firstIndex(where: { $0.id == id }) {
                let w = foregroundWaiters.remove(at: idx)
                foregroundDemandCount = max(0, foregroundDemandCount - 1)
                w.cont.resume(throwing: CancellationError())
            }
        } else {
            if let idx = backgroundWaiters.firstIndex(where: { $0.id == id }) {
                let w = backgroundWaiters.remove(at: idx)
                w.cont.resume(throwing: CancellationError())
            }
        }
    }

    private func withExclusiveChannel<T>(
        priority: ChannelPriority = .foreground,
        _ body: (CancelFlag?) async throws -> T
    ) async throws -> T {
        if priority == .foreground {
            if Task.isCancelled { throw CancellationError() }
            foregroundDemandCount += 1
        } else if foregroundDemandCount > 0 || !foregroundWaiters.isEmpty || Task.isCancelled {
            throw CancellationError()
        }
        if channelBusy {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        if priority == .foreground { foregroundDemandCount = max(0, foregroundDemandCount - 1) }
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    let w = ChannelWaiter(id: waiterID, priority: priority, cont: cont)
                    if priority == .foreground { foregroundWaiters.append(w) } else { backgroundWaiters.append(w) }
                }
            } onCancel: {
                Task { await self.cancelQueuedWaiter(id: waiterID, priority: priority) }
            }
        } else {
            channelBusy = true
        }
        defer {
            if priority == .foreground { foregroundDemandCount = max(0, foregroundDemandCount - 1) }
            if priority == .background { activeBackgroundYieldFlag = nil }
            if !foregroundWaiters.isEmpty {
                foregroundWaiters.removeFirst().cont.resume()
            } else if !backgroundWaiters.isEmpty {
                backgroundWaiters.removeFirst().cont.resume()
            } else {
                channelBusy = false
            }
        }
        try Task.checkCancellation()
        if priority == .background && (foregroundDemandCount > 0 || !foregroundWaiters.isEmpty) {
            throw CancellationError()
        }
        if priority == .background {
            let soft = CancelFlag()
            activeBackgroundYieldFlag = soft
            return try await body(soft)
        }
        return try await body(nil)
    }

    private static func waitSSH(
        session: OpaquePointer,
        fd: Int32,
        deadline: Date,
        flag: CancelFlag
    ) throws {
        if flag.isCancelled { throw CancellationError() }
        let remMs = Int32(deadline.timeIntervalSinceNow * 1000)
        if remMs <= 0 {
            throw YuanFTPError.timeout("SFTP 操作超时")
        }
        let dirs = libssh2_session_block_directions(session)
        let forWrite: Int32 = ((dirs & LIBSSH2_SESSION_BLOCK_OUTBOUND) != 0 && (dirs & LIBSSH2_SESSION_BLOCK_INBOUND) == 0) ? 1 : 0
        var left = min(remMs, 200)
        while left > 0 {
            if flag.isCancelled { throw CancellationError() }
            let slice = min(left, 50)
            let pr = yuan_poll_fd(fd, forWrite, slice)
            if flag.isCancelled { throw CancellationError() }
            if pr != 0 { return }
            left -= slice
        }
    }

    private static func retrySSHInt(
        session: OpaquePointer,
        fd: Int32,
        timeoutMs: Int32,
        flag: CancelFlag,
        _ op: () -> Int32
    ) throws -> Int32 {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            if flag.isCancelled { throw CancellationError() }
            let rc = op()
            if rc != LIBSSH2_ERROR_EAGAIN { return rc }
            try waitSSH(session: session, fd: fd, deadline: deadline, flag: flag)
        }
    }

    private static func retrySSHSize(
        session: OpaquePointer,
        fd: Int32,
        timeoutMs: Int32,
        flag: CancelFlag,
        _ op: () -> Int
    ) throws -> Int {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            if flag.isCancelled { throw CancellationError() }
            let rc = op()
            if rc != Int(LIBSSH2_ERROR_EAGAIN) { return rc }
            try waitSSH(session: session, fd: fd, deadline: deadline, flag: flag)
        }
    }

    private static func retrySSHPointer(
        session: OpaquePointer,
        fd: Int32,
        timeoutMs: Int32,
        flag: CancelFlag,
        _ op: () -> OpaquePointer?
    ) throws -> OpaquePointer? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            if flag.isCancelled { throw CancellationError() }
            if let ptr = op() { return ptr }
            if libssh2_session_last_errno(session) != LIBSSH2_ERROR_EAGAIN { return nil }
            try waitSSH(session: session, fd: fd, deadline: deadline, flag: flag)
        }
    }

    private static func isSessionTransportError(_ errnoCode: Int32) -> Bool {
        switch errnoCode {
        case LIBSSH2_ERROR_SOCKET_NONE,
             LIBSSH2_ERROR_SOCKET_SEND,
             LIBSSH2_ERROR_SOCKET_RECV,
             LIBSSH2_ERROR_SOCKET_TIMEOUT,
             LIBSSH2_ERROR_SOCKET_DISCONNECT,
             LIBSSH2_ERROR_TIMEOUT,
             LIBSSH2_ERROR_BAD_SOCKET,
             LIBSSH2_ERROR_BANNER_RECV,
             LIBSSH2_ERROR_BANNER_SEND,
             LIBSSH2_ERROR_CHANNEL_CLOSED,
             LIBSSH2_ERROR_CHANNEL_EOF_SENT,
             LIBSSH2_ERROR_CHANNEL_FAILURE:
            return true
        default:
            return false
        }
    }

    public func connect(secret: String, log: @escaping LogCallback) async throws -> String {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.connectInternal(secret: secret, log: log)
        }
    }

    private func connectInternal(secret: String, log: @escaping LogCallback) async throws -> String {
        let startEpoch = disconnectEpoch
        userDisconnected = false
        await closeSessionInternal()
        let host = profile.host
        let port = profile.port
        let user = profile.username
        let keyPath = profile.sshPrivateKeyPath
        let timeout = self.timeoutMs

        let result: (fd: Int32, sess: SendablePointer, sftpPtr: SendablePointer, home: String, banner: String) =
            try await runOnQueue { flag in
                _ = Self.libssh2InitOnce
                var ipBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                let cancelCheck: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { ctx in
                    guard let ctx else { return 0 }
                    return Unmanaged<CancelFlag>.fromOpaque(ctx).takeUnretainedValue().isCancelled ? 1 : 0
                }
                let fd = host.withCString { cHost in
                    yuan_tcp_connect_cancellable(
                        cHost,
                        UInt16(clamping: port),
                        timeout,
                        &ipBuf,
                        ipBuf.count,
                        cancelCheck,
                        Unmanaged.passUnretained(flag).toOpaque()
                    )
                }
                if fd == -ECANCELED {
                    throw CancellationError()
                }
                if fd < 0 {
                    throw YuanFTPError.connectionFailed("无法连接 SSH \(host):\(port)")
                }

                guard let sess = libssh2_session_init_ex(nil, nil, nil, nil) else {
                    Darwin.close(fd)
                    throw YuanFTPError.connectionFailed("无法初始化 libssh2 会话")
                }
                var committed = false
                defer {
                    if !committed {
                        libssh2_session_free(sess)
                        Darwin.close(fd)
                    }
                }
                libssh2_session_set_blocking(sess, 0)
                libssh2_session_set_timeout(sess, Int(timeout))

                let hs = try Self.retrySSHInt(session: sess, fd: fd, timeoutMs: timeout, flag: flag) {
                    libssh2_session_handshake(sess, fd)
                }
                if hs != 0 {
                    throw YuanFTPError.connectionFailed("SSH 握手失败（错误码 \(hs)）")
                }

                let bannerPtr = libssh2_session_banner_get(sess)
                let banner = bannerPtr.map { String(cString: $0) } ?? "SSH"

                var authenticated = false
                if !keyPath.isEmpty && FileManager.default.fileExists(atPath: (keyPath as NSString).expandingTildeInPath) {
                    let expanded = (keyPath as NSString).expandingTildeInPath
                    let rc = try Self.retrySSHInt(session: sess, fd: fd, timeoutMs: timeout, flag: flag) {
                        user.withCString { cUser in
                            expanded.withCString { cKey in
                                secret.withCString { cPass in
                                    libssh2_userauth_publickey_fromfile_ex(
                                        sess,
                                        cUser,
                                        UInt32(strlen(cUser)),
                                        nil,
                                        cKey,
                                        secret.isEmpty ? nil : cPass
                                    )
                                }
                            }
                        }
                    }
                    if rc == 0 {
                        authenticated = true
                    }
                }

                if !authenticated {
                    let rc = try Self.retrySSHInt(session: sess, fd: fd, timeoutMs: timeout, flag: flag) {
                        user.withCString { cUser in
                            secret.withCString { cPass in
                                libssh2_userauth_password_ex(
                                    sess,
                                    cUser,
                                    UInt32(strlen(cUser)),
                                    cPass,
                                    UInt32(strlen(cPass)),
                                    nil
                                )
                            }
                        }
                    }
                    if rc == 0 {
                        authenticated = true
                    }
                }

                if !authenticated {
                    let rc = try Self.retrySSHInt(session: sess, fd: fd, timeoutMs: timeout, flag: flag) {
                        user.withCString { cUser in
                            secret.withCString { cPass in
                                yuan_libssh2_kbdint_auth(sess, cUser, cPass)
                            }
                        }
                    }
                    if rc == 0 {
                        authenticated = true
                    }
                }

                guard authenticated else {
                    throw YuanFTPError.authenticationFailed("SFTP 密码或私钥认证失败")
                }

                guard let sftpPtr = try Self.retrySSHPointer(session: sess, fd: fd, timeoutMs: timeout, flag: flag, {
                    libssh2_sftp_init(sess)
                }) else {
                    throw YuanFTPError.protocolError(nil, "无法初始化 SFTP 子系统")
                }

                var realBuf = [CChar](repeating: 0, count: 4096)
                let len = try Self.retrySSHInt(session: sess, fd: fd, timeoutMs: timeout, flag: flag) {
                    libssh2_sftp_symlink_ex(sftpPtr, ".", 1, &realBuf, UInt32(realBuf.count - 1), LIBSSH2_SFTP_REALPATH)
                }
                let home: String
                if len > 0 {
                    let bytes = Data(bytes: realBuf, count: min(Int(len), realBuf.count - 1))
                    home = String(data: bytes, encoding: .utf8) ?? "/"
                } else {
                    home = "/"
                }
                committed = true
                return (fd, SendablePointer(raw: sess), SendablePointer(raw: sftpPtr), home, banner)
            }

        if disconnectEpoch != startEpoch || userDisconnected {
            let sess = result.sess
            let sftpPtr = result.sftpPtr
            let fd = result.fd
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                queue.async {
                    Self.teardownHandlesOnQueue(fd: fd, sftpPtr: sftpPtr.raw, sessPtr: sess.raw)
                    cont.resume()
                }
            }
            throw CancellationError()
        }

        self.sockFD = result.fd
        self.session = result.sess.raw
        self.sftp = result.sftpPtr.raw
        self.diagnostics.serverBanner = result.banner
        self.isConnected = true
        self.hasEverConnected = true
        self.lastSecret = secret

        let initPath = profile.initialPath == "/" ? result.home : ListingParser.normalizeRemotePath(profile.initialPath)
        self.currentPath = initPath
        log(.info, "SFTP 连接成功（\(result.banner)）· 当前目录：\(initPath)")
        return initPath
    }

    public func disconnect() async {
        disconnectEpoch &+= 1
        userDisconnected = true
        hasEverConnected = false
        lastSecret = ""
        activeCancelFlag?.cancel()
        activeCancelFlag = nil
        let pendingFG = foregroundWaiters
        foregroundWaiters.removeAll()
        foregroundDemandCount = max(0, foregroundDemandCount - pendingFG.count)
        for w in pendingFG { w.cont.resume(throwing: CancellationError()) }
        let pendingBG = backgroundWaiters
        backgroundWaiters.removeAll()
        for w in pendingBG { w.cont.resume(throwing: CancellationError()) }
        await closeSessionInternal()
    }

    private func closeSessionInternal() async {
        let fd = sockFD
        let sess = session.map { SendablePointer(raw: $0) }
        let sftpPtr = sftp.map { SendablePointer(raw: $0) }
        sockFD = -1
        session = nil
        sftp = nil
        isConnected = false
        guard fd >= 0 || sess != nil || sftpPtr != nil else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                Self.teardownHandlesOnQueue(fd: fd, sftpPtr: sftpPtr?.raw, sessPtr: sess?.raw)
                cont.resume()
            }
        }
    }

    private func withAutoReconnect<T>(
        log: @escaping LogCallback,
        operation: () async throws -> T
    ) async throws -> T {
        let startEpoch = disconnectEpoch
        if !isConnected && !userDisconnected && hasEverConnected {
            log(.info, "检测到 SFTP 连接已断开，正在自动重连...")
            let savedPath = currentPath
            _ = try await connectInternal(secret: lastSecret, log: log)
            currentPath = savedPath
        }
        do {
            return try await operation()
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            guard !userDisconnected && hasEverConnected && disconnectEpoch == startEpoch && Self.isTransportDroppedError(error) else {
                throw error
            }
            log(.info, "检测到 SFTP 通道中断（\(error.localizedDescription)），正在自动重连...")
            let savedPath = currentPath
            _ = try await connectInternal(secret: lastSecret, log: log)
            currentPath = savedPath
            return try await operation()
        }
    }

    private static func isTransportDroppedError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let yErr = error as? YuanFTPError else { return false }
        switch yErr {
        case .connectionFailed, .timeout:
            return true
        case .ioError(let msg):
            return msg.contains("SFTP")
        case .protocolError(let code, _):
            if let code {
                return code == 0 || isSessionTransportError(Int32(code))
            }
            return true
        case .authenticationFailed, .tlsError, .notSupported, .cancelled, .invalidInput:
            return false
        }
    }

    public func listDirectory(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.listDirectoryOnce(path: path, encodingOverride: encodingOverride, log: log)
            }
        }
    }

    public func listDirectoryForSharedIndex(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        try await withExclusiveChannel(priority: .background) { softFlag in
            try await self.withAutoReconnect(log: log) {
                try await self.listDirectoryOnce(path: path, encodingOverride: encodingOverride, softYieldFlag: softFlag, log: log)
            }
        }
    }

    private func listDirectoryOnce(
        path: String,
        encodingOverride: RemoteEncodingOption,
        cancelFlag: CancelFlag? = nil,
        softYieldFlag: CancelFlag? = nil,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        if softYieldFlag?.isCancelled == true { throw CancellationError() }
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs
        let target = ListingParser.normalizeRemotePath(path)

        let items: [RemoteItem] = try await runOnQueue(flag: cancelFlag) { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            if softYieldFlag?.isCancelled == true { throw CancellationError() }
            guard let dirHandle = try Self.retrySSHPointer(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag, {
                target.withCString { cPath in
                    libssh2_sftp_open_ex(sftpPtr, cPath, UInt32(strlen(cPath)), 0, 0, LIBSSH2_SFTP_OPENDIR)
                }
            }) else {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let err = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(err, "无法打开 SFTP 目录 \(target)")
            }
            defer {
                _ = try? Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: 2000, flag: CancelFlag()) {
                    libssh2_sftp_close_handle(dirHandle)
                }
            }

            var results: [RemoteItem] = []
            var nameBuf = [CChar](repeating: 0, count: 4096)
            var longBuf = [CChar](repeating: 0, count: 4096)
            var attrs = LIBSSH2_SFTP_ATTRIBUTES()

            while true {
                if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                let rc = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                    libssh2_sftp_readdir_ex(dirHandle, &nameBuf, nameBuf.count, &longBuf, longBuf.count, &attrs)
                }
                if rc == 0 { break }
                if rc < 0 {
                    throw YuanFTPError.ioError("读取 SFTP 目录失败（\(rc)）")
                }
                let rawBytes = Data(bytes: nameBuf, count: Int(rc))
                let effectiveEnc: RemoteEncodingOption = (encodingOverride == .auto) ? .utf8 : encodingOverride
                let name = EncodingDetector.decode(rawBytes, using: effectiveEnc)
                if name.isEmpty || name == "." || name == ".." { continue }

                let mode = attrs.permissions
                let isLink = (mode & 0xF000) == 0xA000
                var isDir = (mode & 0xF000) == 0x4000
                var size = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE)) != 0 ? Int64(clamping: attrs.filesize) : 0
                let fullPath = ListingParser.joinRemotePath(target, child: name)
                if isLink {
                    var targetAttrs = LIBSSH2_SFTP_ATTRIBUTES()
                    let statRC = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                        fullPath.withCString { cFull in
                            libssh2_sftp_stat_ex(sftpPtr, cFull, UInt32(strlen(cFull)), LIBSSH2_SFTP_STAT, &targetAttrs)
                        }
                    }
                    if statRC == 0 {
                        isDir = (targetAttrs.permissions & 0xF000) == 0x4000
                        if !isDir && (targetAttrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE)) != 0 {
                            size = Int64(clamping: targetAttrs.filesize)
                        }
                    }
                }
                let mtime = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME)) != 0 ? Date(timeIntervalSince1970: TimeInterval(attrs.mtime)) : nil
                let permStr = String(format: "%04o", mode & 0o7777)

                results.append(
                    RemoteItem(
                        name: name,
                        rawNameBytes: rawBytes,
                        path: fullPath,
                        isDirectory: isDir,
                        isSymlink: isLink,
                        size: size,
                        modifiedAt: mtime,
                        permissions: permStr
                    )
                )
            }

            results.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return results
        }

        currentPath = target
        log(.info, "SFTP 列出目录 \(target)：\(items.count) 项")
        return DirectoryListingResult(path: target, items: items, diagnostics: diagnostics)
    }

    public func downloadFile(
        item: RemoteItem,
        to localURL: URL,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.downloadFileOnce(item: item, to: localURL, resumeOffset: resumeOffset, progress: progress, log: log)
            }
        }
    }

    private func downloadFileOnce(
        item: RemoteItem,
        to localURL: URL,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs
        let remotePath = item.path
        let total = item.size

        let received: Int64 = try await runOnQueue { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            guard let rHandle = try Self.retrySSHPointer(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag, {
                remotePath.withCString { cPath in
                    libssh2_sftp_open_ex(sftpPtr, cPath, UInt32(strlen(cPath)), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE)
                }
            }) else {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let err = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(err, "无法打开远端文件 \(item.name)")
            }
            defer {
                _ = try? Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: 2000, flag: CancelFlag()) {
                    libssh2_sftp_close_handle(rHandle)
                }
            }

            let dir = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let fm = FileManager.default
            var offset: Int64 = 0
            var existingLocalSize: Int64 = 0
            if resumeOffset > 0,
               let attrs = try? fm.attributesOfItem(atPath: localURL.path),
               let localSize = (attrs[.size] as? NSNumber)?.int64Value,
               localSize >= resumeOffset {
                existingLocalSize = localSize
                if total > 0 && resumeOffset >= total {
                    return total
                }
                libssh2_sftp_seek64(rHandle, UInt64(resumeOffset))
                offset = resumeOffset
            } else {
                fm.createFile(atPath: localURL.path, contents: nil)
            }

            guard let wHandle = try? FileHandle(forWritingTo: localURL) else {
                throw YuanFTPError.ioError("无法写入本地文件")
            }
            defer { try? wHandle.close() }
            if offset > 0 {
                try wHandle.seek(toOffset: UInt64(offset))
                if existingLocalSize > offset {
                    try wHandle.truncate(atOffset: UInt64(offset))
                }
            }

            var buffer = [CChar](repeating: 0, count: 131_072)
            progress(offset, total)
            while true {
                if flag.isCancelled { throw CancellationError() }
                let n = try Self.retrySSHSize(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                    libssh2_sftp_read(rHandle, &buffer, buffer.count)
                }
                if n == 0 { break }
                if n < 0 {
                    throw YuanFTPError.ioError("SFTP 读取中断（\(n)）")
                }
                let data = Data(bytes: buffer, count: n)
                try wHandle.write(contentsOf: data)
                offset += Int64(n)
                progress(offset, total)
            }
            return offset
        }

        if AppSettings.shared.threadSafePreserveRemoteTimestamp, let mdate = item.modifiedAt {
            TimeCalibrator.applyModificationDate(mdate, toLocalURL: localURL)
        }
        log(.info, "SFTP 下载完成：\(item.name)（\(received) B）")
        return received
    }

    public func downloadRange(
        item: RemoteItem,
        startOffset: Int64,
        length: Int64,
        to localFileURL: URL,
        writeOffset: Int64,
        progress: @escaping @Sendable (Int64) -> Void,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        try await withExclusiveChannel(priority: .foreground) { _ in
            guard self.isConnected, let rawSFTP = self.sftp, let rawSess = self.session, self.sockFD >= 0 else {
                throw YuanFTPError.connectionFailed("SFTP 未连接")
            }
            guard length > 0 else { return 0 }
            let sftpBox = SendablePointer(raw: rawSFTP)
            let sessBox = SendablePointer(raw: rawSess)
            let fd = self.sockFD
            let timeout = self.timeoutMs
            let remotePath = item.path

            return try await self.runOnQueue { flag in
                let sftpPtr = sftpBox.raw
                let sessPtr = sessBox.raw
                guard let rHandle = try Self.retrySSHPointer(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag, {
                    remotePath.withCString { cPath in
                        libssh2_sftp_open_ex(sftpPtr, cPath, UInt32(strlen(cPath)), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE)
                    }
                }) else {
                    let sErrno = libssh2_session_last_errno(sessPtr)
                    let err = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                    throw YuanFTPError.protocolError(err, "无法打开远端文件 \(item.name)")
                }
                defer {
                    _ = try? Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: 2000, flag: CancelFlag()) {
                        libssh2_sftp_close_handle(rHandle)
                    }
                }

                libssh2_sftp_seek64(rHandle, UInt64(startOffset))

                guard let wHandle = try? FileHandle(forWritingTo: localFileURL) else {
                    throw YuanFTPError.ioError("无法写入本地分段文件")
                }
                defer { try? wHandle.close() }
                try wHandle.seek(toOffset: UInt64(writeOffset))

                var buffer = [CChar](repeating: 0, count: 131_072)
                var received: Int64 = 0
                while received < length {
                    if flag.isCancelled { throw CancellationError() }
                    let want = Int(min(Int64(buffer.count), length - received))
                    let n = try Self.retrySSHSize(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                        libssh2_sftp_read(rHandle, &buffer, want)
                    }
                    if n == 0 { break }
                    if n < 0 {
                        throw YuanFTPError.ioError("SFTP 分段读取中断（\(n)）")
                    }
                    let data = Data(bytes: buffer, count: n)
                    try wHandle.write(contentsOf: data)
                    received += Int64(n)
                    progress(received)
                }
                return received
            }
        }
    }

    public func uploadFile(
        from localURL: URL,
        toRemotePath remotePath: String,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> UploadOutcome {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.uploadFileOnce(from: localURL, toRemotePath: remotePath, resumeOffset: resumeOffset, progress: progress, log: log)
            }
        }
    }

    private func uploadFileOnce(
        from localURL: URL,
        toRemotePath remotePath: String,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> UploadOutcome {
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs

        let resolvedLocalURL = localURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedLocalURL.path)
        let total = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        // Keep UTF-8 NFC untouched.
        let normalizedRemote = remotePath.precomposedStringWithCanonicalMapping

        let sent: Int64 = try await runOnQueue { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            var effectiveResume: Int64 = (resumeOffset > 0 && resumeOffset <= total) ? resumeOffset : 0
            if effectiveResume > 0 {
                var rAttrs = LIBSSH2_SFTP_ATTRIBUTES()
                let statRC = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                    normalizedRemote.withCString { cPath in
                        libssh2_sftp_stat_ex(sftpPtr, cPath, UInt32(strlen(cPath)), LIBSSH2_SFTP_STAT, &rAttrs)
                    }
                }
                if statRC != 0 || (rAttrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE)) == 0 || Int64(clamping: rAttrs.filesize) < effectiveResume {
                    effectiveResume = 0
                }
            }
            let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | (effectiveResume > 0 ? 0 : LIBSSH2_FXF_TRUNC))
            guard let wHandle = try Self.retrySSHPointer(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag, {
                normalizedRemote.withCString { cPath in
                    libssh2_sftp_open_ex(sftpPtr, cPath, UInt32(strlen(cPath)), flags, 0o644, LIBSSH2_SFTP_OPENFILE)
                }
            }) else {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let err = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(err, "无法在远端创建文件 \(normalizedRemote)")
            }
            defer {
                _ = try? Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: 2000, flag: CancelFlag()) {
                    libssh2_sftp_close_handle(wHandle)
                }
            }

            if effectiveResume > 0 {
                libssh2_sftp_seek64(wHandle, UInt64(effectiveResume))
            }

            guard let rHandle = try? FileHandle(forReadingFrom: resolvedLocalURL) else {
                throw YuanFTPError.ioError("无法读取本地文件")
            }
            defer { try? rHandle.close() }
            if effectiveResume > 0 { try rHandle.seek(toOffset: UInt64(effectiveResume)) }

            var offset = effectiveResume
            progress(offset, total)
            while true {
                if flag.isCancelled { throw CancellationError() }
                let chunk = try rHandle.read(upToCount: 131_072) ?? Data()
                if chunk.isEmpty { break }
                try chunk.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    var writtenTotal = 0
                    while writtenTotal < chunk.count {
                        if flag.isCancelled { throw CancellationError() }
                        let w = try Self.retrySSHSize(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                            libssh2_sftp_write(wHandle, base.advanced(by: writtenTotal), chunk.count - writtenTotal)
                        }
                        if w <= 0 {
                            throw YuanFTPError.ioError("SFTP 写入失败（\(w)）")
                        }
                        writtenTotal += w
                    }
                }
                offset += Int64(chunk.count)
                progress(offset, total)
            }
            return offset
        }

        let ok = (sent == total)
        log(.info, "SFTP 上传完成：\(normalizedRemote)（\(sent) B）")
        return UploadOutcome(remotePath: normalizedRemote, bytesSent: sent, verifiedByServer: ok, verificationNote: ok ? "已完整写入 \(sent) B" : "写入字节不一致")
    }

    public func createDirectory(path: String, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.createDirectoryOnce(path: path, log: log)
            }
        }
    }

    private func createDirectoryOnce(path: String, log: @escaping LogCallback) async throws {
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs
        let target = ListingParser.normalizeRemotePath(path).precomposedStringWithCanonicalMapping
        try await runOnQueue { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            let rc = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                target.withCString { cPath in
                    libssh2_sftp_mkdir_ex(sftpPtr, cPath, UInt32(strlen(cPath)), 0o755)
                }
            }
            if rc != 0 {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let code = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(code, "创建 SFTP 目录失败：\(target)")
            }
        }
        log(.info, "已创建目录：\(target)")
    }

    public func deleteItem(item: RemoteItem, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.deleteItemOnce(item: item, log: log)
            }
        }
    }

    private func deleteItemOnce(item: RemoteItem, log: @escaping LogCallback) async throws {
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs
        let target = item.path
        let isRealDir = item.isDirectory && !item.isSymlink
        try await runOnQueue { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            let rc = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                target.withCString { cPath in
                    if isRealDir {
                        return libssh2_sftp_rmdir_ex(sftpPtr, cPath, UInt32(strlen(cPath)))
                    } else {
                        return libssh2_sftp_unlink_ex(sftpPtr, cPath, UInt32(strlen(cPath)))
                    }
                }
            }
            if rc != 0 {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let code = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(code, "删除失败：\(item.name)")
            }
        }
        log(.info, "已删除：\(target)")
    }

    public func renameItem(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _ in
            try await self.withAutoReconnect(log: log) {
                try await self.renameItemOnce(item: item, toNewPath: newPath, log: log)
            }
        }
    }

    private func renameItemOnce(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        guard isConnected, let rawSFTP = sftp, let rawSess = session, sockFD >= 0 else {
            throw YuanFTPError.connectionFailed("SFTP 未连接")
        }
        let sftpBox = SendablePointer(raw: rawSFTP)
        let sessBox = SendablePointer(raw: rawSess)
        let fd = sockFD
        let timeout = timeoutMs
        let oldP = item.path
        let newP = newPath.precomposedStringWithCanonicalMapping
        try await runOnQueue { flag in
            let sftpPtr = sftpBox.raw
            let sessPtr = sessBox.raw
            let renameFlags = Int(LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE)
            var rc = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                oldP.withCString { cOld in
                    newP.withCString { cNew in
                        libssh2_sftp_rename_ex(sftpPtr, cOld, UInt32(strlen(cOld)), cNew, UInt32(strlen(cNew)), renameFlags)
                    }
                }
            }
            if rc != 0 && !Self.isSessionTransportError(libssh2_session_last_errno(sessPtr)) && libssh2_sftp_last_error(sftpPtr) == UInt(LIBSSH2_FX_FAILURE) && !item.isDirectory {
                // OpenSSH SFTP v3 ignores LIBSSH2_SFTP_RENAME_OVERWRITE; remove existing non-dir target if present and retry.
                var destAttrs = LIBSSH2_SFTP_ATTRIBUTES()
                let statRC = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                    newP.withCString { cNew in
                        libssh2_sftp_stat_ex(sftpPtr, cNew, UInt32(strlen(cNew)), LIBSSH2_SFTP_LSTAT, &destAttrs)
                    }
                }
                if statRC == 0 && (destAttrs.permissions & 0xF000) != 0x4000 {
                    let unlinkRC = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                        newP.withCString { cNew in
                            libssh2_sftp_unlink_ex(sftpPtr, cNew, UInt32(strlen(cNew)))
                        }
                    }
                    if unlinkRC == 0 {
                        rc = try Self.retrySSHInt(session: sessPtr, fd: fd, timeoutMs: timeout, flag: flag) {
                            oldP.withCString { cOld in
                                newP.withCString { cNew in
                                    libssh2_sftp_rename_ex(sftpPtr, cOld, UInt32(strlen(cOld)), cNew, UInt32(strlen(cNew)), 0)
                                }
                            }
                        }
                    }
                }
            }
            if rc != 0 {
                let sErrno = libssh2_session_last_errno(sessPtr)
                let code = Self.isSessionTransportError(sErrno) ? Int(sErrno) : Int(libssh2_sftp_last_error(sftpPtr))
                throw YuanFTPError.protocolError(code, "重命名失败")
            }
        }
        log(.info, "已重命名：\(oldP) -> \(newP)")
    }

    public func sendRawCommand(_ command: String, log: @escaping LogCallback) async throws -> String {
        throw YuanFTPError.notSupported("SFTP 协议不支持原始 FTP 控制命令")
    }

    private func runOnQueue<T: Sendable>(flag suppliedFlag: CancelFlag? = nil, _ work: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
        let effectiveFlag = suppliedFlag ?? CancelFlag()
        activeCancelFlag = effectiveFlag
        defer {
            if activeCancelFlag === effectiveFlag {
                activeCancelFlag = nil
            }
        }
        return try await runCancellableBlocking(on: queue, flag: effectiveFlag, work)
    }
}
