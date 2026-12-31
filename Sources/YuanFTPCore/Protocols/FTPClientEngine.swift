import Foundation
import CShim

private final class SafetyAbortBox: @unchecked Sendable {
    let flag: CancelFlag
    private let lock = NSLock()
    private var finished = false
    private var armed = false

    init(flag: CancelFlag = CancelFlag()) {
        self.flag = flag
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func cancelNow() {
        lock.lock()
        let shouldFire = !finished
        finished = true
        lock.unlock()
        if shouldFire {
            flag.cancel()
        }
    }

    func arm(delayMs: Int) {
        lock.lock()
        let shouldArm = !finished && !armed
        if shouldArm {
            armed = true
        }
        lock.unlock()
        guard shouldArm else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [self] in
            self.lock.lock()
            let shouldFire = !self.finished
            self.lock.unlock()
            if shouldFire {
                self.flag.cancel()
            }
        }
    }
}

public actor FTPClientEngine: RemoteClient {
    private enum ChannelPriority {
        case foreground
        case background
    }

    public let profile: ConnectionProfile
    public private(set) var currentPath: String = "/"
    public private(set) var diagnostics = ServerDiagnostics()

    private let ioQueue = DispatchQueue(label: "com.yuanftp.ftp.io", qos: .userInitiated)
    private let timeoutMs: Int32
    private let uploadEncodingOverride: UploadFilenameEncoding?
    private var control = SocketTLSStream()
    private var isConnected = false
    private var lastSecret: String = ""
    private var hasEverConnected = false
    private var userDisconnected = false
    private var serverEncodingForActiveSession: RemoteEncodingOption = .utf8
    private var tzOffsetCache: Int?
    private var isBinaryTypeSet = false
    private var epsvUnsupported = false
    private var mlsdUnsupported = false
    private var directMLSDPathUnsupported = false

    // Priority Channel Gate (prevents actor re-entrancy races and guarantees foreground-first execution)
    private struct ChannelWaiter {
        let id: UUID
        let priority: ChannelPriority
        let cont: CheckedContinuation<Void, Error>
    }
    private var channelBusy = false
    private var activeOpPriority: ChannelPriority?
    private var activeBackgroundYieldFlag: CancelFlag?
    private var activeBackgroundSafetyAbort: SafetyAbortBox?
    private var activeForegroundCancelFlag: CancelFlag?
    private var disconnectEpoch: UInt64 = 0
    private var foregroundWaiters: [ChannelWaiter] = []
    private var backgroundWaiters: [ChannelWaiter] = []
    private var foregroundDemandCount = 0

    private func preemptActiveBackgroundLocked() {
        guard activeOpPriority == .background else { return }
        activeBackgroundYieldFlag?.cancel()
        activeBackgroundSafetyAbort?.arm(delayMs: 1500)
    }

    public func signalBackgroundYield() async {
        preemptActiveBackgroundLocked()
    }

    private func cancelQueuedWaiter(id: UUID, priority: ChannelPriority) {
        if priority == .foreground {
            if let idx = foregroundWaiters.firstIndex(where: { $0.id == id }) {
                let waiter = foregroundWaiters.remove(at: idx)
                foregroundDemandCount = max(0, foregroundDemandCount - 1)
                waiter.cont.resume(throwing: CancellationError())
            }
        } else {
            if let idx = backgroundWaiters.firstIndex(where: { $0.id == id }) {
                let waiter = backgroundWaiters.remove(at: idx)
                waiter.cont.resume(throwing: CancellationError())
            }
        }
    }

    private func withExclusiveChannel<T>(
        priority: ChannelPriority,
        _ body: (CancelFlag?, CancelFlag?) async throws -> T
    ) async throws -> T {
        if priority == .foreground {
            if Task.isCancelled { throw CancellationError() }
            foregroundDemandCount += 1
            preemptActiveBackgroundLocked()
        } else {
            if foregroundDemandCount > 0 || !foregroundWaiters.isEmpty || Task.isCancelled {
                throw CancellationError()
            }
        }

        if channelBusy {
            let waiterID = UUID()
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled {
                            if priority == .foreground {
                                foregroundDemandCount = max(0, foregroundDemandCount - 1)
                            }
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        let waiter = ChannelWaiter(id: waiterID, priority: priority, cont: cont)
                        if priority == .foreground {
                            foregroundWaiters.append(waiter)
                        } else {
                            backgroundWaiters.append(waiter)
                        }
                    }
                } onCancel: {
                    Task { await self.cancelQueuedWaiter(id: waiterID, priority: priority) }
                }
            } catch {
                // Foreground demand was already decremented when cancelled out of the queue.
                throw error
            }
        } else {
            channelBusy = true
        }

        var localHardAbort: SafetyAbortBox?

        defer {
            if priority == .foreground {
                foregroundDemandCount = max(0, foregroundDemandCount - 1)
            }
            if priority == .background {
                localHardAbort?.markFinished()
                activeBackgroundYieldFlag = nil
                activeBackgroundSafetyAbort = nil
            }
            activeOpPriority = nil
            if !foregroundWaiters.isEmpty {
                let next = foregroundWaiters.removeFirst()
                next.cont.resume()
            } else if !backgroundWaiters.isEmpty {
                let next = backgroundWaiters.removeFirst()
                next.cont.resume()
            } else {
                channelBusy = false
            }
        }

        try Task.checkCancellation()
        if priority == .background && (foregroundDemandCount > 0 || !foregroundWaiters.isEmpty) {
            throw CancellationError()
        }

        activeOpPriority = priority
        if priority == .background {
            let soft = CancelFlag()
            let hard = SafetyAbortBox()
            localHardAbort = hard
            activeBackgroundYieldFlag = soft
            activeBackgroundSafetyAbort = hard
            return try await body(soft, hard.flag)
        }
        return try await body(nil, nil)
    }

    public func exportWorkerSeed() async -> RemoteWorkerSeed? {
        guard isConnected else { return nil }
        return RemoteWorkerSeed(
            diagnostics: diagnostics,
            activeEncoding: serverEncodingForActiveSession,
            timezoneOffsetSeconds: tzOffsetCache,
            epsvUnsupported: epsvUnsupported,
            mlsdUnsupported: mlsdUnsupported,
            directMLSDPathUnsupported: directMLSDPathUnsupported
        )
    }

    public func connectAsWorker(secret: String, seed: RemoteWorkerSeed?, log: @escaping LogCallback) async throws -> String {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.connectAsWorkerInternal(secret: secret, seed: seed, log: log)
        }
    }

    private func connectAsWorkerInternal(secret: String, seed: RemoteWorkerSeed?, log: @escaping LogCallback) async throws -> String {
        guard let seed else {
            return try await connectInternal(secret: secret, preserveCapabilities: false, log: log)
        }
        let startEpoch = disconnectEpoch
        userDisconnected = false
        control.close()
        let stream = SocketTLSStream()
        control = stream
        tzOffsetCache = seed.timezoneOffsetSeconds
        epsvUnsupported = seed.epsvUnsupported
        mlsdUnsupported = seed.mlsdUnsupported
        directMLSDPathUnsupported = seed.directMLSDPathUnsupported

        let host = profile.host
        let port = profile.port
        let proto = profile.protocolType
        let trustSelfSigned = profile.trustSelfSignedCert
        let timeoutMs = self.timeoutMs
        let user = profile.effectiveUsername
        let pass = profile.isAnonymous ? (secret.isEmpty ? "yuanftp@local" : secret) : secret
        let seededDiag = seed.diagnostics
        let seededEnc = (profile.preferredEncoding == .auto) ? seed.activeEncoding : profile.preferredEncoding

        let binarySet = try await runIO { _ -> Bool in
            var localEnc = seededEnc
            try stream.connect(host: host, port: port, timeoutMs: timeoutMs)

            if proto == .ftpsImplicit {
                try stream.upgradeToTLS(hostname: host, trustSelfSigned: trustSelfSigned, timeoutMs: timeoutMs)
            }
            let welcome = try Self.readReply(on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(welcome.code) else {
                throw YuanFTPError.connectionFailed(welcome.message)
            }
            if proto == .ftpsExplicit {
                let authResp = try Self.sendCommand("AUTH TLS", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                if !(200...299).contains(authResp.code) {
                    let sslFallback = try Self.sendCommand("AUTH SSL", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                    guard (200...299).contains(sslFallback.code) else {
                        throw YuanFTPError.tlsError("服务器不支持 AUTH TLS/SSL：\(authResp.message)")
                    }
                }
                try stream.upgradeToTLS(hostname: host, trustSelfSigned: trustSelfSigned, timeoutMs: timeoutMs)
            }
            let userReply = try Self.sendCommand("USER \(user)", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            if userReply.code == 331 {
                let passReply = try Self.sendCommand("PASS \(pass)", maskedDisplay: "PASS ******", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(passReply.code) else {
                    if (400...499).contains(passReply.code) {
                        throw YuanFTPError.protocolError(passReply.code, passReply.message)
                    }
                    throw YuanFTPError.authenticationFailed(passReply.message)
                }
            } else if !(200...299).contains(userReply.code) {
                if (400...499).contains(userReply.code) {
                    throw YuanFTPError.protocolError(userReply.code, userReply.message)
                }
                throw YuanFTPError.authenticationFailed(userReply.message)
            }
            if proto == .ftpsExplicit || proto == .ftpsImplicit {
                let pbsz = try Self.sendCommand("PBSZ 0", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(pbsz.code) else {
                    throw YuanFTPError.tlsError("服务器拒绝开启 PBSZ 0：\(pbsz.message)")
                }
                let prot = try Self.sendCommand("PROT P", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(prot.code) else {
                    throw YuanFTPError.tlsError("服务器拒绝开启 PROT P 数据通道加密：\(prot.message)")
                }
            }
            let typeResp = try Self.sendOptionalCommand("TYPE I", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            if seededDiag.supportsUTF8 {
                _ = try Self.sendOptionalCommand("OPTS UTF8 ON", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            }
            return typeResp.map { (200...299).contains($0.code) } ?? false
        }

        if disconnectEpoch != startEpoch || userDisconnected || self.control !== stream {
            stream.close()
            throw CancellationError()
        }

        self.diagnostics = seededDiag
        self.serverEncodingForActiveSession = seededEnc
        self.currentPath = "/"
        self.lastSecret = secret
        self.hasEverConnected = true
        self.isBinaryTypeSet = binarySet
        self.isConnected = true
        return "/"
    }

    public init(profile: ConnectionProfile, timeoutSeconds: Int = 15, uploadEncodingOverride: UploadFilenameEncoding? = nil) {
        self.profile = profile
        self.timeoutMs = Int32(max(2, timeoutSeconds) * 1000)
        self.uploadEncodingOverride = uploadEncodingOverride
        self.diagnostics.activeEncoding = profile.preferredEncoding == .auto ? .utf8 : profile.preferredEncoding
    }

    private static func effectiveUploadEncoding(mode: UploadFilenameEncoding, sessionEncoding: RemoteEncodingOption) -> RemoteEncodingOption {
        switch mode {
        case .utf8Only: return .utf8
        case .matchServer: return (sessionEncoding == .auto) ? .utf8 : sessionEncoding
        }
    }

    private func runIO<T: Sendable>(
        graceMsBeforeCancel: Int = 0,
        cancelFlag suppliedFlag: CancelFlag? = nil,
        _ work: @escaping @Sendable (CancelFlag) throws -> T
    ) async throws -> T {
        // NOTE: Blocking POSIX socket calls run on a dedicated serial DispatchQueue so they never
        // starve Swift's cooperative thread pool during large FTP transfers or directory listings.
        let activeControl = self.control
        let effectiveFlag = suppliedFlag ?? CancelFlag()
        let isForeground = (activeOpPriority == .foreground)
        if isForeground {
            activeForegroundCancelFlag = effectiveFlag
        }
        defer {
            if isForeground && activeForegroundCancelFlag === effectiveFlag {
                activeForegroundCancelFlag = nil
            }
        }
        return try await runCancellableBlocking(on: ioQueue, graceMsBeforeCancel: graceMsBeforeCancel, flag: effectiveFlag) { flag in
            activeControl.cancelFlag = flag
            defer {
                if activeControl.cancelFlag === flag {
                    activeControl.cancelFlag = nil
                }
            }
            return try work(flag)
        }
    }

    public func connect(secret: String, log: @escaping LogCallback) async throws -> String {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.connectInternal(secret: secret, preserveCapabilities: false, log: log)
        }
    }

    private func connectInternal(secret: String, preserveCapabilities: Bool, log: @escaping LogCallback) async throws -> String {
        let startEpoch = disconnectEpoch
        userDisconnected = false
        control.close()
        let stream = SocketTLSStream()
        control = stream
        if !preserveCapabilities {
            tzOffsetCache = nil
        }

        let host = profile.host
        let port = profile.port
        let proto = profile.protocolType
        let trustSelfSigned = profile.trustSelfSignedCert
        let timeoutMs = self.timeoutMs
        let user = profile.effectiveUsername
        let pass = profile.isAnonymous ? (secret.isEmpty ? "yuanftp@local" : secret) : secret
        let initPath = profile.initialPath
        let preferredEnc = profile.preferredEncoding

        let outcome = try await runIO { _ -> (path: String, diag: ServerDiagnostics, binarySet: Bool) in
            var localDiag = ServerDiagnostics()
            localDiag.activeEncoding = preferredEnc == .auto ? .utf8 : preferredEnc
            var localEnc: RemoteEncodingOption = localDiag.activeEncoding

            log(.info, "正在连接 \(proto.displayName) \(host):\(port)...")
            try stream.connect(host: host, port: port, timeoutMs: timeoutMs)

            if proto == .ftpsImplicit {
                log(.info, "正在建立隐式 TLS 加密通道...")
                try stream.upgradeToTLS(hostname: host, trustSelfSigned: trustSelfSigned, timeoutMs: timeoutMs)
                log(.info, "TLS 握手成功")
            }

            let welcome = try Self.readReply(on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(welcome.code) else {
                throw YuanFTPError.connectionFailed(welcome.message)
            }
            localDiag.serverBanner = welcome.message

            if proto == .ftpsExplicit {
                let authResp = try Self.sendCommand("AUTH TLS", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                if !(200...299).contains(authResp.code) {
                    let sslFallback = try Self.sendCommand("AUTH SSL", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                    guard (200...299).contains(sslFallback.code) else {
                        throw YuanFTPError.tlsError("服务器不支持 AUTH TLS/SSL：\(authResp.message)")
                    }
                }
                try stream.upgradeToTLS(hostname: host, trustSelfSigned: trustSelfSigned, timeoutMs: timeoutMs)
                log(.info, "显式 TLS 加密握手成功")
            }

            let userReply = try Self.sendCommand("USER \(user)", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            if userReply.code == 331 {
                let passReply = try Self.sendCommand("PASS \(pass)", maskedDisplay: "PASS ******", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(passReply.code) else {
                    if (400...499).contains(passReply.code) {
                        throw YuanFTPError.protocolError(passReply.code, passReply.message)
                    }
                    throw YuanFTPError.authenticationFailed(passReply.message)
                }
            } else if !(200...299).contains(userReply.code) {
                if (400...499).contains(userReply.code) {
                    throw YuanFTPError.protocolError(userReply.code, userReply.message)
                }
                throw YuanFTPError.authenticationFailed(userReply.message)
            }

            if proto == .ftpsExplicit || proto == .ftpsImplicit {
                let pbsz = try Self.sendCommand("PBSZ 0", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(pbsz.code) else {
                    throw YuanFTPError.tlsError("服务器拒绝开启 PBSZ 0：\(pbsz.message)")
                }
                let prot = try Self.sendCommand("PROT P", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(prot.code) else {
                    throw YuanFTPError.tlsError("服务器拒绝开启 PROT P 数据通道加密：\(prot.message)")
                }
            }

            if let resp = try Self.sendOptionalCommand("FEAT", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log), (200...299).contains(resp.code) {
                let upperLines = resp.lines.map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
                let upper = upperLines.joined(separator: "\n")
                localDiag.supportsMLSD = upper.contains("MLST") || upper.contains("MLSD")
                localDiag.supportsUTF8 = upper.contains("UTF8")
                localDiag.supportsMDTM = upper.contains("MDTM")
                localDiag.supportsSIZE = upper.contains("SIZE")
                localDiag.supportsREST = upperLines.contains { $0 == "REST" || $0.hasPrefix("REST ") }
            }

            let typeResp = try Self.sendOptionalCommand("TYPE I", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            let binarySet = typeResp.map { (200...299).contains($0.code) } ?? false

            if localDiag.supportsUTF8 {
                let utf8Resp = try Self.sendOptionalCommand("OPTS UTF8 ON", on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
                if let utf8Resp, (200...299).contains(utf8Resp.code) {
                    log(.info, "服务器声明支持 UTF-8（列目录时仍会做字节级实测校准）")
                }
            }

            let targetInit = ListingParser.normalizeRemotePath(initPath)
            if targetInit != "/" {
                do {
                    let cwdResp = try Self.performCWDStatic(targetInit, on: stream, encoding: &localEnc, diag: &localDiag, timeoutMs: timeoutMs, log: log)
                    if !(200...299).contains(cwdResp.code) {
                        log(.info, "初始目录 \(targetInit) 不可达（\(cwdResp.code)），保留默认目录")
                    }
                } catch {
                    if error is CancellationError || !stream.isOpen || Self.isConnectionDroppedError(error) {
                        throw error
                    }
                    log(.info, "初始目录 \(targetInit) 不可达，保留默认目录")
                }
            }
            let pwd = try Self.fetchPWDStatic(on: stream, encoding: &localEnc, timeoutMs: timeoutMs, log: log)
            localDiag.activeEncoding = localEnc
            return (pwd, localDiag, binarySet)
        }

        if disconnectEpoch != startEpoch || userDisconnected || self.control !== stream {
            stream.close()
            throw CancellationError()
        }

        self.diagnostics = outcome.diag
        self.serverEncodingForActiveSession = outcome.diag.activeEncoding
        self.currentPath = outcome.path
        self.lastSecret = secret
        self.hasEverConnected = true
        if !preserveCapabilities {
            self.tzOffsetCache = nil
            self.epsvUnsupported = false
            self.mlsdUnsupported = false
            self.directMLSDPathUnsupported = false
        }
        self.isBinaryTypeSet = outcome.binarySet
        self.isConnected = true
        return currentPath
    }

    public func disconnect() async {
        disconnectEpoch &+= 1
        userDisconnected = true
        hasEverConnected = false
        isBinaryTypeSet = false
        lastSecret = ""
        let wasBusy = channelBusy
        activeBackgroundYieldFlag?.cancel()
        activeBackgroundSafetyAbort?.cancelNow()
        activeForegroundCancelFlag?.cancel()
        activeForegroundCancelFlag = nil
        let shouldQuit = !wasBusy && isConnected && control.isOpen
        let stream = control
        stream.cancelCurrentOperation()
        isConnected = false
        control = SocketTLSStream()

        // Cancel any queued waiters so callers waiting behind an aborted operation never hang.
        let pendingFG = foregroundWaiters
        foregroundWaiters.removeAll()
        foregroundDemandCount = max(0, foregroundDemandCount - pendingFG.count)
        for w in pendingFG { w.cont.resume(throwing: CancellationError()) }
        let pendingBG = backgroundWaiters
        backgroundWaiters.removeAll()
        for w in pendingBG { w.cont.resume(throwing: CancellationError()) }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                if shouldQuit {
                    _ = try? stream.writeAll(Data("QUIT\r\n".utf8), timeoutMs: 2000)
                }
                stream.close()
                cont.resume()
            }
        }
    }

    public func listDirectory(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(restorePreviousPath: false, log: log) {
                try await self.listDirectoryOnce(
                    path: path,
                    encodingOverride: encodingOverride,
                    resolvePWD: true,
                    preferDirectPathCommand: false,
                    cancelGraceMs: 1200,
                    log: log
                )
            }
        }
    }

    public func listDirectoryForIndex(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(restorePreviousPath: false, log: log) {
                try await self.listDirectoryOnce(
                    path: path,
                    encodingOverride: encodingOverride,
                    resolvePWD: false,
                    preferDirectPathCommand: true,
                    log: log
                )
            }
        }
    }

    /// Shared single-channel listing used when background indexing or subscription checks share `mainClient`:
    /// cooperates with `withExclusiveChannel(priority: .background)` so foreground user actions preempt cleanly
    /// between protocol commands without tearing down the authenticated FTP control socket.
    public func listDirectoryForSharedIndex(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        try await withExclusiveChannel(priority: .background) { softYield, hardCancel in
            try await self.withAutoReconnect(restorePreviousPath: false, softYieldFlag: softYield, log: log) {
                try await self.listDirectoryOnce(
                    path: path,
                    encodingOverride: encodingOverride,
                    resolvePWD: false,
                    preferDirectPathCommand: true,
                    cancelGraceMs: 450,
                    maxCommandTimeoutMs: 6_000,
                    softYieldFlag: softYield,
                    hardCancelFlag: hardCancel,
                    log: log
                )
            }
        }
    }

    private func listDirectoryOnce(
        path: String,
        encodingOverride: RemoteEncodingOption,
        resolvePWD: Bool,
        preferDirectPathCommand: Bool,
        cancelGraceMs: Int = 0,
        maxCommandTimeoutMs: Int32 = 8_000,
        softYieldFlag: CancelFlag? = nil,
        hardCancelFlag: CancelFlag? = nil,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        if Task.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
        try ensureConnected()
        let normalizedTarget = ListingParser.normalizeRemotePath(path)
        if encodingOverride != .auto {
            serverEncodingForActiveSession = encodingOverride
            diagnostics.activeEncoding = encodingOverride
        }

        let stream = control
        let profileCopy = profile
        let timeoutMs = self.timeoutMs
        let listTimeoutMs: Int32 = min(timeoutMs, maxCommandTimeoutMs)
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let tzInit = tzOffsetCache
        let binaryAlreadySet = isBinaryTypeSet
        let epsvSkipInit = epsvUnsupported
        let mlsdSkipInit = mlsdUnsupported
        let directMlsdSkipInit = directMLSDPathUnsupported

        let result = try await runIO(graceMsBeforeCancel: cancelGraceMs, cancelFlag: hardCancelFlag) { flag -> (path: String, items: [RemoteItem], diag: ServerDiagnostics, enc: RemoteEncodingOption, tz: Int?, sample: String, binarySet: Bool, epsvSkip: Bool, mlsdSkip: Bool, directMlsdSkip: Bool, didCWD: Bool) in
            if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
            var encSnapshot = encInit
            var diagSnapshot = diagInit
            var tzSnapshot = tzInit
            var localBinarySet = binaryAlreadySet
            var localEpsvSkip = epsvSkipInit
            var localMlsdSkip = mlsdSkipInit
            var localDirectMlsdSkip = directMlsdSkipInit
            var didChangeWorkingDir = false

            var rawData = Data()
            var usedMLSD = false
            var resolvedPath = normalizedTarget

            // Fast path: direct `MLSD /path` skips the CWD round-trip (~33% faster indexing on Serv-U / ProFTPD).
            // Restrict to pure safe ASCII paths (no spaces, non-ASCII, or wildcard chars `*?[]\`) so Serv-U never emits `501 Wildcards not allowed.`.
            let safeForDirectMLSD = normalizedTarget != "/" && normalizedTarget.utf8.allSatisfy { b in
                b > 0x20 && b < 0x7F && b != 0x2A && b != 0x3F && b != 0x5B && b != 0x5C && b != 0x5D
            }
            if preferDirectPathCommand && !resolvePWD && diagSnapshot.supportsMLSD && !localMlsdSkip && !localDirectMlsdSkip && safeForDirectMLSD {
                if !localBinarySet {
                    if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    try Self.sendTypeIIfSupportedStatic(on: stream, encoding: &encSnapshot, timeoutMs: listTimeoutMs, log: log)
                    localBinarySet = true
                }
                if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                let encodedPath = normalizedTarget.precomposedStringWithCanonicalMapping.data(using: encSnapshot.stringEncoding) ?? Data(normalizedTarget.utf8)
                var directCmd = Data("MLSD ".utf8)
                directCmd.append(encodedPath)
                do {
                    rawData = try Self.fetchListingDataBytesStatic(
                        rawCommandWithoutCRLF: directCmd,
                        display: "MLSD \(normalizedTarget)",
                        profile: profileCopy,
                        on: stream,
                        encoding: &encSnapshot,
                        diag: &diagSnapshot,
                        epsvUnsupported: &localEpsvSkip,
                        softYieldFlag: softYieldFlag,
                        timeoutMs: listTimeoutMs,
                        log: log
                    )
                    usedMLSD = true
                } catch {
                    if Self.isConnectionDroppedError(error) || flag.isCancelled || softYieldFlag?.isCancelled == true || error is CancellationError {
                        throw error
                    }
                    localDirectMlsdSkip = true
                    usedMLSD = false
                }
            }

            if !usedMLSD {
                if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                let cwdReply = try Self.performCWDStatic(normalizedTarget, on: stream, encoding: &encSnapshot, diag: &diagSnapshot, softYieldFlag: softYieldFlag, timeoutMs: listTimeoutMs, log: log)
                guard (200...299).contains(cwdReply.code) else {
                    throw YuanFTPError.protocolError(cwdReply.code, "无法进入目录 \(normalizedTarget)：\(cwdReply.message)")
                }
                didChangeWorkingDir = true
                if resolvePWD {
                    resolvedPath = try Self.fetchPWDStatic(on: stream, encoding: &encSnapshot, timeoutMs: listTimeoutMs, log: log)
                } else {
                    resolvedPath = normalizedTarget
                }

                if !localBinarySet {
                    if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    try Self.sendTypeIIfSupportedStatic(on: stream, encoding: &encSnapshot, timeoutMs: listTimeoutMs, log: log)
                    localBinarySet = true
                }

                if diagSnapshot.supportsMLSD && !localMlsdSkip {
                    if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    do {
                        rawData = try Self.fetchListingDataStatic(command: "MLSD", profile: profileCopy, on: stream, encoding: &encSnapshot, diag: &diagSnapshot, epsvUnsupported: &localEpsvSkip, softYieldFlag: softYieldFlag, timeoutMs: listTimeoutMs, log: log)
                        usedMLSD = true
                    } catch {
                        if flag.isCancelled || softYieldFlag?.isCancelled == true || error is CancellationError { throw error }
                        localMlsdSkip = true
                        log(.info, "MLSD 失败，本会话已切换至兼容 LIST 模式：\(error.localizedDescription)")
                        usedMLSD = false
                    }
                }

                if !usedMLSD {
                    if flag.isCancelled || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    do {
                        rawData = try Self.fetchListingDataStatic(command: "LIST", profile: profileCopy, on: stream, encoding: &encSnapshot, diag: &diagSnapshot, epsvUnsupported: &localEpsvSkip, softYieldFlag: softYieldFlag, timeoutMs: listTimeoutMs, log: log)
                    } catch {
                        if flag.isCancelled || softYieldFlag?.isCancelled == true || error is CancellationError { throw error }
                        rawData = try Self.fetchListingDataStatic(command: "LIST -a", profile: profileCopy, on: stream, encoding: &encSnapshot, diag: &diagSnapshot, epsvUnsupported: &localEpsvSkip, softYieldFlag: softYieldFlag, timeoutMs: listTimeoutMs, log: log)
                    }
                }
            }

            var parsed = ListingParser.parse(
                rawData: rawData,
                currentPath: resolvedPath,
                isMLSD: usedMLSD,
                encodingOverride: encodingOverride,
                serverClaimsUTF8: diagSnapshot.supportsUTF8,
                timezoneOffsetSeconds: tzSnapshot
            )

            if tzSnapshot == nil &&
                !usedMLSD &&
                parsed.format != .mlsd &&
                parsed.format != .eplf &&
                diagSnapshot.supportsMDTM &&
                !flag.isCancelled &&
                softYieldFlag?.isCancelled != true,
               let sample = ListingParser.firstFileNaiveDate(rawData: rawData, format: parsed.format) {
                var mdtmCmd = Data("MDTM ".utf8)
                mdtmCmd.append(sample.rawNameBytes)
                if let reply = try Self.sendOptionalCommandBytes(mdtmCmd, display: "MDTM <sample>", on: stream, encoding: &encSnapshot, timeoutMs: timeoutMs, log: log),
                   reply.code == 213,
                   let mdtmUTC = TimeCalibrator.parseUTCCompactTimestamp(reply.message),
                   let offset = TimeCalibrator.computeTimezoneOffset(naiveListDate: sample.naiveDate, mdtmUTCDate: mdtmUTC) {
                    tzSnapshot = offset
                    diagSnapshot.serverTimezoneOffsetSeconds = offset
                    diagSnapshot.timezoneNote = "已校准 · 服务器 \(ServerDiagnostics.timezoneLabel(offsetSeconds: offset))"
                    log(.info, "时间自动校准完成：对端时区 \(ServerDiagnostics.timezoneLabel(offsetSeconds: offset))，已转为本机时间")
                    parsed = ListingParser.parse(
                        rawData: rawData,
                        currentPath: resolvedPath,
                        isMLSD: usedMLSD,
                        encodingOverride: encodingOverride,
                        serverClaimsUTF8: diagSnapshot.supportsUTF8,
                        timezoneOffsetSeconds: offset
                    )
                }
            } else if usedMLSD || parsed.format == .mlsd || parsed.format == .eplf {
                diagSnapshot.timezoneNote = "UTC → 本机时区"
            }

            if encodingOverride == .auto && parsed.encodingDetection.isTentativeASCII && !diagInit.isEncodingTentativeASCII {
                diagSnapshot.detectedEncoding = diagInit.detectedEncoding
                diagSnapshot.activeEncoding = encInit
                diagSnapshot.isEncodingTentativeASCII = false
                encSnapshot = encInit
            } else {
                diagSnapshot.detectedEncoding = parsed.encodingDetection.encoding
                diagSnapshot.activeEncoding = parsed.activeEncoding
                diagSnapshot.isEncodingTentativeASCII = parsed.encodingDetection.isTentativeASCII
                encSnapshot = parsed.activeEncoding
            }
            diagSnapshot.detectedFormat = parsed.format

            if !parsed.encodingDetection.isTentativeASCII {
                log(.info, "目录识别：编码=\(parsed.activeEncoding.shortLabel) · 格式=\(parsed.format.rawValue) · \(parsed.items.count) 项")
            }

            return (resolvedPath, parsed.items, diagSnapshot, encSnapshot, tzSnapshot, parsed.rawListingSample, localBinarySet, localEpsvSkip, localMlsdSkip, localDirectMlsdSkip, didChangeWorkingDir)
        }

        if result.didCWD {
            self.currentPath = result.path
        }
        self.diagnostics = result.diag
        self.serverEncodingForActiveSession = result.enc
        self.tzOffsetCache = result.tz
        self.isBinaryTypeSet = result.binarySet
        self.epsvUnsupported = result.epsvSkip
        self.mlsdUnsupported = result.mlsdSkip
        self.directMLSDPathUnsupported = result.directMlsdSkip
        return DirectoryListingResult(
            path: result.path,
            items: result.items,
            diagnostics: result.diag,
            rawListingSample: result.sample
        )
    }

    /// Navigates into a folder using exact raw bytes (for lossless GBK/legacy navigation).
    public func changeDirectory(rawNameBytes: Data, displayName: String, log: @escaping LogCallback) async throws -> String {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(log: log) {
                try await self.changeDirectoryOnce(rawNameBytes: rawNameBytes, displayName: displayName, log: log)
            }
        }
    }

    private func changeDirectoryOnce(rawNameBytes: Data, displayName: String, log: @escaping LogCallback) async throws -> String {
        try ensureConnected()
        let stream = control
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let newPath = try await runIO { _ -> String in
            var enc = encInit
            var cmd = Data("CWD ".utf8)
            cmd.append(rawNameBytes)
            let reply = try Self.sendCommandBytes(cmd, display: "CWD \(displayName)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(reply.code) else {
                throw YuanFTPError.protocolError(reply.code, "无法打开文件夹：\(reply.message)")
            }
            return try Self.fetchPWDStatic(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
        }
        currentPath = newPath
        return newPath
    }

    public func downloadFile(
        item: RemoteItem,
        to localURL: URL,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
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
        try ensureConnected()
        let stream = control
        let profileCopy = profile
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let preserveTS = AppSettings.shared.threadSafePreserveRemoteTimestamp
        let binaryAlreadySet = isBinaryTypeSet
        let epsvSkipInit = epsvUnsupported

        let result: (received: Int64, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool)
        do {
            result = try await runIO { flag -> (received: Int64, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            var localBinarySet = binaryAlreadySet
            var localEpsvSkip = epsvSkipInit
            if !localBinarySet {
                try Self.sendTypeIIfSupportedStatic(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                localBinarySet = true
            }
            let parent = ListingParser.parentRemotePath(of: item.path)
            let fileTargetBytes = Self.buildRemoteFileArgBytesStatic(item: item, fallbackPath: item.path, encoding: enc)

            if parent != activePath && !parent.isEmpty {
                let r = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(r.code) else {
                    throw YuanFTPError.protocolError(r.code, "无法进入目录 \(parent)：\(r.message)")
                }
                activePath = parent
            }

            let dir = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let fm = FileManager.default
            var canSendRest = false
            var existingLocalSize: Int64 = 0
            if resumeOffset > 0 && diag.supportsREST {
                if let attrs = try? fm.attributesOfItem(atPath: localURL.path),
                   let localSize = (attrs[.size] as? NSNumber)?.int64Value,
                   localSize >= resumeOffset {
                    canSendRest = true
                    existingLocalSize = localSize
                    if item.size > 0 && resumeOffset >= item.size {
                        if preserveTS, let mdate = item.modifiedAt {
                            TimeCalibrator.applyModificationDate(mdate, toLocalURL: localURL)
                        }
                        return (item.size, activePath, enc, diag, localBinarySet, localEpsvSkip)
                    }
                } else {
                    log(.info, "本地续传文件不存在或大小不足，已重置为从头下载")
                }
            }

            let dataConn = try Self.openDataChannelStatic(profile: profileCopy, on: stream, encoding: &enc, diag: &diag, epsvUnsupported: &localEpsvSkip, timeoutMs: timeoutMs, log: log)
            defer {
                dataConn.stream.close()
                if let lfd = dataConn.listenerFD { Darwin.close(lfd) }
            }

            var effectiveOffset: Int64 = 0
            if canSendRest {
                let restReply = try Self.sendCommand("REST \(resumeOffset)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                if (300...399).contains(restReply.code) {
                    effectiveOffset = resumeOffset
                }
            }

            var retrCmd = Data("RETR ".utf8)
            retrCmd.append(fileTargetBytes)
            let pre = try Self.sendCommandBytes(retrCmd, display: "RETR \(item.name)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard pre.code == 125 || pre.code == 150 else {
                throw YuanFTPError.protocolError(pre.code, "下载失败：\(pre.message)")
            }

            let received: Int64
            do {
                let dataStream = try Self.acceptIfActiveStatic(dataConn, profile: profileCopy, control: stream, timeoutMs: timeoutMs)
                defer { dataStream.close() }

                let fm2 = FileManager.default
                if effectiveOffset == 0 || !fm2.fileExists(atPath: localURL.path) {
                    fm2.createFile(atPath: localURL.path, contents: nil)
                    effectiveOffset = 0
                }
                guard let handle = try? FileHandle(forWritingTo: localURL) else {
                    throw YuanFTPError.ioError("无法写入本地文件 \(localURL.lastPathComponent)")
                }
                defer { try? handle.close() }
                if effectiveOffset > 0 {
                    try handle.seek(toOffset: UInt64(effectiveOffset))
                    if existingLocalSize > effectiveOffset {
                        try handle.truncate(atOffset: UInt64(effectiveOffset))
                    }
                }

                var bytesSoFar: Int64 = effectiveOffset
                let total = item.size
                progress(bytesSoFar, total)

                while true {
                    if flag.isCancelled {
                        Self.abortActiveTransferStatic(dataStream: dataStream, control: stream, encoding: &enc, log: log)
                        throw CancellationError()
                    }
                    let chunk = try dataStream.readSome(maxBytes: 131072, timeoutMs: timeoutMs)
                    if chunk.isEmpty { break }
                    try handle.write(contentsOf: chunk)
                    bytesSoFar += Int64(chunk.count)
                    progress(bytesSoFar, total)
                }
                dataStream.close()

                let finalReply = try Self.readReply(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(finalReply.code) else {
                    throw YuanFTPError.protocolError(finalReply.code, "下载完成确认异常：\(finalReply.message)")
                }
                received = bytesSoFar
            } catch {
                // Prevent stale 226/426 replies on the control channel from desynchronizing subsequent commands.
                stream.close()
                throw error
            }

            if preserveTS, let mdate = item.modifiedAt {
                TimeCalibrator.applyModificationDate(mdate, toLocalURL: localURL)
            }
            return (received, activePath, enc, diag, localBinarySet, localEpsvSkip)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }

        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
        isBinaryTypeSet = result.binarySet
        epsvUnsupported = result.epsvSkip
        return result.received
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
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.downloadRangeInternal(
                item: item,
                startOffset: startOffset,
                length: length,
                to: localFileURL,
                writeOffset: writeOffset,
                progress: progress,
                log: log
            )
        }
    }

    private func downloadRangeInternal(
        item: RemoteItem,
        startOffset: Int64,
        length: Int64,
        to localFileURL: URL,
        writeOffset: Int64,
        progress: @escaping @Sendable (Int64) -> Void,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        try ensureConnected()
        guard diagnostics.supportsREST else {
            throw YuanFTPError.notSupported("服务器不支持 REST 断点续传，无法启用多端点分段下载")
        }
        guard length > 0 else { return 0 }

        let stream = control
        let profileCopy = profile
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let binaryAlreadySet = isBinaryTypeSet
        let epsvSkipInit = epsvUnsupported

        let result: (received: Int64, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool)
        do {
            result = try await runIO { flag -> (received: Int64, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            var localBinarySet = binaryAlreadySet
            var localEpsvSkip = epsvSkipInit
            if !localBinarySet {
                try Self.sendTypeIIfSupportedStatic(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                localBinarySet = true
            }
            let parent = ListingParser.parentRemotePath(of: item.path)
            let fileTargetBytes = Self.buildRemoteFileArgBytesStatic(item: item, fallbackPath: item.path, encoding: enc)

            if parent != activePath && !parent.isEmpty {
                let r = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(r.code) else {
                    throw YuanFTPError.protocolError(r.code, "无法进入目录 \(parent)：\(r.message)")
                }
                activePath = parent
            }

            let dataConn = try Self.openDataChannelStatic(profile: profileCopy, on: stream, encoding: &enc, diag: &diag, epsvUnsupported: &localEpsvSkip, timeoutMs: timeoutMs, log: log)
            defer {
                dataConn.stream.close()
                if let lfd = dataConn.listenerFD { Darwin.close(lfd) }
            }

            let restReply = try Self.sendCommand("REST \(startOffset)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (300...399).contains(restReply.code) else {
                throw YuanFTPError.notSupported("服务器拒绝 REST \(startOffset)：\(restReply.message)")
            }

            var retrCmd = Data("RETR ".utf8)
            retrCmd.append(fileTargetBytes)
            let pre = try Self.sendCommandBytes(retrCmd, display: "RETR \(item.name) [seg \(startOffset)]", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard pre.code == 125 || pre.code == 150 else {
                throw YuanFTPError.protocolError(pre.code, "分段下载失败：\(pre.message)")
            }

            let received: Int64
            do {
                let dataStream = try Self.acceptIfActiveStatic(dataConn, profile: profileCopy, control: stream, timeoutMs: timeoutMs)
                defer { dataStream.close() }

                guard let handle = try? FileHandle(forWritingTo: localFileURL) else {
                    throw YuanFTPError.ioError("无法写入分段目标文件")
                }
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(writeOffset))

                var bytesSoFar: Int64 = 0
                while bytesSoFar < length {
                    if flag.isCancelled {
                        Self.abortActiveTransferStatic(dataStream: dataStream, control: stream, encoding: &enc, log: log)
                        throw CancellationError()
                    }
                    let want = Int(min(Int64(131072), length - bytesSoFar))
                    let chunk = try dataStream.readSome(maxBytes: want, timeoutMs: timeoutMs)
                    if chunk.isEmpty { break }
                    try handle.write(contentsOf: chunk)
                    bytesSoFar += Int64(chunk.count)
                    progress(bytesSoFar)
                }

                dataStream.close()
                if startOffset + length >= item.size {
                    _ = try? Self.readReply(on: stream, encoding: &enc, timeoutMs: min(timeoutMs, 3000), log: log)
                } else {
                    // Dedicated worker connection stops before EOF; close cleanly without waiting for server EOF.
                    stream.close()
                }
                received = bytesSoFar
            } catch {
                stream.close()
                throw error
            }
            return (received, activePath, enc, diag, localBinarySet, localEpsvSkip)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }

        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
        isBinaryTypeSet = result.binarySet
        epsvUnsupported = result.epsvSkip
        return result.received
    }

    public func uploadFile(
        from localURL: URL,
        toRemotePath remotePath: String,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> UploadOutcome {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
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
        try ensureConnected()
        let resolvedLocalURL = localURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedLocalURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let stream = control
        let profileCopy = profile
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let uploadMode = self.uploadEncodingOverride ?? AppSettings.shared.threadSafeUploadFilenameEncoding
        let binaryAlreadySet = isBinaryTypeSet
        let epsvSkipInit = epsvUnsupported

        let result: (outcome: UploadOutcome, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool)
        do {
            result = try await runIO { flag -> (outcome: UploadOutcome, path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics, binarySet: Bool, epsvSkip: Bool) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            var localBinarySet = binaryAlreadySet
            var localEpsvSkip = epsvSkipInit
            if !localBinarySet {
                try Self.sendTypeIIfSupportedStatic(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                localBinarySet = true
            }
            let parent = ListingParser.parentRemotePath(of: remotePath)
            let fileName = (remotePath as NSString).lastPathComponent

            if parent != activePath && !parent.isEmpty {
                let cwdReply = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(cwdReply.code) else {
                    throw YuanFTPError.protocolError(cwdReply.code, "无法进入目录 \(parent)：\(cwdReply.message)")
                }
                activePath = parent
            }

            let uploadEnc = Self.effectiveUploadEncoding(mode: uploadMode, sessionEncoding: enc)
            let uploadFileNameBytes = EncodingDetector.encodeRemoteFilename(fileName, encoding: uploadEnc)

            var canResumeUpload = resumeOffset > 0 && resumeOffset <= totalBytes && diag.supportsREST
            if canResumeUpload && diag.supportsSIZE {
                var sizeCmd = Data("SIZE ".utf8)
                sizeCmd.append(uploadFileNameBytes)
                if let sizeReply = try Self.sendOptionalCommandBytes(sizeCmd, display: "SIZE \(fileName)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log),
                   sizeReply.code == 213,
                   let remoteSize = Int64(sizeReply.message.trimmingCharacters(in: .whitespaces)) {
                    if remoteSize < resumeOffset {
                        canResumeUpload = false
                    }
                } else {
                    canResumeUpload = false
                }
            }

            let dataConn = try Self.openDataChannelStatic(profile: profileCopy, on: stream, encoding: &enc, diag: &diag, epsvUnsupported: &localEpsvSkip, timeoutMs: timeoutMs, log: log)
            defer {
                dataConn.stream.close()
                if let lfd = dataConn.listenerFD { Darwin.close(lfd) }
            }

            var effectiveOffset: Int64 = 0
            if canResumeUpload {
                let restReply = try Self.sendCommand("REST \(resumeOffset)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                if (300...399).contains(restReply.code) {
                    effectiveOffset = resumeOffset
                }
            }

            var storCmd = Data("STOR ".utf8)
            storCmd.append(uploadFileNameBytes)
            let pre = try Self.sendCommandBytes(storCmd, display: "STOR \(fileName)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard pre.code == 125 || pre.code == 150 else {
                throw YuanFTPError.protocolError(pre.code, "上传失败：\(pre.message)")
            }

            let sent: Int64
            do {
                let dataStream = try Self.acceptIfActiveStatic(dataConn, profile: profileCopy, control: stream, timeoutMs: timeoutMs)
                defer { dataStream.close() }

                guard let handle = try? FileHandle(forReadingFrom: resolvedLocalURL) else {
                    throw YuanFTPError.ioError("无法读取本地文件 \(localURL.lastPathComponent)")
                }
                defer { try? handle.close() }
                if effectiveOffset > 0 {
                    try handle.seek(toOffset: UInt64(effectiveOffset))
                }

                var sentSoFar: Int64 = effectiveOffset
                progress(sentSoFar, totalBytes)
                while true {
                    if flag.isCancelled {
                        Self.abortActiveTransferStatic(dataStream: dataStream, control: stream, encoding: &enc, log: log)
                        throw CancellationError()
                    }
                    let chunk = (try handle.read(upToCount: 131072)) ?? Data()
                    if chunk.isEmpty { break }
                    try dataStream.writeAll(chunk, timeoutMs: timeoutMs)
                    sentSoFar += Int64(chunk.count)
                    progress(sentSoFar, totalBytes)
                }
                dataStream.close()

                let finalReply = try Self.readReply(on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(finalReply.code) else {
                    throw YuanFTPError.protocolError(finalReply.code, "上传完成确认异常：\(finalReply.message)")
                }
                sent = sentSoFar
            } catch {
                stream.close()
                throw error
            }

            var verified = (sent == totalBytes)
            var note = "已发送 \(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file))（服务器确认 226）"
            if diag.supportsSIZE {
                var sizeCmd = Data("SIZE ".utf8)
                sizeCmd.append(uploadFileNameBytes)
                if let sizeReply = try Self.sendOptionalCommandBytes(sizeCmd, display: "SIZE \(fileName)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log) {
                    if sizeReply.code == 213, let remoteSize = Int64(sizeReply.message.trimmingCharacters(in: .whitespaces)) {
                        verified = (remoteSize == totalBytes)
                        note = verified ? "已核验字节一致（\(remoteSize) B）" : "警告：远端大小 \(remoteSize) B 与本地 \(totalBytes) B 不一致"
                    } else if sizeReply.code == 550 {
                        note = "只写目录：已完整写入 \(sent) B（226）"
                    }
                }
            }
            return (UploadOutcome(remotePath: remotePath, bytesSent: sent, verifiedByServer: verified, verificationNote: note), activePath, enc, diag, localBinarySet, localEpsvSkip)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }

        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
        isBinaryTypeSet = result.binarySet
        epsvUnsupported = result.epsvSkip
        return result.outcome
    }

    public func createDirectory(path: String, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(log: log) {
                try await self.createDirectoryOnce(path: path, log: log)
            }
        }
    }

    private func createDirectoryOnce(path: String, log: @escaping LogCallback) async throws {
        try ensureConnected()
        let stream = control
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let uploadMode = self.uploadEncodingOverride ?? AppSettings.shared.threadSafeUploadFilenameEncoding
        let result: (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics)
        do {
            result = try await runIO { _ -> (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            let normalized = ListingParser.normalizeRemotePath(path)
            let folderName = (normalized as NSString).lastPathComponent
            let parent = ListingParser.parentRemotePath(of: normalized)
            if parent != activePath {
                let r = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(r.code) else {
                    throw YuanFTPError.protocolError(r.code, "无法进入目录 \(parent)：\(r.message)")
                }
                activePath = parent
            }
            let uploadEnc = Self.effectiveUploadEncoding(mode: uploadMode, sessionEncoding: enc)
            var mkd = Data("MKD ".utf8)
            mkd.append(EncodingDetector.encodeRemoteFilename(folderName, encoding: uploadEnc))
            let reply = try Self.sendCommandBytes(mkd, display: "MKD \(folderName)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(reply.code) else {
                throw YuanFTPError.protocolError(reply.code, "新建文件夹失败：\(reply.message)")
            }
            return (activePath, enc, diag)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }
        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
    }

    public func deleteItem(item: RemoteItem, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(log: log) {
                try await self.deleteItemOnce(item: item, log: log)
            }
        }
    }

    private func deleteItemOnce(item: RemoteItem, log: @escaping LogCallback) async throws {
        try ensureConnected()
        let stream = control
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let result: (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics)
        do {
            result = try await runIO { _ -> (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            let parent = ListingParser.parentRemotePath(of: item.path)
            if parent != activePath {
                let r = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(r.code) else {
                    throw YuanFTPError.protocolError(r.code, "无法进入目录 \(parent)：\(r.message)")
                }
                activePath = parent
            }
            let targetBytes = Self.buildRemoteFileArgBytesStatic(item: item, fallbackPath: item.path, encoding: enc)
            let verb = (item.isDirectory && !item.isSymlink) ? "RMD" : "DELE"
            var cmd = Data("\(verb) ".utf8)
            cmd.append(targetBytes)
            let reply = try Self.sendCommandBytes(cmd, display: "\(verb) \(item.name)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(reply.code) else {
                throw YuanFTPError.protocolError(reply.code, "删除失败：\(reply.message)")
            }
            return (activePath, enc, diag)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }
        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
    }

    public func renameItem(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(log: log) {
                try await self.renameItemOnce(item: item, toNewPath: newPath, log: log)
            }
        }
    }

    private func renameItemOnce(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        try ensureConnected()
        let stream = control
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let diagInit = diagnostics
        let pathInit = currentPath
        let uploadMode = self.uploadEncodingOverride ?? AppSettings.shared.threadSafeUploadFilenameEncoding
        let result: (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics)
        do {
            result = try await runIO { _ -> (path: String, enc: RemoteEncodingOption, diag: ServerDiagnostics) in
            var enc = encInit
            var diag = diagInit
            var activePath = pathInit
            let parent = ListingParser.parentRemotePath(of: item.path)
            if parent != activePath {
                let r = try Self.performCWDStatic(parent, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                guard (200...299).contains(r.code) else {
                    throw YuanFTPError.protocolError(r.code, "无法进入目录 \(parent)：\(r.message)")
                }
                activePath = parent
            }
            let oldBytes = Self.buildRemoteFileArgBytesStatic(item: item, fallbackPath: item.path, encoding: enc)
            var rnfr = Data("RNFR ".utf8)
            rnfr.append(oldBytes)
            let r1 = try Self.sendCommandBytes(rnfr, display: "RNFR \(item.name)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (300...399).contains(r1.code) else {
                throw YuanFTPError.protocolError(r1.code, "重命名失败：\(r1.message)")
            }
            let normalizedNewPath = ListingParser.normalizeRemotePath(newPath)
            let newParent = ListingParser.parentRemotePath(of: normalizedNewPath)
            let rntoTarget = (newParent == parent) ? (normalizedNewPath as NSString).lastPathComponent : normalizedNewPath
            let uploadEnc = Self.effectiveUploadEncoding(mode: uploadMode, sessionEncoding: enc)
            var rnto = Data("RNTO ".utf8)
            rnto.append(EncodingDetector.encodeRemoteFilename(rntoTarget, encoding: uploadEnc))
            let r2 = try Self.sendCommandBytes(rnto, display: "RNTO \(rntoTarget)", on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(r2.code) else {
                throw YuanFTPError.protocolError(r2.code, "重命名失败：\(r2.message)")
            }
            return (activePath, enc, diag)
        }
        } catch {
            invalidateCurrentPathIfNonDropError(error)
            throw error
        }
        currentPath = result.path
        serverEncodingForActiveSession = result.enc
        diagnostics = result.diag
    }

    public func sendRawCommand(_ command: String, log: @escaping LogCallback) async throws -> String {
        try await withExclusiveChannel(priority: .foreground) { _, _ in
            try await self.withAutoReconnect(log: log) {
                try await self.sendRawCommandOnce(command, log: log)
            }
        }
    }

    private func sendRawCommandOnce(_ command: String, log: @escaping LogCallback) async throws -> String {
        try ensureConnected()
        let sanitized = command.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .whitespaces)
        guard !sanitized.isEmpty else {
            throw YuanFTPError.invalidInput("空命令")
        }
        let upperVerb = sanitized.split(separator: " ", maxSplits: 1).first.map { $0.uppercased() } ?? ""
        let stream = control
        let timeoutMs = self.timeoutMs
        let encInit = serverEncodingForActiveSession
        let replyText = try await runIO { _ in
            var enc = encInit
            let reply = try Self.sendCommand(sanitized, on: stream, encoding: &enc, timeoutMs: timeoutMs, log: log)
            return "\(reply.code) \(reply.message)"
        }
        if ["CWD", "CDUP", "XCWD", "XCUP", "REIN"].contains(upperVerb) {
            currentPath = ""
        }
        if upperVerb == "TYPE" || upperVerb == "REIN" {
            isBinaryTypeSet = false
        }
        return replyText
    }

    // MARK: - Helpers

    private struct FTPReply {
        let code: Int
        let message: String
        let lines: [String]
    }

    private struct DataChannelHolder {
        let stream: SocketTLSStream
        let listenerFD: Int32?
    }

    private static func abortActiveTransferStatic(
        dataStream: SocketTLSStream,
        control: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        log: @escaping LogCallback
    ) {
        dataStream.close()
        let savedFlag = control.cancelFlag
        control.cancelFlag = nil
        defer { control.cancelFlag = savedFlag }
        do {
            try control.writeAll(Data("ABOR\r\n".utf8), timeoutMs: 1500)
            for _ in 0..<2 {
                let reply = try readReply(on: control, encoding: &encoding, timeoutMs: 1500, log: log)
                if reply.code == 225 || reply.code == 226 || (500...599).contains(reply.code) {
                    return
                }
            }
        } catch {
            // If ABOR/drain fails or times out, drop the control socket so future commands never read stale replies.
            control.close()
        }
    }

    private func invalidateCurrentPathIfNonDropError(_ error: Error) {
        if !Self.isConnectionDroppedError(error) {
            currentPath = ""
        }
    }

    private func ensureConnected() throws {
        guard isConnected && control.isOpen else {
            throw YuanFTPError.connectionFailed("尚未连接到服务器")
        }
    }

    private func ensureConnectedOrReconnect(restorePreviousPath: Bool = true, log: @escaping LogCallback) async throws {
        if isConnected && control.isOpen { return }
        guard !userDisconnected && hasEverConnected else {
            throw YuanFTPError.connectionFailed("尚未连接到服务器")
        }
        log(.info, "检测到连接已关闭，正在自动重连...")
        try await reconnectPreservingSession(restorePreviousPath: restorePreviousPath, log: log)
    }

    private func reconnectPreservingSession(restorePreviousPath: Bool = true, log: @escaping LogCallback) async throws {
        let savedPath = currentPath
        let savedEncoding = serverEncodingForActiveSession
        let savedDetectedEnc = diagnostics.detectedEncoding
        let savedTentative = diagnostics.isEncodingTentativeASCII
        let savedTZ = tzOffsetCache
        let useFastSeed = hasEverConnected
        let seedSnapshot = useFastSeed ? RemoteWorkerSeed(
            diagnostics: diagnostics,
            activeEncoding: savedEncoding,
            timezoneOffsetSeconds: savedTZ,
            epsvUnsupported: epsvUnsupported,
            mlsdUnsupported: mlsdUnsupported,
            directMLSDPathUnsupported: directMLSDPathUnsupported
        ) : nil
        let secretCopy = lastSecret
        let startEpoch = disconnectEpoch

        control.close()
        isConnected = false
        isBinaryTypeSet = false

        let retryDelaysMs: [Int] = [0, 180, 380]
        var lastConnectError: Error?
        var connectedOK = false
        for (attempt, delayMs) in retryDelaysMs.enumerated() {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            if Task.isCancelled || userDisconnected || disconnectEpoch != startEpoch {
                throw CancellationError()
            }
            do {
                if let seedSnapshot {
                    _ = try await connectAsWorkerInternal(secret: secretCopy, seed: seedSnapshot, log: log)
                } else {
                    _ = try await connectInternal(secret: secretCopy, preserveCapabilities: true, log: log)
                }
                connectedOK = true
                break
            } catch {
                lastConnectError = error
                if attempt + 1 < retryDelaysMs.count && RemoteConnectionErrorClassifier.isSessionLimitError(error) {
                    continue
                }
                throw error
            }
        }
        if !connectedOK {
            throw lastConnectError ?? YuanFTPError.connectionFailed("自动重连失败")
        }

        tzOffsetCache = savedTZ
        if !savedTentative {
            serverEncodingForActiveSession = savedEncoding
            diagnostics.activeEncoding = savedEncoding
            diagnostics.detectedEncoding = savedDetectedEnc
            diagnostics.isEncodingTentativeASCII = false
        }

        if restorePreviousPath && !savedPath.isEmpty && savedPath != "/" && savedPath != currentPath {
            let stream = control
            let timeoutMs = self.timeoutMs
            let encInit = serverEncodingForActiveSession
            let diagInit = diagnostics
            let restored = try? await runIO { _ -> (ok: Bool, enc: RemoteEncodingOption, diag: ServerDiagnostics) in
                var enc = encInit
                var diag = diagInit
                let reply = try Self.performCWDStatic(savedPath, on: stream, encoding: &enc, diag: &diag, timeoutMs: timeoutMs, log: log)
                return ((200...299).contains(reply.code), enc, diag)
            }
            if let restored {
                serverEncodingForActiveSession = restored.enc
                diagnostics = restored.diag
                if restored.ok {
                    currentPath = savedPath
                }
            }
        }
        log(.info, "自动重连成功，继续执行操作")
    }

    private func withAutoReconnect<T>(
        restorePreviousPath: Bool = true,
        softYieldFlag: CancelFlag? = nil,
        log: @escaping LogCallback,
        operation: () async throws -> T
    ) async throws -> T {
        if Task.isCancelled || softYieldFlag?.isCancelled == true {
            throw CancellationError()
        }
        try await ensureConnectedOrReconnect(restorePreviousPath: restorePreviousPath, log: log)
        do {
            return try await operation()
        } catch {
            if error is CancellationError || Task.isCancelled || softYieldFlag?.isCancelled == true {
                throw error
            }
            let startEpoch = disconnectEpoch
            guard !userDisconnected && hasEverConnected && Self.isConnectionDroppedError(error) else {
                throw error
            }
            log(.info, "检测到连接已断开（\(error.localizedDescription)），正在自动重连...")
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled || softYieldFlag?.isCancelled == true || userDisconnected || !hasEverConnected || disconnectEpoch != startEpoch {
                throw CancellationError()
            }
            try await reconnectPreservingSession(restorePreviousPath: restorePreviousPath, log: log)
            return try await operation()
        }
    }

    public static func isPendingCommand451(code: Int?, message: String) -> Bool {
        code == 451 && (message.localizedCaseInsensitiveContains("pending") || message.localizedCaseInsensitiveContains("another command"))
    }

    public static func isConnectionDroppedError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let yErr = error as? YuanFTPError else { return false }
        switch yErr {
        case .protocolError(let code, let msg):
            return code == 421 || isPendingCommand451(code: code, message: msg)
        case .connectionFailed, .tlsError, .timeout:
            return true
        case .ioError(let msg):
            return !msg.contains("本地文件") && !msg.contains("分段目标文件")
        case .authenticationFailed, .notSupported, .cancelled, .invalidInput:
            return false
        }
    }

    private static func sendTypeIIfSupportedStatic(
        on stream: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws {
        do {
            _ = try sendCommand("TYPE I", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        } catch {
            if isConnectionDroppedError(error) {
                throw error
            }
        }
    }

    static func parsePWDReplyMessage(_ message: String) -> String {
        guard let firstQuote = message.firstIndex(of: "\"") else { return "/" }
        var idx = message.index(after: firstQuote)
        var result = ""
        while idx < message.endIndex {
            let ch = message[idx]
            if ch == "\"" {
                let next = message.index(after: idx)
                if next < message.endIndex && message[next] == "\"" {
                    result.append("\"")
                    idx = message.index(after: next)
                    continue
                }
                return ListingParser.normalizeRemotePath(result)
            }
            result.append(ch)
            idx = message.index(after: idx)
        }
        return "/"
    }

    private static func fetchPWDStatic(on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> String {
        let resp = try sendCommand("PWD", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        guard (200...299).contains(resp.code) else {
            return "/"
        }
        return parsePWDReplyMessage(resp.message)
    }

    private static func fetchListingDataStatic(
        command: String,
        profile: ConnectionProfile,
        on stream: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        diag: inout ServerDiagnostics,
        epsvUnsupported: inout Bool,
        softYieldFlag: CancelFlag? = nil,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws -> Data {
        try fetchListingDataBytesStatic(
            rawCommandWithoutCRLF: Data(command.utf8),
            display: command,
            profile: profile,
            on: stream,
            encoding: &encoding,
            diag: &diag,
            epsvUnsupported: &epsvUnsupported,
            softYieldFlag: softYieldFlag,
            timeoutMs: timeoutMs,
            log: log
        )
    }

    private static func fetchListingDataBytesStatic(
        rawCommandWithoutCRLF: Data,
        display: String,
        profile: ConnectionProfile,
        on stream: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        diag: inout ServerDiagnostics,
        epsvUnsupported: inout Bool,
        softYieldFlag: CancelFlag? = nil,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws -> Data {
        if softYieldFlag?.isCancelled == true { throw CancellationError() }
        let holder = try openDataChannelStatic(profile: profile, on: stream, encoding: &encoding, diag: &diag, epsvUnsupported: &epsvUnsupported, softYieldFlag: softYieldFlag, timeoutMs: timeoutMs, log: log)
        defer {
            holder.stream.close()
            if let lfd = holder.listenerFD { Darwin.close(lfd) }
        }
        if softYieldFlag?.isCancelled == true { throw CancellationError() }
        let pre = try sendCommandBytes(rawCommandWithoutCRLF, display: display, on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        guard pre.code == 125 || pre.code == 150 else {
            throw YuanFTPError.protocolError(pre.code, "\(display) 被拒绝：\(pre.message)")
        }
        do {
            let dataStream = try acceptIfActiveStatic(holder, profile: profile, control: stream, timeoutMs: timeoutMs)
            defer { dataStream.close() }
            let bytes = try dataStream.readAll(timeoutMs: timeoutMs)
            dataStream.close()
            let end = try readReply(on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(end.code) else {
                throw YuanFTPError.protocolError(end.code, end.message)
            }
            return bytes
        } catch {
            // Avoid leaving unread 226/426 replies on the control socket after a failed listing transfer.
            stream.close()
            throw error
        }
    }

    private static func openDataChannelStatic(
        profile: ConnectionProfile,
        on control: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        diag: inout ServerDiagnostics,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws -> DataChannelHolder {
        var ignored = false
        return try openDataChannelStatic(profile: profile, on: control, encoding: &encoding, diag: &diag, epsvUnsupported: &ignored, softYieldFlag: nil, timeoutMs: timeoutMs, log: log)
    }

    private static func openDataChannelStatic(
        profile: ConnectionProfile,
        on control: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        diag: inout ServerDiagnostics,
        epsvUnsupported: inout Bool,
        softYieldFlag: CancelFlag? = nil,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws -> DataChannelHolder {
        let mode = profile.ftpTransferMode

        if mode != .activeOnly {
            if !epsvUnsupported {
                if softYieldFlag?.isCancelled == true { throw CancellationError() }
                var epsvReply: FTPReply?
                do {
                    epsvReply = try sendCommand("EPSV", on: control, encoding: &encoding, timeoutMs: timeoutMs, log: log)
                } catch {
                    if error is CancellationError || control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true || Self.isConnectionDroppedError(error) || !control.isOpen {
                        throw error
                    }
                    epsvUnsupported = true
                }
                if let resp = epsvReply, resp.code == 229,
                   let port = Self.parseEPSVPort(resp.message) {
                    let s = SocketTLSStream()
                    s.cancelFlag = control.cancelFlag
                    do {
                        try s.connect(host: control.peerIP.isEmpty ? profile.host : control.peerIP, port: port, timeoutMs: min(timeoutMs, 3000))
                        diag.activeDataMode = "EPSV"
                        return DataChannelHolder(stream: s, listenerFD: nil)
                    } catch {
                        s.close()
                        if error is CancellationError || control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true { throw CancellationError() }
                        epsvUnsupported = true
                        log(.info, "EPSV 数据通道不可用，本会话自动跳过 EPSV 并直接使用 PASV...")
                    }
                } else {
                    if control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    epsvUnsupported = true
                }
            }

            if softYieldFlag?.isCancelled == true { throw CancellationError() }
            var pasvReply: FTPReply?
            do {
                pasvReply = try sendCommand("PASV", on: control, encoding: &encoding, timeoutMs: timeoutMs, log: log)
            } catch {
                if error is CancellationError || control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true || Self.isConnectionDroppedError(error) || !control.isOpen {
                    throw error
                }
            }
            if let resp = pasvReply, resp.code == 227,
               let (pasvIP, pasvPort) = Self.parsePASVEndpoint(resp.message) {
                let targetIP = Self.resolveEffectivePASVIP(returnedIP: pasvIP, controlPeerIP: control.peerIP, log: log)
                let s = SocketTLSStream()
                s.cancelFlag = control.cancelFlag
                do {
                    try s.connect(host: targetIP, port: pasvPort, timeoutMs: min(timeoutMs, 10000))
                    diag.activeDataMode = "PASV"
                    return DataChannelHolder(stream: s, listenerFD: nil)
                } catch {
                    s.close()
                    if error is CancellationError || control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true { throw CancellationError() }
                    if targetIP != control.peerIP && !control.peerIP.isEmpty {
                        log(.info, "PASV 返回地址 \(targetIP) 不可达，尝试纠偏为对端真实 IP \(control.peerIP)...")
                        let retry = SocketTLSStream()
                        retry.cancelFlag = control.cancelFlag
                        do {
                            try retry.connect(host: control.peerIP, port: pasvPort, timeoutMs: min(timeoutMs, 10000))
                            diag.activeDataMode = "PASV (已纠偏IP)"
                            return DataChannelHolder(stream: retry, listenerFD: nil)
                        } catch {
                            retry.close()
                            if error is CancellationError || control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true { throw CancellationError() }
                        }
                    }
                    if mode == .passiveOnly {
                        throw error
                    }
                    log(.info, "被动模式失败，自动切换为主动模式 (PORT)...")
                }
            } else if mode == .passiveOnly {
                if control.cancelFlag?.isCancelled == true || softYieldFlag?.isCancelled == true { throw CancellationError() }
                throw YuanFTPError.connectionFailed("服务器不支持被动模式 (EPSV/PASV)")
            }
        }

        if softYieldFlag?.isCancelled == true { throw CancellationError() }

        // 3. Active EPRT (IPv6) / PORT (IPv4) fallback with guaranteed FD cleanup on throw.
        var portOut: UInt16 = 0
        let localBind = control.localIP
        let listenFD = localBind.withCString { cIP in
            yuan_tcp_listen(cIP, &portOut)
        }
        guard listenFD >= 0 else {
            throw YuanFTPError.connectionFailed("主动模式本地监听失败")
        }
        var handedOff = false
        defer {
            if !handedOff {
                Darwin.close(listenFD)
            }
        }
        if localBind.contains(":") {
            let cleanIPv6 = localBind.split(separator: "%", maxSplits: 1).first.map(String.init) ?? "::1"
            let eprtCmd = "EPRT |2|\(cleanIPv6)|\(portOut)|"
            let resp = try sendCommand(eprtCmd, on: control, encoding: &encoding, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(resp.code) else {
                throw YuanFTPError.protocolError(resp.code, "主动模式 EPRT 失败：\(resp.message)")
            }
            diag.activeDataMode = "EPRT (IPv6 主动)"
        } else {
            let ipParts = (localBind.isEmpty ? "127.0.0.1" : localBind).split(separator: ".")
            guard ipParts.count == 4 else {
                throw YuanFTPError.connectionFailed("无法构造主动模式 IPv4 PORT 指令")
            }
            let p1 = portOut / 256
            let p2 = portOut % 256
            let portCmd = "PORT \(ipParts.joined(separator: ",")),\(p1),\(p2)"
            let resp = try sendCommand(portCmd, on: control, encoding: &encoding, timeoutMs: timeoutMs, log: log)
            guard (200...299).contains(resp.code) else {
                throw YuanFTPError.protocolError(resp.code, "主动模式 PORT 失败：\(resp.message)")
            }
            diag.activeDataMode = "PORT (主动)"
        }
        handedOff = true
        return DataChannelHolder(stream: SocketTLSStream(), listenerFD: listenFD)
    }

    private static func acceptIfActiveStatic(_ holder: DataChannelHolder, profile: ConnectionProfile, control: SocketTLSStream, timeoutMs: Int32) throws -> SocketTLSStream {
        guard let listenFD = holder.listenerFD else {
            // Passive mode: RFC 4217 requires starting data TLS ONLY after 125/150 is received on the control channel.
            try upgradeDataTLSIfNeededStatic(stream: holder.stream, profile: profile, control: control, timeoutMs: timeoutMs)
            return holder.stream
        }
        let accepted: Int32
        if let flag = control.cancelFlag {
            let cancelCheck: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { ctx in
                guard let ctx else { return 0 }
                return Unmanaged<CancelFlag>.fromOpaque(ctx).takeUnretainedValue().isCancelled ? 1 : 0
            }
            accepted = withExtendedLifetime(flag) {
                yuan_tcp_accept_cancellable(listenFD, timeoutMs, cancelCheck, Unmanaged.passUnretained(flag).toOpaque())
            }
        } else {
            accepted = yuan_tcp_accept(listenFD, timeoutMs)
        }
        if accepted == -ECANCELED {
            throw CancellationError()
        }
        guard accepted >= 0 else {
            throw YuanFTPError.timeout("主动模式等待服务器回连超时")
        }
        let s = SocketTLSStream()
        s.cancelFlag = control.cancelFlag
        s.adopt(fd: accepted)
        try upgradeDataTLSIfNeededStatic(stream: s, profile: profile, control: control, timeoutMs: timeoutMs)
        return s
    }

    private static func upgradeDataTLSIfNeededStatic(stream: SocketTLSStream, profile: ConnectionProfile, control: SocketTLSStream, timeoutMs: Int32) throws {
        guard profile.protocolType == .ftpsExplicit || profile.protocolType == .ftpsImplicit else { return }
        try stream.upgradeToTLS(
            hostname: profile.host,
            trustSelfSigned: profile.trustSelfSignedCert,
            sharedContext: control.exportSSLContext(),
            reuseSessionFrom: control,
            timeoutMs: timeoutMs
        )
    }

    private static func sendOptionalCommand(_ command: String, on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> FTPReply? {
        do {
            return try sendCommand(command, on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        } catch {
            if error is CancellationError || !stream.isOpen || isConnectionDroppedError(error) {
                throw error
            }
            return nil
        }
    }

    private static func sendOptionalCommandBytes(_ rawCommandWithoutCRLF: Data, display: String, on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> FTPReply? {
        do {
            return try sendCommandBytes(rawCommandWithoutCRLF, display: display, on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        } catch {
            if error is CancellationError || !stream.isOpen || isConnectionDroppedError(error) {
                throw error
            }
            return nil
        }
    }

    private static func sendCommand(_ command: String, maskedDisplay: String? = nil, on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> FTPReply {
        let raw = Data(command.utf8)
        return try sendCommandBytes(raw, display: maskedDisplay ?? command, on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
    }

    private static func sendCommandBytes(_ rawCommandWithoutCRLF: Data, display: String, on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> FTPReply {
        var packet = rawCommandWithoutCRLF
        packet.append(contentsOf: [0x0D, 0x0A])
        log(.sent, display)
        do {
            try stream.writeAll(packet, timeoutMs: timeoutMs)
            return try readReply(on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        } catch {
            // Close the control socket on any write/read failure or cancellation so unread replies cannot desynchronize future commands.
            stream.close()
            throw error
        }
    }

    private static func readReply(on stream: SocketTLSStream, encoding: inout RemoteEncodingOption, timeoutMs: Int32, log: @escaping LogCallback) throws -> FTPReply {
        let firstBytes = try stream.readLineBytes(timeoutMs: timeoutMs)
        let firstLine = decodeControlLineStatic(firstBytes, sessionEncoding: encoding)
        log(.received, firstLine)

        let codePrefix = firstLine.prefix(3)
        guard codePrefix.count == 3,
              codePrefix.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let code = Int(codePrefix) else {
            return FTPReply(code: 0, message: firstLine, lines: [firstLine])
        }

        let isMultiline = firstLine.count >= 4 && firstLine[firstLine.index(firstLine.startIndex, offsetBy: 3)] == "-"
        if !isMultiline {
            let msg = firstLine.count > 4 ? String(firstLine.dropFirst(4)) : ""
            if code == 421 || isPendingCommand451(code: code, message: msg) {
                stream.close()
                throw YuanFTPError.protocolError(code, msg.isEmpty ? "服务器连接状态异常" : msg)
            }
            return FTPReply(code: code, message: msg, lines: [firstLine])
        }

        let codeStr = "\(code)"
        let endPrefix = "\(codeStr) "
        var lines = [firstLine]
        var finalMsg = firstLine
        while true {
            let lineBytes = try stream.readLineBytes(timeoutMs: timeoutMs)
            let line = decodeControlLineStatic(lineBytes, sessionEncoding: encoding)
            log(.received, line)
            lines.append(line)
            if line == codeStr {
                finalMsg = ""
                break
            } else if line.hasPrefix(endPrefix) {
                finalMsg = String(line.dropFirst(endPrefix.count))
                break
            }
        }
        if code == 421 || isPendingCommand451(code: code, message: finalMsg) {
            stream.close()
            throw YuanFTPError.protocolError(code, finalMsg.isEmpty ? "服务器连接状态异常" : finalMsg)
        }
        return FTPReply(code: code, message: finalMsg, lines: lines)
    }

    private static func decodeControlLineStatic(_ bytes: Data, sessionEncoding: RemoteEncodingOption) -> String {
        EncodingDetector.decodeMixedLine(bytes, fallback: sessionEncoding)
    }

    /// Navigates to an existing remote path losslessly using detected server encoding,
    /// retrying fallback legacy encodings (UTF-8, GB18030, Big5, Shift-JIS, EUC-KR) on 5xx errors for non-ASCII paths,
    /// and falling back to segment-by-segment mixed-encoding CWD when parent and child folders use different encodings.
    private static func performCWDStatic(
        _ path: String,
        on stream: SocketTLSStream,
        encoding: inout RemoteEncodingOption,
        diag: inout ServerDiagnostics,
        softYieldFlag: CancelFlag? = nil,
        timeoutMs: Int32,
        log: @escaping LogCallback
    ) throws -> FTPReply {
        let normalized = path.precomposedStringWithCanonicalMapping
        let primaryEnc = encoding
        let primaryBytes = normalized.data(using: primaryEnc.stringEncoding) ?? Data(normalized.utf8)
        var cmd = Data("CWD ".utf8)
        cmd.append(primaryBytes)
        let firstReply = try sendCommandBytes(cmd, display: "CWD \(normalized)", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
        if (500...599).contains(firstReply.code) && normalized.utf8.contains(where: { $0 >= 0x80 }) {
            if softYieldFlag?.isCancelled == true { throw CancellationError() }
            let commonFallbacks: [RemoteEncodingOption] = [.utf8, .gb18030]
            let secondaryFallbacks: [RemoteEncodingOption] = [.big5, .shiftJIS, .eucKR]
            let allFallbacks: [RemoteEncodingOption] = commonFallbacks + secondaryFallbacks
            var tried: [Data] = [primaryBytes]
            for altEnc in commonFallbacks where altEnc != primaryEnc {
                if softYieldFlag?.isCancelled == true { throw CancellationError() }
                guard let altBytes = normalized.data(using: altEnc.stringEncoding), !tried.contains(altBytes) else { continue }
                tried.append(altBytes)
                var altCmd = Data("CWD ".utf8)
                altCmd.append(altBytes)
                let altReply = try sendCommandBytes(altCmd, display: "CWD \(normalized) [\(altEnc.shortLabel)]", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
                if (200...299).contains(altReply.code) {
                    encoding = altEnc
                    diag.activeEncoding = altEnc
                    return altReply
                }
            }

            // Mixed-encoding directory tree fallback (e.g. /<GBK parent>/<UTF-8 child>) right after UTF-8/GB18030 full-path attempts.
            let segments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if segments.count >= 2 {
                if softYieldFlag?.isCancelled == true { throw CancellationError() }
                let rootReply = try sendCommand("CWD /", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
                if (200...299).contains(rootReply.code) {
                    let orderedEncs = [primaryEnc] + allFallbacks.filter { $0 != primaryEnc }
                    var lastGoodReply: FTPReply?
                    var allSucceeded = true
                    for seg in segments {
                        var triedSeg: [Data] = []
                        var segReply: FTPReply?
                        for segEnc in orderedEncs {
                            if softYieldFlag?.isCancelled == true { throw CancellationError() }
                            guard let segBytes = seg.data(using: segEnc.stringEncoding), !triedSeg.contains(segBytes) else { continue }
                            triedSeg.append(segBytes)
                            var segCmd = Data("CWD ".utf8)
                            segCmd.append(segBytes)
                            let r = try sendCommandBytes(segCmd, display: "CWD \(seg)", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
                            if (200...299).contains(r.code) {
                                segReply = r
                                break
                            }
                        }
                        if let okReply = segReply {
                            lastGoodReply = okReply
                        } else {
                            allSucceeded = false
                            break
                        }
                    }
                    if allSucceeded, let lastGoodReply {
                        return lastGoodReply
                    }
                    // Server PWD was moved to "/" or an intermediate segment before failing; throw so caller invalidates cached currentPath.
                    throw YuanFTPError.protocolError(firstReply.code, "目录路径不可达（分段回退未完成）：\(normalized)")
                }
            }

            for altEnc in secondaryFallbacks where altEnc != primaryEnc {
                if softYieldFlag?.isCancelled == true { throw CancellationError() }
                guard let altBytes = normalized.data(using: altEnc.stringEncoding), !tried.contains(altBytes) else { continue }
                tried.append(altBytes)
                var altCmd = Data("CWD ".utf8)
                altCmd.append(altBytes)
                let altReply = try sendCommandBytes(altCmd, display: "CWD \(normalized) [\(altEnc.shortLabel)]", on: stream, encoding: &encoding, timeoutMs: timeoutMs, log: log)
                if (200...299).contains(altReply.code) {
                    encoding = altEnc
                    diag.activeEncoding = altEnc
                    return altReply
                }
            }
        }
        return firstReply
    }

    private static func buildRemoteFileArgBytesStatic(item: RemoteItem, fallbackPath: String, encoding: RemoteEncodingOption) -> Data {
        if !item.rawNameBytes.isEmpty {
            return item.rawNameBytes
        }
        let name = (fallbackPath as NSString).lastPathComponent
        return name.data(using: encoding.stringEncoding) ?? Data(name.utf8)
    }

    // MARK: - Static Parsers (Internal/Public for Unit Testing)

    public static func parseEPSVPort(_ reply: String) -> Int? {
        // Example: Entering Extended Passive Mode (|||12345|)
        guard let open = reply.firstIndex(of: "("),
              let close = reply.firstIndex(of: ")"),
              open < close else { return nil }
        let inner = reply[reply.index(after: open)..<close]
        guard let delim = inner.first else { return nil }
        let parts = inner.split(separator: delim, omittingEmptySubsequences: false)
        guard parts.count >= 4, let port = Int(parts[3]), (1...65535).contains(port) else { return nil }
        return port
    }

    public static func parsePASVEndpoint(_ reply: String) -> (ip: String, port: Int)? {
        // Example: Entering Passive Mode (192,168,1,10,195,149)
        guard let open = reply.firstIndex(of: "("),
              let close = reply.firstIndex(of: ")"),
              open < close else { return nil }
        let inner = reply[reply.index(after: open)..<close]
        let nums = inner.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 6 else { return nil }
        let ip = "\(nums[0]).\(nums[1]).\(nums[2]).\(nums[3])"
        let port = nums[4] * 256 + nums[5]
        guard (1...65535).contains(port) else { return nil }
        return (ip, port)
    }

    public static func resolveEffectivePASVIP(returnedIP: String, controlPeerIP: String, log: LogCallback? = nil) -> String {
        guard !controlPeerIP.isEmpty else { return returnedIP }
        if returnedIP == "0.0.0.0" {
            log?(.info, "PASV 返回 0.0.0.0，自动纠偏为对端 IP \(controlPeerIP)")
            return controlPeerIP
        }
        if isPrivateOrLoopbackIPv4(returnedIP) && !isPrivateOrLoopbackIPv4(controlPeerIP) {
            log?(.info, "检测到 NAT 内网 PASV IP \(returnedIP)，自动纠偏为公网控制端 IP \(controlPeerIP)")
            return controlPeerIP
        }
        if returnedIP.hasPrefix("127.") && !controlPeerIP.hasPrefix("127.") {
            log?(.info, "检测到回环 PASV IP \(returnedIP)，自动纠偏为对端 IP \(controlPeerIP)")
            return controlPeerIP
        }
        return returnedIP
    }

    public static func isPrivateOrLoopbackIPv4(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        if p[0] == 10 { return true }
        if p[0] == 127 { return true }
        if p[0] == 172 && (16...31).contains(p[1]) { return true }
        if p[0] == 192 && p[1] == 168 { return true }
        if p[0] == 169 && p[1] == 254 { return true }
        return false
    }
}
