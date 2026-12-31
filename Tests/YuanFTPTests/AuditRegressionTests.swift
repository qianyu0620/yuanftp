import Foundation
import Testing
import Darwin
import CryptoKit
import CShim
@testable import YuanFTPCore

@Suite struct AuditRegressionTests {

    // MARK: - CShim / local_index_engine.c

    @Test func yfl4EmptyExcludedPrefixDoesNotExcludeFilesAndRejectsMisalignedBlob() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuan_audit_yfl4_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("hello".utf8).write(to: root.appendingPathComponent("sample.txt"))

        var buf = YFL4RawBuffer()
        let empty = strdup("")!
        defer { free(empty) }
        var excluded: [UnsafePointer<CChar>?] = [UnsafePointer(empty)]
        let rc = root.path.withCString { cRoot in
            excluded.withUnsafeMutableBufferPointer { exBuf in
                yuan_yfl4_crawl_root(cRoot, 0, 2, exBuf.baseAddress, exBuf.count, nil, nil, nil, &buf)
            }
        }
        defer { yuan_yfl4_free_buffer(&buf) }
        #expect(rc == 0)
        #expect(buf.entryCount >= 1)

        var hdr = YFL4Header()
        #expect(yuan_yfl4_validate_blob(buf.data, buf.size, &hdr) == 0)

        // Corrupt dirOffsetsOff alignment (must be 8-byte aligned).
        var badData = Data(bytes: buf.data, count: buf.size)
        badData.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: YFL4Header.self)
            p.pointee.dirOffsetsOff += 1
        }
        let badRC = badData.withUnsafeBytes { raw in
            yuan_yfl4_validate_blob(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), raw.count, &hdr)
        }
        #expect(badRC == -1)
    }

    @Test func yfl4ConcurrentCrawlCancelDoesNotDeadlock() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuan_audit_cancel_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for i in 0..<40 {
            let sub = root.appendingPathComponent("dir_\(i)", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: sub.appendingPathComponent("file.txt"))
        }

        final class CancelBox: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func shouldCancel() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count >= 2 ? 1 : 0
            }
        }
        let box = CancelBox()
        let cancelFn: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { ctx in
            guard let ctx else { return 0 }
            return Unmanaged<CancelBox>.fromOpaque(ctx).takeUnretainedValue().shouldCancel()
        }
        var buf = YFL4RawBuffer()
        let start = Date()
        let rc = root.path.withCString { cRoot in
            yuan_yfl4_crawl_root(cRoot, 0, 4, nil, 0, cancelFn, nil, Unmanaged.passUnretained(box).toOpaque(), &buf)
        }
        defer { yuan_yfl4_free_buffer(&buf) }
        let elapsed = Date().timeIntervalSince(start)
        #expect(rc == 0)
        #expect(elapsed < 2.0)
    }

    // MARK: - CredentialVault

    @Test func credentialVaultPreservesCorruptVaultAndUses0600Permissions() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yuan_audit_vault_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let vault = CredentialVault(directoryURL: dir)
        vault.setSecret("secret-alpha", for: "acct-1")
        #expect(vault.getSecret(for: "acct-1") == "secret-alpha")

        let keyURL = dir.appendingPathComponent(".vault.key")
        let encURL = dir.appendingPathComponent("credentials.enc")
        let keyMode = (try fm.attributesOfItem(atPath: keyURL.path)[.posixPermissions] as? NSNumber)?.intValue
        let encMode = (try fm.attributesOfItem(atPath: encURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(keyMode == 0o600)
        #expect(encMode == 0o600)

        let originalKeyData = try Data(contentsOf: keyURL)
        // Corrupt credentials.enc and verify setSecret/removeSecret refuse to overwrite it or regenerate the key.
        let garbage = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02])
        try garbage.write(to: encURL, options: .atomic)

        vault.setSecret("new-secret", for: "acct-2")
        vault.removeSecret(for: "acct-1")
        #expect(try Data(contentsOf: encURL) == garbage)
        #expect(try Data(contentsOf: keyURL) == originalKeyData)

        // Missing key while credentials.enc exists must also refuse to overwrite .vault.key.
        try fm.removeItem(at: keyURL)
        vault.setSecret("other", for: "acct-3")
        #expect(!fm.fileExists(atPath: keyURL.path))
        #expect(try Data(contentsOf: encURL) == garbage)
    }

    // MARK: - LocalSearchIndexStore

    @Test func localSearchIndexDeleteRecreateNoDuplicatesAndRecreatedSubdirVisible() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuan_audit_lidx_\(UUID().uuidString)", isDirectory: true)
        let cacheFile = root.appendingPathComponent("local_index_v4.bin")
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let nestedDir = workDir.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let fileA = workDir.appendingPathComponent("report.txt")
        let nestedFile = nestedDir.appendingPathComponent("child.txt")
        try Data("v1".utf8).write(to: fileA)
        try Data("c1".utf8).write(to: nestedFile)
        defer { try? fm.removeItem(at: root) }

        let store = LocalSearchIndexStore(storageURL: cacheFile)
        store.ingestSyntheticEntries(parentPath: workDir.path, names: ["report.txt", "nested"], isDirectory: false)
        store.ingestSyntheticEntries(parentPath: nestedDir.path, names: ["child.txt"], isDirectory: false)
        store.saveToDiskNow()

        // Delete & recreate report.txt -> must appear exactly ONCE after compaction.
        store.removePath(fileA.path)
        store.upsertPath(fileA.path, isDirectory: false)
        store.saveToDiskNow()
        let reportHits = store.search(query: "report.txt", preferredRoot: workDir.path, showHidden: false, includeSpotlight: false, limit: 20)
        #expect(reportHits.filter { $0.path.hasSuffix("/report.txt") }.count == 1)

        // Delete nested directory then recreate child.txt inside it -> must still be searchable.
        store.removePath(nestedDir.path)
        store.upsertPath(nestedDir.path, isDirectory: true)
        store.upsertPath(nestedFile.path, isDirectory: false)
        store.saveToDiskNow()
        let childHits = store.search(query: "child.txt", preferredRoot: workDir.path, showHidden: false, includeSpotlight: false, limit: 20)
        #expect(childHits.contains { $0.path.hasSuffix("/nested/child.txt") })
    }

    @Test func localSearchIndexReconcileDirectoryMaintainsAccurateCount() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuan_audit_reconcile_\(UUID().uuidString)", isDirectory: true)
        let cacheFile = root.appendingPathComponent("idx.bin")
        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let f1 = dataDir.appendingPathComponent("a.txt")
        let f2 = dataDir.appendingPathComponent("b.txt")
        try Data("1".utf8).write(to: f1)
        try Data("2".utf8).write(to: f2)

        let store = LocalSearchIndexStore(storageURL: cacheFile)
        store.ingestSyntheticEntries(parentPath: dataDir.path, names: ["a.txt", "b.txt"], isDirectory: false)
        #expect(store.entryCount == 2)

        // Remove a.txt from disk & delta, add c.txt on disk, then reconcile.
        try fm.removeItem(at: f1)
        store.removePath(f1.path)
        try Data("3".utf8).write(to: dataDir.appendingPathComponent("c.txt"))
        _ = store.reconcileDirectory(dataDir.path, showHidden: false)
        #expect(store.entryCount == 2)
    }

    // MARK: - RemoteSearchIndexStore & LocalFolderSizeStore

    @Test func remoteSearchIndexRemoveSubtreeRemovesFolderFromParent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_audit_ridx_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let key = "ftp://demo@example.invalid:21"
        let subFolder = RemoteItem(name: "sub", path: "/root/sub", isDirectory: true, size: 0)
        let keepFile = RemoteItem(name: "keep.txt", path: "/root/keep.txt", isDirectory: false, size: 100)
        let nested = RemoteItem(name: "inner.bin", path: "/root/sub/inner.bin", isDirectory: false, size: 500)

        store.updateDirectory(serverKey: key, dirPath: "/root", items: [subFolder, keepFile], persist: false)
        store.updateDirectory(serverKey: key, dirPath: "/root/sub", items: [nested], persist: true)
        #expect(store.cachedItems(serverKey: key, dirPath: "/root")?.count == 2)

        store.removeSubtree(serverKey: key, pathPrefix: "/root/sub", persist: true)
        let remaining = store.cachedItems(serverKey: key, dirPath: "/root") ?? []
        #expect(remaining.count == 1)
        #expect(remaining.first?.name == "keep.txt")
        #expect(store.search(serverKey: key, query: "sub", limit: 20).isEmpty)
    }

    @Test func localFolderSizeStoreReturnsNilWhenMaxEntriesExceeded() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yuan_audit_size_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for i in 0..<5 {
            try Data(repeating: 1, count: 10).write(to: dir.appendingPathComponent("f\(i).bin"))
        }
        #expect(LocalFolderSizeStore.calculateDirectorySize(at: dir, maxEntries: 2) == nil)
        #expect(LocalFolderSizeStore.calculateDirectorySize(at: dir, maxEntries: 20) == 50)
    }

    // MARK: - ListingParser & TimeCalibrator

    @Test func mlsdDirectorySymlinkWithUnixModeAndUnixLeadingSpace() {
        let mlsd = "type=OS.unix=slink;unix.mode=0777;perm=el;modify=20261229120000; linked-dir\r\n"
        let parsedMLSD = ListingParser.parse(rawData: Data(mlsd.utf8), currentPath: "/", isMLSD: true, encodingOverride: .utf8)
        #expect(parsedMLSD.items.count == 1)
        #expect(parsedMLSD.items[0].isSymlink == true)
        #expect(parsedMLSD.items[0].isDirectory == true)
        #expect(parsedMLSD.items[0].permissions == "0777")

        let unixLine = "-rw-r--r-- 1 user group 42 Dec 29 12:00  leading.txt\r\n"
        let parsedUnix = ListingParser.parse(rawData: Data(unixLine.utf8), currentPath: "/", isMLSD: false, encodingOverride: .utf8)
        #expect(parsedUnix.items.count == 1)
        #expect(parsedUnix.items[0].name == " leading.txt")
    }

    @Test func timeCalibratorNewYearRolloverAndLeapDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!

        // Dec 31 18:00 UTC (Jan 1 02:00 UTC+8) -> file listed as "Jan 1 02:00" must be 2026, not 2025.
        let nyeRef = cal.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 18, minute: 0))!
        let nyeParsed = TimeCalibrator.parseUnixDate(monthToken: "Jan", dayToken: "1", thirdToken: "02:00", referenceDate: nyeRef)!
        #expect(cal.component(.year, from: nyeParsed) == 2026)

        // Feb 28 2025 -> "Feb 29 14:00" must resolve to 2024-02-29, not silently roll to 2025-03-01.
        let nonLeapRef = cal.date(from: DateComponents(year: 2025, month: 2, day: 28, hour: 12, minute: 0))!
        let leapParsed = TimeCalibrator.parseUnixDate(monthToken: "Feb", dayToken: "29", thirdToken: "14:00", referenceDate: nonLeapRef)!
        #expect(cal.component(.year, from: leapParsed) == 2024)
        #expect(cal.component(.month, from: leapParsed) == 2)
        #expect(cal.component(.day, from: leapParsed) == 29)
    }

    // MARK: - FTPClientEngine

    @Test func ftpPWDUnescapesDoubleQuotesAndStopsAtClosingQuote() {
        #expect(FTPClientEngine.parsePWDReplyMessage(#""/home" is "current" directory"#) == "/home")
        #expect(FTPClientEngine.parsePWDReplyMessage(#""/dir ""quoted""" is current"#) == #"/dir "quoted""#)
    }

    // MARK: - S3ClientEngine

    @Test func s3XMLPreservesWhitespaceKeysAndCrossSchemeNonDefaultPort() async throws {
        let xml = """
        <ListBucketResult>
          <IsTruncated>false</IsTruncated>
          <Contents><Key> spaced.txt </Key><Size>12</Size><LastModified>2026-12-29T10:00:00Z</LastModified></Contents>
          <CommonPrefixes><Prefix> dir /</Prefix></CommonPrefixes>
        </ListBucketResult>
        """
        let items = S3XMLParser.parseObjects(data: Data(xml.utf8), bucket: "demo", bucketInPath: false, prefix: "")
        #expect(items.contains { $0.name == " spaced.txt " && !$0.isDirectory })
        #expect(items.contains { $0.name == " dir " && $0.isDirectory })

        let profile = ConnectionProfile(
            name: "S3Port",
            protocolType: .s3,
            host: "127.0.0.1",
            port: 443,
            s3Endpoint: "http://127.0.0.1:443/prefix",
            s3Region: "us-east-1",
            s3Bucket: "bucket",
            s3UsePathStyle: true,
            s3AccessKeyID: "AKIAEXAMPLE"
        )
        let s3 = S3ClientEngine(profile: profile)
        let req = try await s3.signedRequest(method: "GET", bucket: "bucket", key: "a.txt", queryItems: [], bodyHash: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(req.value(forHTTPHeaderField: "Host") == "127.0.0.1:443")
        #expect(req.url?.path == "/prefix/bucket/a.txt")
    }

    // MARK: - TFTPClientEngine

    @Test func tftpFallsBackTo512BytesWithoutOACK() async throws {
        // Minimal RFC 1350 UDP server that ignores options and sends 1024 + 10 = 1034 bytes in 512-byte blocks.
        let payload = Data((0..<1034).map { UInt8($0 % 251) })
        let serverFD = socket(AF_INET, SOCK_DGRAM, 0)
        #expect(serverFD >= 0)
        defer { Darwin.close(serverFD) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)

        var sinLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(serverFD, $0, &sinLen)
            }
        }
        let port = Int(UInt16(bigEndian: bindAddr.sin_port))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(serverFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let serverTask = Task.detached {
            var buf = [UInt8](repeating: 0, count: 2048)
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let rn = recvfrom(serverFD, &buf, buf.count, 0, withUnsafeMutablePointer(to: &clientAddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 } }, &clientLen)
            guard rn > 2 else { return }

            var offset = 0
            var block: UInt16 = 1
            while true {
                let take = min(512, payload.count - offset)
                var pkt = Data([0, 3, UInt8(block >> 8), UInt8(block & 0xFF)])
                if take > 0 { pkt.append(payload[offset..<(offset + take)]) }
                _ = pkt.withUnsafeBytes { raw in
                    withUnsafePointer(to: &clientAddr) { aPtr in
                        aPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            sendto(serverFD, raw.baseAddress, pkt.count, 0, saPtr, clientLen)
                        }
                    }
                }
                offset += take
                // Wait for ACK
                var ackBuf = [UInt8](repeating: 0, count: 64)
                var dummy = sockaddr_storage()
                var dLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                _ = recvfrom(serverFD, &ackBuf, ackBuf.count, 0, withUnsafeMutablePointer(to: &dummy) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 } }, &dLen)
                if take < 512 { break }
                block &+= 1
            }
        }

        let profile = ConnectionProfile(name: "TFTP", protocolType: .tftp, host: "127.0.0.1", port: port, tftpBlockSize: 1468)
        let client = TFTPClientEngine(profile: profile, timeoutSeconds: 2)
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_audit_tftp_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let received = try await client.getFile(remoteFilename: "firmware.bin", to: outURL, progress: { _, _ in }, log: { _, _ in })
        await serverTask.value
        #expect(received == Int64(payload.count))
        #expect(try Data(contentsOf: outURL) == payload)
    }

    // MARK: - Subscription Acknowledgement

    @Test func acknowledgedIncompleteSubscriptionClearsAlert() {
        let sub = SubscribedFolder(serverKey: "ftp://demo@example.invalid:21", serverDisplayName: "Demo", path: "/docs", folderName: "docs")
        var res = SubscribedFolderCheckResult(
            subscription: sub,
            errorMessage: "timeout",
            scannedDirectoryCount: 0,
            failedPaths: ["/docs"],
            isTruncated: true
        )
        #expect(res.hasIncompleteWarning == true)
        #expect(res.hasNotableAlert == true)

        res.errorMessage = nil
        res.failedPaths = []
        res.isTruncated = false
        res.isAcknowledged = true
        #expect(res.hasIncompleteWarning == false)
        #expect(res.hasNotableAlert == false)
    }

    // MARK: - Round-2 Adversarial Audit Regression Tests

    @Test func socketTLSRejectsPreTLSBufferedPlaintextInjection() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer {
            Darwin.close(fds[1])
        }
        let injected = Data("234 AUTH TLS\r\n200 INJECTED\r\n".utf8)
        _ = injected.withUnsafeBytes { raw in
            Darwin.send(fds[1], raw.baseAddress, raw.count, 0)
        }
        let stream = SocketTLSStream()
        stream.adopt(fd: fds[0])
        defer { stream.close() }
        let line = try stream.readLineBytes(timeoutMs: 1000)
        #expect(String(data: line, encoding: .utf8) == "234 AUTH TLS")
        var didThrowTLS = false
        do {
            try stream.upgradeToTLS(hostname: "example.invalid", trustSelfSigned: true, timeoutMs: 1000)
        } catch YuanFTPError.tlsError {
            didThrowTLS = true
        }
        #expect(didThrowTLS)
    }

    @Test func encodingDetectorPreservesUTF8SymbolsScriptsAndNFD() {
        for sample in ["1920×1080.png", "©2026.txt", "±0.5mm.pdf", "Привет.txt", "Αθήνα.pdf", "re\u{0301}sume\u{0301}.pdf"] {
            let det = EncodingDetector.detect(bytes: Data(sample.utf8), serverClaimsUTF8: true)
            #expect(det.encoding == .utf8)
        }
        let ouluBytes = Data([0xC5, 0xB7, 0xC2, 0xB6])
        let zhengluBytes = Data([0xD6, 0xA3, 0xC2, 0xAF])
        #expect(EncodingDetector.detect(bytes: ouluBytes, serverClaimsUTF8: true).encoding == .gb18030)
        #expect(EncodingDetector.detect(bytes: zhengluBytes, serverClaimsUTF8: true).encoding == .gb18030)
    }

    @Test func listingParserNormalizesRepeatedSlashesAndDynamicUnixAnchors() {
        #expect(ListingParser.normalizeRemotePath("///a//b///") == "/a/b")
        let listing = """
        drwxr-xr-x 2 alice domain users 4096 Dec 28 15:30 Reports
        brw-rw---- 1 root disk 8, 0 Dec 28 15:30 sda
        -rw-r--r-- 1 owner 12345 Dec 28 15:30 groupless.txt
        -rw-r--r-- 1 root root 12345 2026-12-28 15:30 my file.txt
        """.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        let parsed = ListingParser.parse(rawData: Data(listing.utf8), currentPath: "/", isMLSD: false, encodingOverride: .utf8)
        let byName = Dictionary(uniqueKeysWithValues: parsed.items.map { ($0.name, $0) })
        #expect(byName["Reports"]?.isDirectory == true)
        #expect(byName["Reports"]?.size == 4096)
        #expect(byName["sda"]?.size == 0)
        #expect(byName["groupless.txt"]?.size == 12345)
        #expect(byName["my file.txt"]?.size == 12345)
    }

    @Test func fuzzyMatcherPinyinSplitsASCIIDigitsAndHanzi() {
        let p1 = FuzzyMatcher.pinyinKeys(for: "2026项目计划.docx")
        #expect(p1.initials.contains("xmjh"))
        let p2 = FuzzyMatcher.pinyinKeys(for: "v1项目.pdf")
        #expect(p2.initials.contains("xm"))
    }

    @Test func yfl4RejectsOutOfBoundsEntryAndLocalSearchHandlesPathSubseqAndRecreate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuan_audit2_lidx_\(UUID().uuidString)", isDirectory: true)
        let cacheFile = root.appendingPathComponent("local_index_v4.bin")
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let nestedDir = workDir.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("ok".utf8).write(to: nestedDir.appendingPathComponent("child.txt"))
        try Data("pdf".utf8).write(to: workDir.appendingPathComponent("my_project_report.pdf"))

        var buf = YFL4RawBuffer()
        let rc = workDir.path.withCString { yuan_yfl4_crawl_root($0, 0, 1, nil, 0, nil, nil, nil, &buf) }
        defer { yuan_yfl4_free_buffer(&buf) }
        #expect(rc == 0)
        var hdr = YFL4Header()
        #expect(yuan_yfl4_validate_blob(buf.data, buf.size, &hdr) == 0)

        var badData = Data(bytes: buf.data, count: buf.size)
        badData.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: YFL4Header.self)
            let entPtr = raw.baseAddress!.advanced(by: Int(p.pointee.entriesOff)).assumingMemoryBound(to: YFL4Entry.self)
            entPtr.pointee.nameOff = UInt32(truncatingIfNeeded: p.pointee.nameArenaLen + 10)
        }
        let badRC = badData.withUnsafeBytes { raw in
            yuan_yfl4_validate_blob(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), raw.count, &hdr)
        }
        #expect(badRC == -1)

        let store = LocalSearchIndexStore(storageURL: cacheFile)
        store.ingestSyntheticEntries(parentPath: workDir.path, names: ["nested", "my_project_report.pdf"], isDirectory: false)
        store.ingestSyntheticEntries(parentPath: nestedDir.path, names: ["child.txt"], isDirectory: false)
        store.saveToDiskNow()

        let pathHits = store.search(query: "nested/child.txt", preferredRoot: workDir.path, showHidden: false, includeSpotlight: false, limit: 20)
        #expect(pathHits.contains { $0.path.hasSuffix("/nested/child.txt") })

        let multiSubseqHits = store.search(query: "myproj rpt", preferredRoot: workDir.path, showHidden: false, includeSpotlight: false, limit: 20)
        #expect(multiSubseqHits.contains { $0.name == "my_project_report.pdf" })

        // Delete & recreate directory on disk with same filename -> reconcileDirectory must restore it!
        store.removePath(nestedDir.path)
        _ = store.reconcileDirectory(nestedDir.path, showHidden: false)
        store.saveToDiskNow()
        let restoredHits = store.search(query: "child.txt", preferredRoot: workDir.path, showHidden: false, includeSpotlight: false, limit: 20)
        #expect(restoredHits.contains { $0.path.hasSuffix("/nested/child.txt") })
    }

    @Test func remoteSearchIndexPreservesSymlinkAndHandlesDirectorySymlinkFolderSize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_audit2_ridx_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let key = "ftp://demo@example.invalid:21"
        let link = RemoteItem(name: "loop", path: "/proj/loop", isDirectory: true, isSymlink: true, symlinkTarget: "..", size: 0)
        let unvisited = RemoteItem(name: "bigsub", path: "/proj/bigsub", isDirectory: true, size: 0)
        let emptyWithSymlink = RemoteItem(name: "emptyWithSymlink", path: "/proj/emptyWithSymlink", isDirectory: true, size: 0)
        let pendingEmpty = RemoteItem(name: "pendingEmpty", path: "/proj/pendingEmpty", isDirectory: true, size: 0)
        let readme = RemoteItem(name: "README.md", path: "/proj/README.md", isDirectory: false, size: 100)
        store.updateDirectory(serverKey: key, dirPath: "/proj", items: [link, unvisited, emptyWithSymlink, pendingEmpty, readme], persist: true)
        store.updateDirectory(serverKey: key, dirPath: "/proj/emptyWithSymlink", items: [
            RemoteItem(name: "loop2", path: "/proj/emptyWithSymlink/loop2", isDirectory: true, isSymlink: true, symlinkTarget: "..", size: 0)
        ], persist: true)
        store.updateDirectory(serverKey: key, dirPath: "/proj/pendingEmpty", items: [
            RemoteItem(name: "sub", path: "/proj/pendingEmpty/sub", isDirectory: true, size: 0)
        ], persist: true)

        let hits = store.searchItems(serverKey: key, query: "loop", limit: 10)
        #expect(hits.first(where: { $0.path == "/proj/loop" })?.isSymlink == true)
        #expect(hits.first(where: { $0.path == "/proj/loop" })?.symlinkTarget == "..")

        let sizes = store.folderSizes(for: key)
        // Uncrawled child dir remains nil ("--") while parent rolls up discovered bytes progressively.
        #expect(sizes["/proj/bigsub"] == nil)
        #expect(sizes["/proj"] == 100)
        // Directory containing only a directory symlink completes to 0 B (symlink does not block completion).
        #expect(sizes["/proj/emptyWithSymlink"] == 0)
        // Directory containing an un-crawled real child directory with zero known bytes stays nil.
        #expect(sizes["/proj/pendingEmpty"] == nil)
    }

    @Test func directorySnapshotPurgesDeletedSubtreeAndPersistsNewlyAddedNestedTree() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_audit2_snap_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = DirectorySnapshotStore(storageURL: url)
        let key = "ftp://demo@example.invalid:21"
        let sub = RemoteItem(name: "subA", path: "/proj/subA", isDirectory: true, size: 0)
        let oldFile = RemoteItem(name: "old1.pdf", path: "/proj/subA/old1.pdf", isDirectory: false, size: 50)
        _ = store.acknowledge(serverKey: key, path: "/proj", currentItems: [sub])
        _ = store.acknowledge(serverKey: key, path: "/proj/subA", currentItems: [oldFile])

        // Delete subA & acknowledge /proj -> orphaned snapshot for /proj/subA must be purged.
        _ = store.acknowledge(serverKey: key, path: "/proj", currentItems: [])
        #expect(store.hasBaseline(serverKey: key, path: "/proj/subA") == false)

        // Recreate /proj/subA with same old1.pdf under parentWasNewlyAdded -> must appear as `.added`.
        let diff1 = store.inspectSubscribedDiff(serverKey: key, path: "/proj/subA", items: [oldFile], parentWasNewlyAdded: true)
        #expect(diff1.addedItems.count == 1)

        // After session reset, unacknowledged newly-added nested folder must STILL show old1.pdf as `.added`.
        store.resetSession(forServerKey: key)
        let diff2 = store.inspectSubscribedDiff(serverKey: key, path: "/proj/subA", items: [oldFile], parentWasNewlyAdded: false)
        #expect(diff2.addedItems.count == 1)
    }

    @Test func tftpParseOptionsS3IPv6HostAndProfileEndpointHost() async throws {
        // Empty option value must not shift subsequent keys/values.
        let optsBytes: [UInt8] = Array("empty\0\0blksize\01468\0".utf8)
        let opts = TFTPClientEngine.parseOptions(optsBytes)
        #expect(opts["empty"] == "")
        #expect(opts["blksize"] == "1468")

        let schemeLess = ConnectionProfile(
            name: "MinIO",
            protocolType: .s3,
            s3Endpoint: "play.min.io:9000"
        )
        #expect(schemeLess.endpointHost == "play.min.io")

        let ipv6Profile = ConnectionProfile(
            name: "S3IPv6",
            protocolType: .s3,
            s3Endpoint: "HTTP://[::1]:9000",
            s3Region: "us-east-1",
            s3Bucket: "demo",
            s3UsePathStyle: true,
            s3AccessKeyID: "AKIAEXAMPLE"
        )
        let s3 = S3ClientEngine(profile: ipv6Profile)
        let req = try await s3.signedRequest(method: "GET", bucket: "demo", key: "k", queryItems: [], bodyHash: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(req.value(forHTTPHeaderField: "Host") == "[::1]:9000")

        let sub = SubscribedFolder(serverKey: "ftp://demo@example.invalid:21", serverDisplayName: "Demo", path: "/docs", folderName: "docs")
        var incomplete = SubscribedFolderCheckResult(
            subscription: sub,
            errorMessage: "timeout",
            scannedDirectoryCount: 1,
            failedPaths: ["/docs/sub"],
            isTruncated: false
        )
        #expect(incomplete.isComplete == false)
        incomplete.isAcknowledged = true
        #expect(incomplete.isComplete == false)
        #expect(incomplete.hasIncompleteWarning == false)
        #expect(incomplete.hasNotableAlert == false)
    }

    // MARK: - 2-Slot Server Limit, YRI2 Binary Migration & Fast Path Normalization

    @Test func servUTwoSlotLimitClassifierProberMultiEndpointAndFastReconnect() async throws {
        // 1. Classifier precision: accept real session-limit replies, reject auth failures & timeouts.
        #expect(RemoteConnectionErrorClassifier.isSessionLimitError(
            YuanFTPError.protocolError(421, "Not logged in, only 2 sessions from same IP allowed concurrently.")
        ))
        #expect(RemoteConnectionErrorClassifier.isSessionLimitError(
            YuanFTPError.protocolError(530, "Too many users logged in from same IP")
        ))
        #expect(RemoteConnectionErrorClassifier.isSessionLimitError(
            YuanFTPError.authenticationFailed("Connection limit reached per IP")
        ))
        #expect(!RemoteConnectionErrorClassifier.isSessionLimitError(
            YuanFTPError.protocolError(530, "Login incorrect.")
        ))
        #expect(!RemoteConnectionErrorClassifier.isSessionLimitError(
            YuanFTPError.timeout("Timed out waiting for 220 banner")
        ))
        #expect(!RemoteConnectionErrorClassifier.isSessionLimitError(CancellationError()))

        // 2. Two-slot mock server (mimicking strict per-IP limit of 2 concurrent sessions).
        let payload = Data(repeating: 0x5A, count: 600 * 1024)
        let server = try MockTwoSlotFTPServer(maxConcurrentSessions: 2, filePayload: payload)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "TwoSlotMock",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "user",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )

        // Slot 1: interactive browsing client
        let client1 = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client1.connect(secret: "pass") { _, _ in }
        let listing = try await client1.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        let targetFile = try #require(listing.items.first { $0.name == "bundle.bin" })
        let seed = await client1.exportWorkerSeed()

        // Prober with maxAllowedWorkers = 0 must skip network entirely.
        let zeroProbe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .autoMaximize,
            manualCount: 4,
            workerProfile: profile,
            secret: "pass",
            seed: seed,
            baseTimeoutSeconds: 5,
            maxAllowedWorkers: 0
        )
        #expect(zeroProbe.workers.isEmpty)
        #expect(zeroProbe.usesSharedSingleChannel)
        #expect(zeroProbe.hitSessionLimit)
        #expect(server.rejectedByLimitCount == 0)

        // Prober asking for 4 workers on a 2-slot server (1 already held by client1):
        // acquires exactly 1 dedicated worker and reports hitSessionLimit == true.
        let probe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .autoMaximize,
            manualCount: 4,
            workerProfile: profile,
            secret: "pass",
            seed: seed,
            baseTimeoutSeconds: 5
        )
        #expect(probe.workers.count == 1)
        #expect(probe.hitSessionLimit)
        #expect(probe.serverLimited)
        #expect(!probe.usesSharedSingleChannel)
        for w in probe.workers { await w.disconnect() }

        // Release slot momentarily to confirm MultiEndpointDownloader degrades cleanly with maxAllowedEndpoints: 1
        // while keeping client1 completely untouched & logged in.
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_2slot_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        var limitHitCount = 0
        let limitBox = LimitHitCounter()
        let outcome = try await MultiEndpointDownloader.download(
            profile: profile,
            secret: "pass",
            timeoutSeconds: 5,
            workerSeed: seed,
            item: targetFile,
            to: dlURL,
            endpointCount: 4,
            maxAllowedEndpoints: 1,
            onSessionLimitHit: { _ in await limitBox.increment() },
            progress: { _, _ in },
            log: { _, _ in }
        )
        limitHitCount = await limitBox.value
        #expect(outcome.usedEndpoints == 1)
        #expect(outcome.bytesReceived == Int64(payload.count))
        #expect(limitHitCount == 0)
        #expect(try Data(contentsOf: dlURL) == payload)

        // client1 drops with 421 on next CWD and reconnects transparently.
        server.arm421OnNextCWD()
        let refreshed = try await client1.listDirectory(path: "/sub", encodingOverride: .auto) { _, _ in }
        #expect(refreshed.path == "/sub")
        #expect(refreshed.items.contains { $0.name == "notes.txt" })

        await client1.disconnect()
    }

    @Test func remoteSearchIndexYRI2BinaryRoundTripAndLegacyJSONMigration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_yri2_mig_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = "ftp://demo@example.invalid:21"
        let digest = SHA256.hash(data: Data(key.utf8))
        let prefix = String(digest.map { String(format: "%02x", $0) }.joined().prefix(24))
        let legacyJSONURL = dir.appendingPathComponent("\(prefix).json")
        let yri2URL = dir.appendingPathComponent("\(prefix).yri2")
        let metaURL = dir.appendingPathComponent("\(prefix).meta.json")

        let gbkName = "实验报告_中文.docx"
        let gbkBytes = gbkName.data(using: RemoteEncodingOption.gb18030.stringEncoding) ?? Data(gbkName.utf8)
        let modDate = Date(timeIntervalSince1970: 1_760_000_123)
        let checkpoint = RemoteIndexCheckpoint(
            priorityRoot: "/courses",
            phase: 1,
            phase1Queue: [RemoteIndexQueueItem(path: "/courses/next", depth: 2)],
            phase2Queue: [],
            visitedDirs: ["/", "/courses"],
            phase2SeenDirs: ["/"],
            phase1Done: 2,
            phase2Done: 0,
            isCompleted: false
        )

        struct LegacySnapshot: Codable {
            var serverKey: String
            var updatedAt: Date
            var entriesByDir: [String: [IndexedRemoteEntry]]
            var folderSizes: [String: Int64]?
            var checkpoint: RemoteIndexCheckpoint?
            var cachedItemCount: Int?
        }

        let dirItem = RemoteItem(name: "courses", rawNameBytes: Data("courses".utf8), path: "/courses", isDirectory: true, size: 0)
        let fileItem = RemoteItem(name: gbkName, rawNameBytes: gbkBytes, path: "/courses/\(gbkName)", isDirectory: false, size: 4096, modifiedAt: modDate, permissions: "-rw-r--r--")
        let linkItem = RemoteItem(name: "latest", rawNameBytes: Data("latest".utf8), path: "/courses/latest", isDirectory: true, isSymlink: true, symlinkTarget: "/courses/v2", size: 0)

        let legacy = LegacySnapshot(
            serverKey: key,
            updatedAt: modDate,
            entriesByDir: [
                "/": [IndexedRemoteEntry(from: dirItem)],
                "/courses": [IndexedRemoteEntry(from: fileItem), IndexedRemoteEntry(from: linkItem)]
            ],
            folderSizes: ["/courses": 4096],
            checkpoint: checkpoint,
            cachedItemCount: 3
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacyData = try encoder.encode(legacy)
        try legacyData.write(to: legacyJSONURL, options: .atomic)
        #expect(FileManager.default.fileExists(atPath: legacyJSONURL.path))

        // First store loads legacy JSON, triggers YRI2 flush -> writes .yri2 + .meta.json and removes legacy .json.
        let store1 = RemoteSearchIndexStore(directoryURL: dir)
        let initialHits = store1.searchItems(serverKey: key, query: "实验报告", limit: 10)
        #expect(initialHits.count == 1)
        #expect(initialHits.first?.rawNameBytes == gbkBytes)
        store1.flush(serverKey: key)

        #expect(FileManager.default.fileExists(atPath: yri2URL.path))
        #expect(FileManager.default.fileExists(atPath: metaURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyJSONURL.path))

        // Fresh store reloads strictly from YRI2 + .meta.json.
        let store2 = RemoteSearchIndexStore(directoryURL: dir)
        let loadedCP = try #require(store2.loadCheckpoint(for: key))
        #expect(loadedCP.priorityRoot == "/courses")
        #expect(loadedCP.phase == 1)
        #expect(loadedCP.phase1Queue == [RemoteIndexQueueItem(path: "/courses/next", depth: 2)])
        #expect(loadedCP.isCompleted == false)

        let stats = store2.stats(for: key)
        #expect(stats.directoryCount == 2)
        #expect(stats.itemCount == 3)
        #expect(stats.hasResumableCheckpoint)

        let reloadedCourses = store2.cachedItems(serverKey: key, dirPath: "/courses") ?? []
        let reloadedFile = try #require(reloadedCourses.first { $0.name == gbkName })
        #expect(reloadedFile.rawNameBytes == gbkBytes)
        #expect(reloadedFile.size == 4096)
        #expect(reloadedFile.permissions == "-rw-r--r--")
        if let m = reloadedFile.modifiedAt {
            #expect(abs(m.timeIntervalSince(modDate)) < 1.0)
        } else {
            Issue.record("Expected modifiedAt to survive YRI2 round-trip")
        }
        let reloadedLink = try #require(reloadedCourses.first { $0.name == "latest" })
        #expect(reloadedLink.isSymlink)
        #expect(reloadedLink.symlinkTarget == "/courses/v2")
        #expect(store2.folderSizes(for: key)["/courses"] == 4096)
    }

    @Test func fastNormalizeRemotePathBenchmarkAndEdgeCases() {
        #expect(ListingParser.normalizeRemotePath("/") == "/")
        #expect(ListingParser.normalizeRemotePath("") == "/")
        #expect(ListingParser.normalizeRemotePath("   ") == "/")
        #expect(ListingParser.normalizeRemotePath("/a//b///c/") == "/a/b/c")
        #expect(ListingParser.normalizeRemotePath("/sub1/week 1 ") == "/sub1/week 1 ")
        #expect(ListingParser.normalizeRemotePath("rel/path\r\n") == "/rel/path")
        #expect(ListingParser.parentRemotePath(of: "/a/b/c") == "/a/b")
        #expect(ListingParser.parentRemotePath(of: "/single") == "/")
        #expect(ListingParser.parentRemotePath(of: "/") == "/")

        let samples = [
            "/课程资料/2026-2027-1/网络攻防与渗透测试/第01讲_概述.pptx",
            "/archive//2026///release/build-arm64.tar.gz/",
            "/data/文档模板/实验报告_v2.docx",
            "/simple/ascii/path/file.txt"
        ]
        let start = CFAbsoluteTimeGetCurrent()
        var totalLen = 0
        for i in 0..<50_000 {
            let p = ListingParser.normalizeRemotePath(samples[i & 3])
            totalLen += p.utf8.count
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        #expect(totalLen > 0)
        #expect(elapsedMs < 500.0, "Expected 50k path normalizations under 500ms, got \(elapsedMs)ms")
    }

    @Test func remoteSearchIndexZeroCoWIncrementalVisibleFolderSizesBenchmark() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_zerocow_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let key = "ftp://bench@example.invalid:21"

        // Seed root with 50 top-level dirs + 1 complete empty dir + 1 dir with uncrawled child
        let groupCount = 50
        let subPerGroup = 100 // 5,000 leaf directories total
        let filesPerSub = 8   // 40,000 files total (100 bytes each = 4,000,000 bytes)
        let fileSize: Int64 = 100

        var rootItems: [RemoteItem] = (0..<groupCount).map { g in
            RemoteItem(name: "g\(g)", path: "/g\(g)", isDirectory: true, size: 0)
        }
        rootItems.append(RemoteItem(name: "emptyDir", path: "/emptyDir", isDirectory: true, size: 0))
        rootItems.append(RemoteItem(name: "uncrawledParent", path: "/uncrawledParent", isDirectory: true, size: 0))
        store.updateDirectory(serverKey: key, dirPath: "/", items: rootItems, persist: false)
        store.updateDirectory(serverKey: key, dirPath: "/emptyDir", items: [], persist: false)
        store.updateDirectory(serverKey: key, dirPath: "/uncrawledParent", items: [
            RemoteItem(name: "pending", path: "/uncrawledParent/pending", isDirectory: true, size: 0)
        ], persist: false)

        let start = CFAbsoluteTimeGetCurrent()
        let queryRoots = ["/g0", "/g25", "/emptyDir", "/uncrawledParent"]
        for g in 0..<groupCount {
            let groupPath = "/g\(g)"
            let children = (0..<subPerGroup).map { s in
                RemoteItem(name: "s\(s)", path: "\(groupPath)/s\(s)", isDirectory: true, size: 0)
            }
            store.updateDirectory(serverKey: key, dirPath: groupPath, items: children, persist: false)
            for s in 0..<subPerGroup {
                let subPath = "\(groupPath)/s\(s)"
                let files = (0..<filesPerSub).map { f in
                    RemoteItem(name: "f\(f).bin", path: "\(subPath)/f\(f).bin", isDirectory: false, size: fileSize)
                }
                store.updateDirectory(serverKey: key, dirPath: subPath, items: files, persist: false)
                if s == 99 {
                    _ = store.visibleFolderSizes(serverKey: key, dirPaths: queryRoots)
                }
            }
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        print("[ZEROCOW-BENCH] 5000 dirs / 40000 files + 50 visibleFolderSizes queries: \(String(format: "%.1f", elapsedMs))ms")

        let vis = store.visibleFolderSizes(serverKey: key, dirPaths: ["/", "/g0", "/g49", "/emptyDir", "/uncrawledParent"])
        let expectedTotal = Int64(groupCount * subPerGroup * filesPerSub) * fileSize
        let expectedPerGroup = Int64(subPerGroup * filesPerSub) * fileSize
        #expect(vis["/"] == expectedTotal)
        #expect(vis["/g0"] == expectedPerGroup)
        #expect(vis["/g49"] == expectedPerGroup)
        #expect(vis["/emptyDir"] == 0)
        #expect(vis["/uncrawledParent"] == nil)

        // Verify incremental upsert & removeSubtree keep ancestor totals 100% exact.
        store.upsertItem(serverKey: key, item: RemoteItem(name: "extra.bin", path: "/g0/s0/extra.bin", isDirectory: false, size: 555), persist: false)
        let afterUpsert = store.visibleFolderSizes(serverKey: key, dirPaths: ["/", "/g0"])
        #expect(afterUpsert["/g0"] == expectedPerGroup + 555)
        #expect(afterUpsert["/"] == expectedTotal + 555)

        store.removeSubtree(serverKey: key, pathPrefix: "/g0", persist: false)
        let afterRemove = store.visibleFolderSizes(serverKey: key, dirPaths: ["/", "/g0"])
        #expect(afterRemove["/g0"] == nil)
        #expect(afterRemove["/"] == expectedTotal - expectedPerGroup)

        // Ensure zero O(N^2) CoW storm (debug builds are slower than release, so keep threshold generous enough for CI stability).
        #expect(elapsedMs < 3_000.0, "Zero-CoW incremental index update should avoid O(N^2) stalls, got \(elapsedMs)ms")
    }

    @Test func defaultAutoIndexSettingsOffAndEightLanguageHoverHelpKeysPresent() {
        let suiteName = "com.yuanftp.defaultoff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = AppSettings(defaults: defaults)
        #expect(!fresh.autoBuildSearchIndexOnConnect)
        #expect(!fresh.autoBuildLocalSearchIndex)

        let requiredKeys = [
            "settings.autoIndexOnConnect.hoverHelp",
            "settings.autoBuildLocalIndex.hoverHelp"
        ]
        for lang in AppLanguage.allCases where lang != .system {
            for key in requiredKeys {
                let text = L10n.t(key, lang: lang)
                #expect(!text.isEmpty && text != key, "Missing L10n key \(key) for \(lang.rawValue)")
            }
        }
    }

    @Test func subscriptionScannerCleanupDisconnectsBeforeClearingTracker() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_sub_cleanup_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try MockTwoSlotFTPServer(maxConcurrentSessions: 2, filePayload: Data("ok".utf8))
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "TwoSlotSub",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "user",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )

        // Hold Slot 1 with interactive browsing client.
        let interactive1 = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await interactive1.connect(secret: "pass") { _, _ in }

        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snaps.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx"))
        let sub = subStore.subscribe(
            serverKey: profile.snapshotServerKey,
            serverDisplayName: profile.displayTitle,
            path: "/sub",
            folderName: "sub"
        )

        let outcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass",
            subscriptions: [sub],
            existingClient: interactive1,
            canUseMainClient: true,
            encodingOverride: .auto,
            timeoutSeconds: 5,
            maxWorkers: 1,
            forceSingleConnection: false,
            preferSingleConnectionSequential: true,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(outcome.results.count == 1)
        #expect(outcome.results[0].isComplete)

        // Immediately after scanServer returns, Slot 2 MUST already be disconnected so a 2nd interactive client succeeds without 421.
        let interactive2 = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await interactive2.connect(secret: "pass") { _, _ in }
        let listing = try await interactive2.listDirectory(path: "/sub", encodingOverride: .auto) { _, _ in }
        #expect(listing.items.contains { $0.name == "notes.txt" })

        await interactive2.disconnect()
        await interactive1.disconnect()
    }

    @Test func localSearchIndexPeekDiskHeaderWithoutMmapAndSweepsOrphanTemps() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yuan_yfl4_peek_\(UUID().uuidString)", isDirectory: true)
        let workDir = dir.appendingPathComponent("files", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("local_index_v4.bin")
        let orphanTemp = dir.appendingPathComponent("local_index_v4.bin.tmp.999")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        try Data("a".utf8).write(to: workDir.appendingPathComponent("alpha.txt"))
        try Data("b".utf8).write(to: workDir.appendingPathComponent("beta.md"))

        let writer = LocalSearchIndexStore(storageURL: cacheURL)
        writer.buildWholeMacIndex(priorityRoot: workDir.path, showHidden: false, resume: false, isSilentRefresh: false, isCancelled: { false }, onProgress: { _ in })
        writer.saveToDiskNow()
        let expectedCount = writer.entryCount
        #expect(expectedCount >= 2)

        try Data("stale".utf8).write(to: orphanTemp)
        #expect(fm.fileExists(atPath: orphanTemp.path))

        // Fresh store WITHOUT calling loadFromDiskIfNeeded(): entryCount stays 0 (not mapped into RAM),
        // while peekDiskHeaderMetadata() reads the 80-byte YFL4 header directly via pread.
        let reader = LocalSearchIndexStore(storageURL: cacheURL)
        #expect(reader.entryCount == 0)
        let meta = try #require(reader.peekDiskHeaderMetadata())
        #expect(meta.entryCount == expectedCount)
        #expect(meta.showHidden == false)
        #expect(meta.updatedAt != nil)

        // clear(removeDiskCache: true) must sweep stale .tmp.* files alongside cache.
        reader.clear(removeDiskCache: true)
        #expect(!fm.fileExists(atPath: cacheURL.path))
        #expect(!fm.fileExists(atPath: orphanTemp.path))
    }

    @Test func completedRemoteCheckpointClearsVisitedArraysForCompactMetaFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_compact_meta_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = "ftp://compact@example.invalid:21"
        let store = RemoteSearchIndexStore(directoryURL: dir)
        store.updateDirectory(serverKey: key, dirPath: "/", items: [
            RemoteItem(name: "docs", path: "/docs", isDirectory: true, size: 0),
            RemoteItem(name: "readme.txt", path: "/readme.txt", isDirectory: false, size: 64)
        ], persist: false)
        let completedCP = RemoteIndexCheckpoint(
            schemaVersion: RemoteSearchIndexStore.currentCheckpointVersion,
            priorityRoot: "/",
            phase: 2,
            phase1Queue: [],
            phase2Queue: [],
            visitedDirs: [],
            phase2SeenDirs: [],
            phase1Done: 1,
            phase2Done: 0,
            isCompleted: true
        )
        store.saveCheckpoint(completedCP, for: key, persist: true)
        store.flush(serverKey: key)

        let digest = SHA256.hash(data: Data(key.utf8))
        let prefix = String(digest.map { String(format: "%02x", $0) }.joined().prefix(24))
        let metaURL = dir.appendingPathComponent("\(prefix).meta.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: metaURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        #expect(fileSize > 0 && fileSize < 1024, "Expected compact completed meta.json < 1KB, got \(fileSize) bytes")

        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        let stats = reloaded.stats(for: key)
        #expect(stats.isCompleted)
        #expect(!stats.hasResumableCheckpoint)
        #expect(stats.directoryCount == 1)
        #expect(stats.itemCount == 2)
    }

    @Test func twoSlotMockServerReusesWarmWorkerAcrossBackToBackDownloads() async throws {
        let payload = Data(repeating: 0x3C, count: 128 * 1024)
        let server = try MockTwoSlotFTPServer(maxConcurrentSessions: 2, filePayload: payload)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "TwoSlotReuse",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "user",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )

        let interactive = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await interactive.connect(secret: "pass") { _, _ in }
        let listing = try await interactive.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        let file = try #require(listing.items.first { $0.name == "bundle.bin" })
        let seed = await interactive.exportWorkerSeed()

        let worker = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await worker.connectAsWorker(secret: "pass", seed: seed) { _, _ in }

        let tmp1 = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_reuse_1_\(UUID().uuidString).bin")
        let tmp2 = FileManager.default.temporaryDirectory.appendingPathComponent("yuan_reuse_2_\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: tmp1)
            try? FileManager.default.removeItem(at: tmp2)
        }

        let r1 = try await worker.downloadFile(item: file, to: tmp1, resumeOffset: 0, progress: { _, _ in }, log: { _, _ in })
        let r2 = try await worker.downloadFile(item: file, to: tmp2, resumeOffset: 0, progress: { _, _ in }, log: { _, _ in })
        #expect(r1 == Int64(payload.count))
        #expect(r2 == Int64(payload.count))
        #expect(server.rejectedByLimitCount == 0)
        // Interactive channel remains healthy alongside warm transfer worker.
        let check = try await interactive.listDirectory(path: "/sub", encodingOverride: .auto) { _, _ in }
        #expect(check.items.contains { $0.name == "notes.txt" })

        await worker.disconnect()
        await interactive.disconnect()
    }
}

private actor LimitHitCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private final class MockTwoSlotFTPServer: @unchecked Sendable {
    let port: UInt16
    private let maxConcurrentSessions: Int
    private let filePayload: Data
    private let listenFD: Int32
    private let stateLock = NSLock()
    private var activeSessions = 0
    private var _rejectedByLimitCount = 0
    private var dropNextCWD = false
    private var stopped = false

    var rejectedByLimitCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _rejectedByLimitCount
    }

    init(maxConcurrentSessions: Int, filePayload: Data) throws {
        self.maxConcurrentSessions = maxConcurrentSessions
        self.filePayload = filePayload
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YuanFTPError.connectionFailed("socket failed") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw YuanFTPError.connectionFailed("bind/listen failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.start()
    }

    func arm421OnNextCWD() {
        stateLock.lock()
        dropNextCWD = true
        stateLock.unlock()
    }

    func stop() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private func acceptLoop() {
        while true {
            stateLock.lock()
            let done = stopped
            stateLock.unlock()
            if done { break }
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 { break }
            let thread = Thread { [weak self] in
                self?.handleClient(fd: clientFD)
            }
            thread.start()
        }
    }

    private func sendLine(_ fd: Int32, _ line: String) {
        let data = Array((line + "\r\n").utf8)
        data.withUnsafeBytes { ptr in
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func openPassiveListener() -> (fd: Int32, port: UInt16)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            return nil
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    private func handleClient(fd: Int32) {
        var loggedIn = false
        var cwd = "/"
        var pasvFD: Int32 = -1
        var restOffset: Int = 0
        defer {
            if pasvFD >= 0 { Darwin.close(pasvFD) }
            if loggedIn {
                stateLock.lock()
                activeSessions = max(0, activeSessions - 1)
                stateLock.unlock()
            }
            Darwin.close(fd)
        }

        sendLine(fd, "220 MockTwoSlot FTP Server ready.")
        var recvBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            guard let nlRange = recvBuf.range(of: Data([0x0A])) else {
                let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { break }
                recvBuf.append(contentsOf: chunk[0..<n])
                continue
            }
            let lineData = recvBuf.subdata(in: 0..<nlRange.lowerBound)
            recvBuf.removeSubrange(0..<nlRange.upperBound)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            let cmd = parts[0].uppercased()
            let arg = parts.count > 1 ? String(parts[1]) : ""

            switch cmd {
            case "USER":
                sendLine(fd, "331 User name okay, need password.")
            case "PASS":
                stateLock.lock()
                if activeSessions >= maxConcurrentSessions {
                    _rejectedByLimitCount += 1
                    stateLock.unlock()
                    sendLine(fd, "421 Not logged in, only \(maxConcurrentSessions) sessions from same IP allowed concurrently.")
                    return
                }
                activeSessions += 1
                stateLock.unlock()
                loggedIn = true
                sendLine(fd, "230 User logged in.")
            case "SYST":
                sendLine(fd, "215 UNIX Type: L8")
            case "FEAT":
                sendLine(fd, "211-Extensions supported:")
                sendLine(fd, " UTF8")
                sendLine(fd, " MLSD")
                sendLine(fd, " SIZE")
                sendLine(fd, " REST STREAM")
                sendLine(fd, " EPSV")
                sendLine(fd, "211 End")
            case "OPTS":
                sendLine(fd, "200 OK")
            case "TYPE":
                sendLine(fd, "200 Type set.")
            case "PWD":
                sendLine(fd, "257 \"\(cwd)\" is current directory.")
            case "CWD":
                stateLock.lock()
                let shouldDrop = dropNextCWD
                if shouldDrop { dropNextCWD = false }
                stateLock.unlock()
                if shouldDrop {
                    sendLine(fd, "421 Connection timed out.")
                    return
                }
                let next = arg.isEmpty ? "/" : ListingParser.normalizeRemotePath(arg)
                if next == "/" || next == "/sub" {
                    cwd = next
                    sendLine(fd, "250 Directory changed to \(cwd).")
                } else {
                    sendLine(fd, "550 Directory not found.")
                }
            case "EPSV":
                if pasvFD >= 0 { Darwin.close(pasvFD) }
                if let (pfd, pport) = openPassiveListener() {
                    pasvFD = pfd
                    sendLine(fd, "229 Entering Extended Passive Mode (|||\(pport)|)")
                } else {
                    sendLine(fd, "425 Cannot open passive socket.")
                }
            case "PASV":
                if pasvFD >= 0 { Darwin.close(pasvFD) }
                if let (pfd, pport) = openPassiveListener() {
                    pasvFD = pfd
                    sendLine(fd, "227 Entering Passive Mode (127,0,0,1,\(pport / 256),\(pport % 256))")
                } else {
                    sendLine(fd, "425 Cannot open passive socket.")
                }
            case "MLSD":
                guard pasvFD >= 0 else { sendLine(fd, "425 No PASV."); break }
                sendLine(fd, "150 Opening data connection.")
                let dataFD = Darwin.accept(pasvFD, nil, nil)
                Darwin.close(pasvFD); pasvFD = -1
                if dataFD >= 0 {
                    let listTarget = arg.isEmpty ? cwd : ListingParser.normalizeRemotePath(arg)
                    let body: String
                    if listTarget == "/sub" {
                        body = "type=file;size=12;modify=20261231080000; notes.txt\r\n"
                    } else if listTarget == "/" {
                        body = "type=dir;modify=20261231080000; sub\r\n"
                            + "type=file;size=\(filePayload.count);modify=20261231080000; bundle.bin\r\n"
                    } else {
                        body = ""
                    }
                    let bytes = Array(body.utf8)
                    bytes.withUnsafeBytes { ptr in
                        _ = Darwin.send(dataFD, ptr.baseAddress, bytes.count, 0)
                    }
                    Darwin.close(dataFD)
                }
                sendLine(fd, "226 Transfer complete.")
            case "SIZE":
                let name = arg.split(separator: "/").last.map(String.init) ?? arg
                if name == "bundle.bin" {
                    sendLine(fd, "213 \(filePayload.count)")
                } else if name == "notes.txt" {
                    sendLine(fd, "213 12")
                } else {
                    sendLine(fd, "550 File not found.")
                }
            case "REST":
                restOffset = max(0, Int(arg) ?? 0)
                sendLine(fd, "350 Restarting at \(restOffset).")
            case "RETR":
                guard pasvFD >= 0 else { sendLine(fd, "425 No PASV."); break }
                sendLine(fd, "150 Opening binary mode data connection.")
                let dataFD = Darwin.accept(pasvFD, nil, nil)
                Darwin.close(pasvFD); pasvFD = -1
                if dataFD >= 0 {
                    let start = min(restOffset, filePayload.count)
                    restOffset = 0
                    filePayload.subdata(in: start..<filePayload.count).withUnsafeBytes { ptr in
                        guard let base = ptr.baseAddress else { return }
                        var sent = 0
                        let total = ptr.count
                        while sent < total {
                            let n = Darwin.send(dataFD, base.advanced(by: sent), total - sent, 0)
                            if n <= 0 { break }
                            sent += n
                        }
                    }
                    Darwin.close(dataFD)
                }
                sendLine(fd, "226 Transfer complete.")
            case "QUIT":
                sendLine(fd, "221 Goodbye.")
                return
            default:
                sendLine(fd, "200 OK")
            }
        }
    }
}
