import Foundation
import CShim

/// Non-blocking POSIX TCP socket wrapper with optional OpenSSL TLS 1.2/1.3 upgrade and SSL_SESSION reuse.
public final class SocketTLSStream: @unchecked Sendable {
    public private(set) var fd: Int32 = -1
    public private(set) var peerIP: String = ""
    public private(set) var localIP: String = ""
    private let cancelLock = NSLock()
    private var _cancelFlag: CancelFlag?
    public var cancelFlag: CancelFlag? {
        get {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return _cancelFlag
        }
        set {
            cancelLock.lock()
            _cancelFlag = newValue
            cancelLock.unlock()
        }
    }

    public func cancelCurrentOperation() {
        cancelLock.lock()
        let flag = _cancelFlag
        cancelLock.unlock()
        flag?.cancel()
    }

    private var sslCtx: OpaquePointer?
    private var ownsContext: Bool = false
    private var ssl: OpaquePointer?
    private var readBuffer = Data()

    public var isTLSActive: Bool { ssl != nil }
    public var isOpen: Bool { fd >= 0 }

    public init() {}

    public func connect(host: String, port: Int, timeoutMs: Int32 = 15000) throws {
        if cancelFlag?.isCancelled == true {
            throw CancellationError()
        }
        var ipBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let res: Int32
        if let flag = cancelFlag {
            let cancelCheck: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { ctx in
                guard let ctx else { return 0 }
                let cf = Unmanaged<CancelFlag>.fromOpaque(ctx).takeUnretainedValue()
                return cf.isCancelled ? 1 : 0
            }
            res = withExtendedLifetime(flag) {
                host.withCString { cHost in
                    yuan_tcp_connect_cancellable(
                        cHost,
                        UInt16(clamping: port),
                        timeoutMs,
                        &ipBuf,
                        ipBuf.count,
                        cancelCheck,
                        Unmanaged.passUnretained(flag).toOpaque()
                    )
                }
            }
        } else {
            res = host.withCString { cHost in
                yuan_tcp_connect(cHost, UInt16(clamping: port), timeoutMs, &ipBuf, ipBuf.count)
            }
        }
        if res < 0 {
            let err = -res
            if err == ECANCELED {
                throw CancellationError()
            }
            if err == ETIMEDOUT {
                throw YuanFTPError.timeout("连接 \(host):\(port) 超时")
            }
            let msg = String(cString: strerror(err))
            throw YuanFTPError.connectionFailed("\(host):\(port) — \(msg)")
        }
        fd = res
        peerIP = String(cString: ipBuf)
        var localBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if yuan_get_local_ip(fd, &localBuf, localBuf.count) == 0 {
            localIP = String(cString: localBuf)
        }
    }

    public func adopt(fd acceptedFD: Int32) {
        self.fd = acceptedFD
        var ipBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if yuan_get_peer_ip(fd, &ipBuf, ipBuf.count) == 0 {
            peerIP = String(cString: ipBuf)
        }
        var localBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if yuan_get_local_ip(fd, &localBuf, localBuf.count) == 0 {
            localIP = String(cString: localBuf)
        }
    }

    public func upgradeToTLS(
        hostname: String,
        trustSelfSigned: Bool,
        sharedContext: OpaquePointer? = nil,
        reuseSessionFrom: SocketTLSStream? = nil,
        timeoutMs: Int32 = 15000
    ) throws {
        guard fd >= 0 else { throw YuanFTPError.tlsError("Socket 未连接") }
        guard readBuffer.isEmpty else {
            readBuffer.removeAll()
            throw YuanFTPError.tlsError("拒绝 TLS 升级：控制通道存在未消费的明文注入数据")
        }

        let ctx: OpaquePointer
        if let sharedContext {
            ctx = sharedContext
            ownsContext = false
        } else {
            guard let newCtx = SSL_CTX_new(TLS_client_method()) else {
                throw YuanFTPError.tlsError(Self.lastOpenSSLError())
            }
            yuan_ssl_ctx_configure(newCtx, trustSelfSigned ? 1 : 0)
            self.sslCtx = newCtx
            self.ownsContext = true
            ctx = newCtx
        }

        guard let handle = SSL_new(ctx) else {
            throw YuanFTPError.tlsError(Self.lastOpenSSLError())
        }
        var committed = false
        defer {
            if !committed {
                SSL_free(handle)
            }
        }
        SSL_set_fd(handle, fd)
        hostname.withCString { cHost in
            _ = yuan_ssl_set_sni(handle, cHost)
        }
        let hostVerifyOK = hostname.withCString { cHost in
            yuan_ssl_set_hostname_verify(handle, cHost, trustSelfSigned ? 1 : 0)
        }
        if hostVerifyOK == 0 {
            throw YuanFTPError.tlsError("TLS 主机名校验配置失败：\(hostname)")
        }
        if let parentSSL = reuseSessionFrom?.ssl, let session = SSL_get1_session(parentSSL) {
            SSL_set_session(handle, session)
            SSL_SESSION_free(session)
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            ERR_clear_error()
            let rc = SSL_connect(handle)
            if rc == 1 {
                self.ssl = handle
                committed = true
                return
            }
            let sslErr = SSL_get_error(handle, rc)
            let remaining = Int32(max(100, deadline.timeIntervalSinceNow * 1000))
            if deadline.timeIntervalSinceNow <= 0 {
                throw YuanFTPError.tlsError("TLS 握手超时")
            }
            if sslErr == SSL_ERROR_WANT_READ {
                let pr = try waitForSocket(isWrite: 0, remainingMs: remaining)
                if pr <= 0 {
                    throw YuanFTPError.tlsError("TLS 握手等待读取超时")
                }
            } else if sslErr == SSL_ERROR_WANT_WRITE {
                let pr = try waitForSocket(isWrite: 1, remainingMs: remaining)
                if pr <= 0 {
                    throw YuanFTPError.tlsError("TLS 握手等待写入超时")
                }
            } else {
                throw YuanFTPError.tlsError(Self.lastOpenSSLError())
            }
        }
    }

    public func exportSSLContext() -> OpaquePointer? {
        sslCtx
    }

    public func writeAll(_ data: Data, timeoutMs: Int32 = 30000) throws {
        guard fd >= 0 else { throw YuanFTPError.ioError("连接已关闭") }
        guard !data.isEmpty else { return }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var offset = 0
        let total = data.count

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while offset < total {
                let remaining = total - offset
                let chunkLen = min(remaining, 131072)
                let remMs = Int32(max(200, deadline.timeIntervalSinceNow * 1000))
                if deadline.timeIntervalSinceNow <= 0 {
                    throw YuanFTPError.timeout("发送数据超时")
                }
                if let ssl {
                    ERR_clear_error()
                    let written = SSL_write(ssl, base.advanced(by: offset), Int32(chunkLen))
                    if written > 0 {
                        offset += Int(written)
                    } else {
                        let sslErr = SSL_get_error(ssl, written)
                        if sslErr == SSL_ERROR_WANT_WRITE {
                            let pr = try waitForSocket(isWrite: 1, remainingMs: remMs)
                            if pr <= 0 { throw YuanFTPError.timeout("发送 TLS 数据超时") }
                        } else if sslErr == SSL_ERROR_WANT_READ {
                            let pr = try waitForSocket(isWrite: 0, remainingMs: remMs)
                            if pr <= 0 { throw YuanFTPError.timeout("等待 TLS 握手重协商超时") }
                        } else {
                            throw YuanFTPError.tlsError(Self.lastOpenSSLError())
                        }
                    }
                } else {
                    let written = Darwin.send(fd, base.advanced(by: offset), chunkLen, 0)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        let pr = try waitForSocket(isWrite: 1, remainingMs: remMs)
                        if pr <= 0 { throw YuanFTPError.timeout("发送数据超时") }
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        throw YuanFTPError.ioError("发送失败：\(String(cString: strerror(errno)))")
                    }
                }
            }
        }
    }

    /// Reads up to `maxBytes` bytes. Returns empty `Data` on clean EOF.
    public func readSome(maxBytes: Int = 65536, timeoutMs: Int32 = 30000) throws -> Data {
        if !readBuffer.isEmpty {
            let take = min(maxBytes, readBuffer.count)
            let chunk = Data(readBuffer.prefix(take))
            readBuffer.removeFirst(take)
            return chunk
        }
        return try readRawSome(maxBytes: maxBytes, timeoutMs: timeoutMs)
    }

    /// Reads a single CRLF/LF terminated line as raw bytes (without trailing CR/LF).
    public func readLineBytes(timeoutMs: Int32 = 20000, maxLineBytes: Int = 1_048_576) throws -> Data {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            if cancelFlag?.isCancelled == true { throw CancellationError() }
            if let lfIdx = readBuffer.firstIndex(of: 0x0A) {
                var line = Data(readBuffer[readBuffer.startIndex..<lfIdx])
                readBuffer.removeSubrange(readBuffer.startIndex...lfIdx)
                if line.last == 0x0D { line.removeLast() }
                return line
            }
            if readBuffer.count > maxLineBytes {
                readBuffer.removeAll()
                throw YuanFTPError.protocolError(nil, "Server control line too long")
            }
            let remMs = Int32(max(200, deadline.timeIntervalSinceNow * 1000))
            if deadline.timeIntervalSinceNow <= 0 {
                throw YuanFTPError.timeout("等待服务器响应超时")
            }
            let chunk = try readRawSome(maxBytes: 8192, timeoutMs: remMs)
            if chunk.isEmpty {
                if !readBuffer.isEmpty {
                    var line = readBuffer
                    readBuffer.removeAll()
                    if line.last == 0x0D { line.removeLast() }
                    return line
                }
                throw YuanFTPError.connectionFailed("服务器已断开连接")
            }
            readBuffer.append(chunk)
        }
    }

    public func readAll(timeoutMs: Int32 = 30000) throws -> Data {
        var result = Data()
        if !readBuffer.isEmpty {
            result.append(readBuffer)
            readBuffer.removeAll()
        }
        while true {
            if cancelFlag?.isCancelled == true { throw CancellationError() }
            let chunk = try readRawSome(maxBytes: 65536, timeoutMs: timeoutMs)
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        return result
    }

    public func close() {
        if let ssl {
            _ = SSL_shutdown(ssl)
            SSL_free(ssl)
            self.ssl = nil
        }
        if ownsContext, let sslCtx {
            SSL_CTX_free(sslCtx)
            self.sslCtx = nil
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll()
    }

    deinit {
        close()
    }

    private func readRawSome(maxBytes: Int, timeoutMs: Int32) throws -> Data {
        guard fd >= 0 else { return Data() }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)

        while true {
            if cancelFlag?.isCancelled == true { throw CancellationError() }
            let remMs = Int32(max(200, deadline.timeIntervalSinceNow * 1000))
            if deadline.timeIntervalSinceNow <= 0 {
                throw YuanFTPError.timeout("读取数据超时")
            }
            if let ssl {
                ERR_clear_error()
                let n = SSL_read(ssl, &buf, Int32(maxBytes))
                if n > 0 {
                    return Data(buf[0..<Int(n)])
                }
                let sslErr = SSL_get_error(ssl, n)
                if sslErr == SSL_ERROR_ZERO_RETURN {
                    return Data()
                } else if sslErr == SSL_ERROR_WANT_READ {
                    let pr = try waitForSocket(isWrite: 0, remainingMs: remMs)
                    if pr <= 0 { throw YuanFTPError.timeout("读取 TLS 数据超时") }
                } else if sslErr == SSL_ERROR_WANT_WRITE {
                    let pr = try waitForSocket(isWrite: 1, remainingMs: remMs)
                    if pr <= 0 { throw YuanFTPError.timeout("等待 TLS 写入超时") }
                } else if sslErr == SSL_ERROR_SYSCALL {
                    if n == 0 {
                        // Clean EOF without close_notify (common on vsftpd/IIS)
                        return Data()
                    }
                    let err = errno
                    if err == 0 && ERR_peek_error() == 0 {
                        return Data()
                    }
                    if err == EINTR {
                        continue
                    }
                    if ERR_peek_error() != 0 {
                        throw YuanFTPError.tlsError(Self.lastOpenSSLError())
                    }
                    throw YuanFTPError.ioError("读取 TLS 数据失败：\(String(cString: strerror(err)))")
                } else {
                    throw YuanFTPError.tlsError(Self.lastOpenSSLError())
                }
            } else {
                let n = Darwin.recv(fd, &buf, maxBytes, 0)
                if n > 0 {
                    return Data(buf[0..<n])
                } else if n == 0 {
                    return Data()
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    let pr = try waitForSocket(isWrite: 0, remainingMs: remMs)
                    if pr <= 0 { throw YuanFTPError.timeout("读取数据超时") }
                } else if errno == EINTR {
                    continue
                } else {
                    throw YuanFTPError.ioError("读取失败：\(String(cString: strerror(errno)))")
                }
            }
        }
    }

    /// Slices blocking `poll()` waits into <=50ms increments so task cancellation aborts promptly.
    private func waitForSocket(isWrite: Int32, remainingMs: Int32) throws -> Int32 {
        var left = max(0, remainingMs)
        while left > 0 {
            if cancelFlag?.isCancelled == true { throw CancellationError() }
            let slice = min(left, 50)
            let pr = yuan_poll_fd(fd, isWrite, slice)
            if cancelFlag?.isCancelled == true { throw CancellationError() }
            if pr != 0 { return pr }
            left -= slice
        }
        return 0
    }

    private static func lastOpenSSLError() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        yuan_ssl_last_error(&buf, buf.count)
        return String(cString: buf)
    }
}
