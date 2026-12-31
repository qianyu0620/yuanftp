import Foundation
import CryptoKit

/// Pure Swift AWS Signature V4 S3 client (compatible with AWS S3, MinIO, Alibaba OSS, Tencent COS, Cloudflare R2).
public actor S3ClientEngine: RemoteClient {
    public let profile: ConnectionProfile
    public private(set) var currentPath: String = "/"
    public private(set) var diagnostics = ServerDiagnostics(
        detectedEncoding: .utf8,
        activeEncoding: .utf8,
        isEncodingTentativeASCII: false,
        detectedFormat: .s3,
        timezoneNote: "UTC → 本机时区",
        supportsUTF8: true
    )

    private let timeoutSeconds: Int
    private var secretAccessKey: String = ""
    private var session: URLSession?

    public init(profile: ConnectionProfile, timeoutSeconds: Int = 20) {
        self.profile = profile
        self.timeoutSeconds = max(5, timeoutSeconds)
    }

    deinit {
        session?.invalidateAndCancel()
    }

    public func connectAsWorker(secret: String, seed: RemoteWorkerSeed?, log: @escaping LogCallback) async throws -> String {
        session?.invalidateAndCancel()
        session = Self.makeSession(timeoutSeconds: timeoutSeconds, trustSelfSigned: profile.trustSelfSignedCert)
        self.secretAccessKey = secret
        let startPath = ListingParser.normalizeRemotePath(profile.initialPath)
        currentPath = startPath
        return startPath
    }

    private func activeSession() -> URLSession {
        if let existing = session {
            return existing
        }
        let created = Self.makeSession(timeoutSeconds: timeoutSeconds, trustSelfSigned: profile.trustSelfSignedCert)
        session = created
        return created
    }

    private static func makeSession(timeoutSeconds: Int, trustSelfSigned: Bool) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        cfg.timeoutIntervalForResource = 3600
        return URLSession(
            configuration: cfg,
            delegate: trustSelfSigned ? TrustAllSessionDelegate() : nil,
            delegateQueue: nil
        )
    }

    public func connect(secret: String, log: @escaping LogCallback) async throws -> String {
        session?.invalidateAndCancel()
        session = Self.makeSession(timeoutSeconds: timeoutSeconds, trustSelfSigned: profile.trustSelfSignedCert)
        self.secretAccessKey = secret
        let startPath = ListingParser.normalizeRemotePath(profile.initialPath)
        _ = try await listDirectory(path: startPath, encodingOverride: .utf8, log: log)
        return startPath
    }

    public func disconnect() async {
        secretAccessKey = ""
        session?.invalidateAndCancel()
        session = nil
    }

    public func listDirectory(
        path: String,
        encodingOverride: RemoteEncodingOption,
        log: @escaping LogCallback
    ) async throws -> DirectoryListingResult {
        let normalized = ListingParser.normalizeRemotePath(path)

        // If bucket is empty and path is "/", list available buckets.
        if profile.s3Bucket.trimmingCharacters(in: .whitespaces).isEmpty && normalized == "/" {
            let req = try signedRequest(method: "GET", bucket: "", key: "", queryItems: [], bodyHash: sha256Hex(Data()))
            log(.sent, "S3 ListBuckets \(req.url?.host ?? "")")
            let (data, resp) = try await activeSession().data(for: req)
            try validateHTTPResponse(resp, data: data, log: log)
            let buckets = S3XMLParser.parseBuckets(data: data)
            currentPath = "/"
            return DirectoryListingResult(path: "/", items: buckets, diagnostics: diagnostics)
        }

        let (bucket, prefix) = resolveBucketAndPrefix(path: normalized)
        var allItems: [RemoteItem] = []
        var continuationToken: String? = nil
        let maxPages = 50

        for page in 0..<maxPages {
            try Task.checkCancellation()
            var queryItems = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "delimiter", value: "/")
            ]
            if !prefix.isEmpty {
                queryItems.append(URLQueryItem(name: "prefix", value: prefix))
            }
            if let token = continuationToken, !token.isEmpty {
                queryItems.append(URLQueryItem(name: "continuation-token", value: token))
            }

            let req = try signedRequest(method: "GET", bucket: bucket, key: "", queryItems: queryItems, bodyHash: sha256Hex(Data()))
            log(.sent, "S3 ListObjectsV2 bucket=\(bucket) prefix=\(prefix)\(page > 0 ? " (page \(page + 1))" : "")")
            let (data, resp) = try await activeSession().data(for: req)
            try validateHTTPResponse(resp, data: data, log: log)

            let pageResult = S3XMLParser.parseObjectsPage(data: data, bucket: bucket, bucketInPath: profile.s3Bucket.trimmingCharacters(in: .whitespaces).isEmpty, prefix: prefix)
            allItems.append(contentsOf: pageResult.items)
            if pageResult.isTruncated, let nextToken = pageResult.nextContinuationToken, !nextToken.isEmpty {
                continuationToken = nextToken
            } else {
                break
            }
        }

        // Deduplicate by path (common prefixes may repeat across pages on some S3 clones)
        var seen = Set<String>()
        var items = allItems.filter { seen.insert($0.path).inserted }
        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        currentPath = normalized
        log(.info, "S3 列出 \(normalized)：\(items.count) 项")
        return DirectoryListingResult(path: normalized, items: items, diagnostics: diagnostics)
    }

    /// Bulk flat `ListObjectsV2` crawl (no delimiter) returning 1,000 objects per HTTP request,
    /// grouped by directory path with intermediate directory entries synthesized for instant S3 indexing.
    /// Returns `true` if any prefix/bucket hit `maxPages` while still truncated.
    @discardableResult
    public func crawlAllForIndex(
        startPrefix: String = "/",
        maxPages: Int = 100,
        onPage: @Sendable ([String: [RemoteItem]]) -> Void
    ) async throws -> Bool {
        let normalized = ListingParser.normalizeRemotePath(startPrefix)
        let configuredBucket = profile.s3Bucket.trimmingCharacters(in: .whitespaces)
        let bucketInPath = configuredBucket.isEmpty
        var anyTruncated = false

        if bucketInPath && normalized == "/" {
            let req = try signedRequest(method: "GET", bucket: "", key: "", queryItems: [], bodyHash: sha256Hex(Data()))
            let (data, resp) = try await activeSession().data(for: req)
            try validateHTTPResponse(resp, data: data) { _, _ in }
            let buckets = S3XMLParser.parseBuckets(data: data)
            if !buckets.isEmpty {
                onPage(["/": buckets])
            }
            for b in buckets {
                try Task.checkCancellation()
                let t = try await crawlSingleBucketForIndex(bucket: b.name, prefix: "", bucketInPath: true, maxPages: maxPages, onPage: onPage)
                if t { anyTruncated = true }
            }
            return anyTruncated
        }

        let (bucket, prefix) = resolveBucketAndPrefix(path: normalized)
        guard !bucket.isEmpty else { return false }
        return try await crawlSingleBucketForIndex(bucket: bucket, prefix: prefix, bucketInPath: bucketInPath, maxPages: maxPages, onPage: onPage)
    }

    private func crawlSingleBucketForIndex(
        bucket: String,
        prefix: String,
        bucketInPath: Bool,
        maxPages: Int,
        onPage: @Sendable ([String: [RemoteItem]]) -> Void
    ) async throws -> Bool {
        var continuationToken: String? = nil
        var emittedAny = false
        var wasTruncated = false

        for page in 0..<maxPages {
            try Task.checkCancellation()
            var queryItems = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "max-keys", value: "1000")
            ]
            if !prefix.isEmpty {
                queryItems.append(URLQueryItem(name: "prefix", value: prefix))
            }
            if let token = continuationToken, !token.isEmpty {
                queryItems.append(URLQueryItem(name: "continuation-token", value: token))
            }
            let req = try signedRequest(method: "GET", bucket: bucket, key: "", queryItems: queryItems, bodyHash: sha256Hex(Data()))
            let (data, resp) = try await activeSession().data(for: req)
            try validateHTTPResponse(resp, data: data) { _, _ in }

            let pageResult = S3XMLParser.parseObjectsPage(data: data, bucket: bucket, bucketInPath: bucketInPath, prefix: "", includeDirectoryMarkers: true)
            var grouped: [String: [RemoteItem]] = [:]
            var seenInDir: [String: Set<String>] = [:]

            func addItem(_ item: RemoteItem, under parentDir: String) {
                let normParent = ListingParser.normalizeRemotePath(parentDir)
                var set = seenInDir[normParent] ?? Set<String>()
                if set.insert(item.path).inserted {
                    seenInDir[normParent] = set
                    grouped[normParent, default: []].append(item)
                }
            }

            for obj in pageResult.items {
                let fullPath = ListingParser.normalizeRemotePath(obj.path)
                let parentDir = ListingParser.parentRemotePath(of: fullPath)
                let name = (fullPath as NSString).lastPathComponent
                if obj.isDirectory {
                    if grouped[fullPath] == nil {
                        grouped[fullPath] = []
                    }
                    if fullPath != "/" {
                        addItem(RemoteItem(name: name, path: fullPath, isDirectory: true, size: 0, modifiedAt: obj.modifiedAt), under: parentDir)
                    }
                } else {
                    let fileItem = RemoteItem(name: name, path: fullPath, isDirectory: false, size: obj.size, modifiedAt: obj.modifiedAt)
                    addItem(fileItem, under: parentDir)
                }

                // Synthesize every ancestor directory node up to "/".
                var cursor = parentDir
                while cursor != "/" {
                    let ancestorParent = ListingParser.parentRemotePath(of: cursor)
                    let dirName = (cursor as NSString).lastPathComponent
                    addItem(RemoteItem(name: dirName, path: cursor, isDirectory: true, size: 0), under: ancestorParent)
                    if ancestorParent == cursor { break }
                    cursor = ancestorParent
                }
            }

            if !grouped.isEmpty {
                emittedAny = true
                onPage(grouped)
            }
            if pageResult.isTruncated, let nextToken = pageResult.nextContinuationToken, !nextToken.isEmpty {
                if page == maxPages - 1 {
                    wasTruncated = true
                }
                continuationToken = nextToken
            } else {
                wasTruncated = false
                break
            }
        }
        if !emittedAny {
            let emptyRoot: String
            if bucketInPath {
                emptyRoot = prefix.isEmpty ? "/\(bucket)" : ListingParser.normalizeRemotePath("/\(bucket)/\(prefix)")
            } else {
                emptyRoot = prefix.isEmpty ? "/" : ListingParser.normalizeRemotePath("/\(prefix)")
            }
            onPage([emptyRoot: []])
        }
        return wasTruncated
    }

    public func downloadFile(
        item: RemoteItem,
        to localURL: URL,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> Int64 {
        let (bucket, key) = resolveBucketAndPrefix(path: item.path, isFile: true)
        guard !bucket.isEmpty else {
            throw YuanFTPError.invalidInput("请先进入具体的 S3 存储桶后再执行下载")
        }
        let fm = FileManager.default
        let localSize: Int64 = {
            guard let attrs = try? fm.attributesOfItem(atPath: localURL.path) else { return 0 }
            return (attrs[.size] as? NSNumber)?.int64Value ?? 0
        }()
        if item.size > 0 && resumeOffset >= item.size && localSize >= item.size {
            progress(item.size, item.size)
            return item.size
        }
        let canResume = resumeOffset > 0 && localSize >= resumeOffset && (item.size <= 0 || resumeOffset < item.size)
        var req = try signedRequest(method: "GET", bucket: bucket, key: key, queryItems: [], bodyHash: sha256Hex(Data()))
        if canResume {
            req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
            log(.sent, "S3 GET /\(bucket)/\(key) Range: bytes=\(resumeOffset)-")
        } else {
            log(.sent, "S3 GET /\(bucket)/\(key)")
        }

        let (asyncBytes, resp) = try await activeSession().bytes(for: req)
        try validateHTTPResponse(resp, data: nil, log: log)

        let httpStatus = (resp as? HTTPURLResponse)?.statusCode ?? 200
        let startOffset: Int64 = (canResume && httpStatus == 206) ? resumeOffset : 0
        let expectedTotal: Int64
        if resp.expectedContentLength > 0 {
            expectedTotal = startOffset + resp.expectedContentLength
        } else {
            expectedTotal = item.size
        }

        let dir = localURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if startOffset == 0 {
            fm.createFile(atPath: localURL.path, contents: nil)
        }

        guard let handle = try? FileHandle(forWritingTo: localURL) else {
            throw YuanFTPError.ioError("无法写入本地文件 \(localURL.lastPathComponent)")
        }
        defer { try? handle.close() }
        if startOffset > 0 {
            try handle.seek(toOffset: UInt64(startOffset))
            if localSize > startOffset {
                try handle.truncate(atOffset: UInt64(startOffset))
            }
        }

        var written = startOffset
        let chunkLimit = 131_072
        var buffer = Data()
        buffer.reserveCapacity(chunkLimit)
        progress(written, expectedTotal)

        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= chunkLimit {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress(written, expectedTotal)
            }
        }
        if !buffer.isEmpty {
            try Task.checkCancellation()
            try handle.write(contentsOf: buffer)
            written += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: false)
        }
        progress(written, max(written, expectedTotal))

        if AppSettings.shared.threadSafePreserveRemoteTimestamp, let mdate = item.modifiedAt {
            TimeCalibrator.applyModificationDate(mdate, toLocalURL: localURL)
        }
        return written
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
        guard length > 0 else { return 0 }
        let endByte = startOffset + length - 1
        let (bucket, key) = resolveBucketAndPrefix(path: item.path, isFile: true)
        var req = try signedRequest(method: "GET", bucket: bucket, key: key, queryItems: [], bodyHash: sha256Hex(Data()))
        req.setValue("bytes=\(startOffset)-\(endByte)", forHTTPHeaderField: "Range")
        log(.sent, "S3 GET /\(bucket)/\(key) Range: bytes=\(startOffset)-\(endByte)")
        let (asyncBytes, resp) = try await activeSession().bytes(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw YuanFTPError.connectionFailed("无效的 S3 响应")
        }
        log(.received, "S3 HTTP \(http.statusCode)")
        if http.statusCode == 200 {
            throw YuanFTPError.notSupported("S3 服务端未返回 206 分段响应")
        }
        guard http.statusCode == 206 else {
            var errData = Data()
            for try await b in asyncBytes {
                errData.append(b)
                if errData.count >= 512 { break }
            }
            let bodyMsg = String(data: errData, encoding: .utf8)?.prefix(200) ?? ""
            throw YuanFTPError.protocolError(http.statusCode, String(bodyMsg))
        }
        guard let handle = try? FileHandle(forWritingTo: localFileURL) else {
            throw YuanFTPError.ioError("无法写入分段目标文件")
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(writeOffset))

        let chunkLimit = 262_144
        var buffer = Data()
        buffer.reserveCapacity(chunkLimit)
        var received: Int64 = 0

        for try await byte in asyncBytes {
            if received >= length { break }
            buffer.append(byte)
            if buffer.count >= chunkLimit {
                try Task.checkCancellation()
                let allow = Int(min(Int64(buffer.count), length - received))
                if allow < buffer.count {
                    try handle.write(contentsOf: buffer.prefix(allow))
                } else {
                    try handle.write(contentsOf: buffer)
                }
                received += Int64(allow)
                buffer.removeAll(keepingCapacity: true)
                progress(received)
            }
        }
        if !buffer.isEmpty && received < length {
            try Task.checkCancellation()
            let allow = Int(min(Int64(buffer.count), length - received))
            if allow < buffer.count {
                try handle.write(contentsOf: buffer.prefix(allow))
            } else {
                try handle.write(contentsOf: buffer)
            }
            received += Int64(allow)
            buffer.removeAll(keepingCapacity: false)
            progress(received)
        }
        return received
    }

    public func uploadFile(
        from localURL: URL,
        toRemotePath remotePath: String,
        resumeOffset: Int64,
        progress: @escaping ProgressCallback,
        log: @escaping LogCallback
    ) async throws -> UploadOutcome {
        let (bucket, key) = resolveBucketAndPrefix(path: remotePath, isFile: true)
        guard !bucket.isEmpty, !key.isEmpty else {
            throw YuanFTPError.invalidInput("请先进入具体的 S3 存储桶后再执行上传")
        }
        let resolvedLocalURL = localURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedLocalURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let bodyHash = try await Self.sha256HexStreamingOffActor(fileURL: resolvedLocalURL)
        var req = try signedRequest(method: "PUT", bucket: bucket, key: key, queryItems: [], bodyHash: bodyHash)
        req.setValue("\(totalBytes)", forHTTPHeaderField: "Content-Length")

        progress(0, totalBytes)
        log(.sent, "S3 PUT /\(bucket)/\(key) (\(totalBytes) B)")
        let (respData, resp) = try await activeSession().upload(for: req, fromFile: resolvedLocalURL)
        try validateHTTPResponse(resp, data: respData, log: log)
        progress(totalBytes, totalBytes)
        return UploadOutcome(remotePath: remotePath, bytesSent: totalBytes, verifiedByServer: true, verificationNote: "S3 HTTP 200 确认")
    }

    public func createDirectory(path: String, log: @escaping LogCallback) async throws {
        let (bucket, rawPrefix) = resolveBucketAndPrefix(path: path, isFile: false)
        guard !bucket.isEmpty, !rawPrefix.isEmpty else {
            throw YuanFTPError.invalidInput("请先进入具体的 S3 存储桶后再创建文件夹")
        }
        let key = rawPrefix.hasSuffix("/") ? rawPrefix : rawPrefix + "/"
        var req = try signedRequest(method: "PUT", bucket: bucket, key: key, queryItems: [], bodyHash: sha256Hex(Data()))
        req.httpBody = Data()
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        log(.sent, "S3 MKDIR /\(bucket)/\(key)")
        let (data, resp) = try await activeSession().data(for: req)
        try validateHTTPResponse(resp, data: data, log: log)
    }

    public func deleteItem(item: RemoteItem, log: @escaping LogCallback) async throws {
        let (bucket, rawKey) = resolveBucketAndPrefix(path: item.path, isFile: !item.isDirectory)
        guard !bucket.isEmpty, !rawKey.isEmpty else {
            throw YuanFTPError.invalidInput("请先进入具体的 S3 存储桶后再执行删除（已阻止误删存储桶）")
        }
        if item.isDirectory {
            let prefix = rawKey.hasSuffix("/") ? rawKey : rawKey + "/"
            var continuationToken: String? = nil
            var keysToDelete: [String] = []
            for _ in 0..<200 {
                try Task.checkCancellation()
                var queryItems = [
                    URLQueryItem(name: "list-type", value: "2"),
                    URLQueryItem(name: "prefix", value: prefix),
                    URLQueryItem(name: "max-keys", value: "1000")
                ]
                if let token = continuationToken, !token.isEmpty {
                    queryItems.append(URLQueryItem(name: "continuation-token", value: token))
                }
                let listReq = try signedRequest(method: "GET", bucket: bucket, key: "", queryItems: queryItems, bodyHash: sha256Hex(Data()))
                let (data, resp) = try await activeSession().data(for: listReq)
                try validateHTTPResponse(resp, data: data, log: log)
                let page = S3XMLParser.parseObjectsPage(data: data, bucket: bucket, bucketInPath: false, prefix: "", includeDirectoryMarkers: true)
                for obj in page.items {
                    let trimmedPath = obj.path.hasPrefix("/") ? String(obj.path.dropFirst()) : obj.path
                    if obj.isDirectory {
                        keysToDelete.append(trimmedPath.hasSuffix("/") ? trimmedPath : trimmedPath + "/")
                    } else if !trimmedPath.isEmpty {
                        keysToDelete.append(trimmedPath)
                    }
                }
                if page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty {
                    continuationToken = next
                } else {
                    break
                }
            }
            if !keysToDelete.contains(prefix) {
                keysToDelete.append(prefix)
            }
            for k in Set(keysToDelete).sorted(by: { $0.count > $1.count }) {
                try Task.checkCancellation()
                let req = try signedRequest(method: "DELETE", bucket: bucket, key: k, queryItems: [], bodyHash: sha256Hex(Data()))
                log(.sent, "S3 DELETE /\(bucket)/\(k)")
                let (data, resp) = try await activeSession().data(for: req)
                try validateHTTPResponse(resp, data: data, log: log)
            }
            return
        }
        let req = try signedRequest(method: "DELETE", bucket: bucket, key: rawKey, queryItems: [], bodyHash: sha256Hex(Data()))
        log(.sent, "S3 DELETE /\(bucket)/\(rawKey)")
        let (data, resp) = try await activeSession().data(for: req)
        try validateHTTPResponse(resp, data: data, log: log)
    }

    public func renameItem(item: RemoteItem, toNewPath newPath: String, log: @escaping LogCallback) async throws {
        throw YuanFTPError.notSupported("S3 暂不支持直接重命名（对象为不可变键）")
    }

    public func sendRawCommand(_ command: String, log: @escaping LogCallback) async throws -> String {
        throw YuanFTPError.notSupported("S3 协议不支持原始 FTP 控制命令")
    }

    // MARK: - AWS Signature V4

    private func resolveBucketAndPrefix(path: String, isFile: Bool = false) -> (bucket: String, key: String) {
        let trimmed = ListingParser.normalizeRemotePath(path)
        let configuredBucket = profile.s3Bucket.trimmingCharacters(in: .whitespaces)
        if !configuredBucket.isEmpty {
            var key = trimmed == "/" ? "" : String(trimmed.dropFirst())
            if !isFile && !key.isEmpty && !key.hasSuffix("/") { key += "/" }
            return (configuredBucket, key)
        }
        // Bucket is first path segment.
        let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first else { return ("", "") }
        let bucket = String(first)
        var key = parts.count > 1 ? String(parts[1]) : ""
        if !isFile && !key.isEmpty && !key.hasSuffix("/") { key += "/" }
        return (bucket, key)
    }

    private func buildBaseURL(bucket: String) throws -> URL {
        let epRaw = profile.s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultEndpoint = "https://s3.\(profile.s3Region.isEmpty ? "us-east-1" : profile.s3Region).amazonaws.com"
        let epLower = epRaw.lowercased()
        let chosen = epRaw.isEmpty
            ? defaultEndpoint
            : ((epLower.hasPrefix("http://") || epLower.hasPrefix("https://")) ? epRaw : "https://\(epRaw)")
        guard var comps = URLComponents(string: chosen) else {
            throw YuanFTPError.invalidInput("无效的 S3 Endpoint：\(chosen)")
        }
        if !bucket.isEmpty && !profile.s3UsePathStyle, let host = comps.host {
            comps.host = "\(bucket).\(host)"
        }
        guard let url = comps.url else {
            throw YuanFTPError.invalidInput("无法构造 S3 URL")
        }
        return url
    }

    public func signedRequest(
        method: String,
        bucket: String,
        key: String,
        queryItems: [URLQueryItem],
        bodyHash: String,
        now: Date = Date()
    ) throws -> URLRequest {
        let baseURL = try buildBaseURL(bucket: bucket)
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw YuanFTPError.invalidInput("无效的 S3 URL：\(baseURL.absoluteString)")
        }

        // Build canonical URI path (preserving any non-root base path from endpoint)
        var pathSegments: [String] = []
        let basePath = comps.path
        if !basePath.isEmpty && basePath != "/" {
            for seg in basePath.split(separator: "/", omittingEmptySubsequences: true) {
                pathSegments.append(String(seg))
            }
        }
        if profile.s3UsePathStyle && !bucket.isEmpty {
            pathSegments.append(bucket)
        }
        if !key.isEmpty {
            for seg in key.split(separator: "/", omittingEmptySubsequences: false) {
                pathSegments.append(String(seg))
            }
        }
        let encodedSegments = pathSegments.map { Self.awsURIEncode($0) }
        let canonicalURI: String
        if encodedSegments.isEmpty {
            canonicalURI = "/"
        } else {
            canonicalURI = "/" + encodedSegments.joined(separator: "/")
        }
        comps.percentEncodedPath = canonicalURI

        // Canonical query string (sorted lexicographically)
        let encodedQueryPairs: [(String, String)] = queryItems.map { item in
            let k = Self.awsURIEncode(item.name)
            let v = Self.awsURIEncode(item.value ?? "")
            return (k, v)
        }
        let sortedQuery = encodedQueryPairs.sorted { lhs, rhs in
            if lhs.0 == rhs.0 { return lhs.1 < rhs.1 }
            return lhs.0 < rhs.0
        }
        let canonicalQuery = sortedQuery.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        comps.percentEncodedQuery = canonicalQuery.isEmpty ? nil : canonicalQuery

        guard let finalURL = comps.url else {
            throw YuanFTPError.invalidInput("无法构造 S3 请求 URL")
        }

        var request = URLRequest(url: finalURL)
        request.httpMethod = method

        let amzDate = Self.formatAMZDate(now)
        let dateStamp = String(amzDate.prefix(8))
        let schemeLower = finalURL.scheme?.lowercased() ?? "https"
        let rawHost = (comps.percentEncodedHost ?? finalURL.host ?? "").lowercased()
        let normalizedHost = (rawHost.contains(":") && !rawHost.hasPrefix("[")) ? "[\(rawHost)]" : rawHost
        let hostHeader: String
        if let port = finalURL.port {
            let isDefaultPort = (schemeLower == "http" && port == 80) || (schemeLower == "https" && port == 443)
            hostHeader = isDefaultPort ? normalizedHost : "\(normalizedHost):\(port)"
        } else {
            hostHeader = normalizedHost
        }

        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(bodyHash, forHTTPHeaderField: "x-amz-content-sha256")

        if !profile.s3AccessKeyID.isEmpty && !secretAccessKey.isEmpty {
            let region = profile.s3Region.isEmpty ? "us-east-1" : profile.s3Region
            let service = "s3"
            let canonicalHeaders = "host:\(hostHeader)\nx-amz-content-sha256:\(bodyHash)\nx-amz-date:\(amzDate)\n"
            let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
            let canonicalRequest = [
                method,
                canonicalURI,
                canonicalQuery,
                canonicalHeaders,
                signedHeaders,
                bodyHash
            ].joined(separator: "\n")

            let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
            let stringToSign = [
                "AWS4-HMAC-SHA256",
                amzDate,
                scope,
                sha256Hex(Data(canonicalRequest.utf8))
            ].joined(separator: "\n")

            let kDate = hmacSHA256(key: Data("AWS4\(secretAccessKey)".utf8), data: Data(dateStamp.utf8))
            let kRegion = hmacSHA256(key: kDate, data: Data(region.utf8))
            let kService = hmacSHA256(key: kRegion, data: Data(service.utf8))
            let kSigning = hmacSHA256(key: kService, data: Data("aws4_request".utf8))
            let signature = hmacSHA256(key: kSigning, data: Data(stringToSign.utf8)).map { String(format: "%02x", $0) }.joined()

            let authHeader = "AWS4-HMAC-SHA256 Credential=\(profile.s3AccessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        return request
    }

    private func validateHTTPResponse(_ response: URLResponse, data: Data?, log: @escaping LogCallback) throws {
        guard let http = response as? HTTPURLResponse else {
            throw YuanFTPError.connectionFailed("无效的 S3 响应")
        }
        log(.received, "S3 HTTP \(http.statusCode)")
        guard (200...299).contains(http.statusCode) else {
            let bodyMsg = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(300) ?? ""
            throw YuanFTPError.protocolError(http.statusCode, bodyMsg.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: http.statusCode) : String(bodyMsg))
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256HexStreamingOffActor(fileURL: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                throw YuanFTPError.ioError("无法读取本地文件 \(fileURL.lastPathComponent)")
            }
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    private func hmacSHA256(key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: symKey)
        return Data(mac)
    }

    private static func formatAMZDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: date)
    }

    private static func awsURIEncode(_ str: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return str.addingPercentEncoding(withAllowedCharacters: allowed) ?? str
    }
}

private final class TrustAllSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

public enum S3XMLParser {
    private static let isoDateLock = NSLock()
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoStandardFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    fileprivate static func parseISO8601(_ str: String) -> Date? {
        isoDateLock.lock()
        defer { isoDateLock.unlock() }
        if let d = isoFractionalFormatter.date(from: str) { return d }
        return isoStandardFormatter.date(from: str)
    }

    public static func parseBuckets(data: Data) -> [RemoteItem] {
        let delegate = BucketsDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.buckets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public struct ObjectsPageResult: Sendable {
        public let items: [RemoteItem]
        public let isTruncated: Bool
        public let nextContinuationToken: String?
    }

    public static func parseObjectsPage(data: Data, bucket: String, bucketInPath: Bool, prefix: String, includeDirectoryMarkers: Bool = false) -> ObjectsPageResult {
        let delegate = ObjectsDelegate(bucket: bucket, bucketInPath: bucketInPath, prefix: prefix, includeDirectoryMarkers: includeDirectoryMarkers)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return ObjectsPageResult(
            items: delegate.items,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    public static func parseObjects(data: Data, bucket: String, bucketInPath: Bool, prefix: String) -> [RemoteItem] {
        var items = parseObjectsPage(data: data, bucket: bucket, bucketInPath: bucketInPath, prefix: prefix).items
        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return items
    }

    private final class BucketsDelegate: NSObject, XMLParserDelegate {
        var buckets: [RemoteItem] = []
        var curElement = ""
        var curName = ""
        var curDate = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            curElement = elementName
            if elementName == "Bucket" {
                curName = ""
                curDate = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if curElement == "Name" { curName += string }
            if curElement == "CreationDate" { curDate += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "Bucket" {
                let name = curName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    let rawDate = curDate.trimmingCharacters(in: .whitespacesAndNewlines)
                    let dt = S3XMLParser.parseISO8601(rawDate)
                    buckets.append(RemoteItem(name: name, path: "/\(name)", isDirectory: true, size: 0, modifiedAt: dt))
                }
            }
            curElement = ""
        }
    }

    private final class ObjectsDelegate: NSObject, XMLParserDelegate {
        let bucket: String
        let bucketInPath: Bool
        let prefix: String
        let includeDirectoryMarkers: Bool
        var items: [RemoteItem] = []
        var inContents = false
        var inCommonPrefix = false
        var curElement = ""
        var curKey = ""
        var curSize = ""
        var curDate = ""
        var curTruncated = ""
        var curNextToken = ""
        var isTruncated = false
        var nextContinuationToken: String?

        init(bucket: String, bucketInPath: Bool, prefix: String, includeDirectoryMarkers: Bool = false) {
            self.bucket = bucket
            self.bucketInPath = bucketInPath
            self.prefix = prefix
            self.includeDirectoryMarkers = includeDirectoryMarkers
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            curElement = elementName
            if elementName == "Contents" {
                inContents = true; curKey = ""; curSize = ""; curDate = ""
            } else if elementName == "CommonPrefixes" {
                inCommonPrefix = true; curKey = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inContents {
                if curElement == "Key" { curKey += string }
                if curElement == "Size" { curSize += string }
                if curElement == "LastModified" { curDate += string }
            } else if inCommonPrefix && curElement == "Prefix" {
                curKey += string
            } else if curElement == "IsTruncated" {
                curTruncated += string
            } else if curElement == "NextContinuationToken" {
                curNextToken += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "Contents" && inContents {
                inContents = false
                let key = curKey
                if key == prefix || key.isEmpty { return }
                if key.hasSuffix("/") {
                    guard includeDirectoryMarkers else { return }
                    let trimmedKey = String(key.dropLast())
                    guard !trimmedKey.isEmpty else { return }
                    let date = parseS3Date(curDate.trimmingCharacters(in: .whitespacesAndNewlines))
                    let fullPath = bucketInPath ? "/\(bucket)/\(trimmedKey)" : "/\(trimmedKey)"
                    let displayName = (trimmedKey as NSString).lastPathComponent
                    items.append(RemoteItem(name: displayName, path: fullPath, isDirectory: true, size: 0, modifiedAt: date))
                    return
                }
                let displayName = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
                guard !displayName.isEmpty else { return }
                let size = Int64(curSize.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                let date = parseS3Date(curDate.trimmingCharacters(in: .whitespacesAndNewlines))
                let fullPath = bucketInPath ? "/\(bucket)/\(key)" : "/\(key)"
                items.append(RemoteItem(name: displayName, path: fullPath, isDirectory: false, size: size, modifiedAt: date))
            } else if elementName == "CommonPrefixes" && inCommonPrefix {
                inCommonPrefix = false
                let pfx = curKey
                guard pfx != prefix, !pfx.isEmpty else { return }
                var displayName = pfx.hasPrefix(prefix) ? String(pfx.dropFirst(prefix.count)) : pfx
                if displayName.hasSuffix("/") { displayName.removeLast() }
                guard !displayName.isEmpty else { return }
                let trimmedPfx = pfx.hasSuffix("/") ? String(pfx.dropLast()) : pfx
                let fullPath = bucketInPath ? "/\(bucket)/\(trimmedPfx)" : "/\(trimmedPfx)"
                items.append(RemoteItem(name: displayName, path: fullPath, isDirectory: true, size: 0, modifiedAt: nil))
            } else if elementName == "IsTruncated" {
                isTruncated = (curTruncated.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true")
                curTruncated = ""
            } else if elementName == "NextContinuationToken" {
                let tok = curNextToken.trimmingCharacters(in: .whitespacesAndNewlines)
                nextContinuationToken = tok.isEmpty ? nil : tok
                curNextToken = ""
            }
            curElement = ""
        }

        private func parseS3Date(_ str: String) -> Date? {
            S3XMLParser.parseISO8601(str)
        }
    }
}
