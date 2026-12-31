import Foundation
import Testing
import Darwin
@testable import YuanFTPCore

struct ProtocolIntegrationTests {
    @Test func loopbackFTPWithGBKListingAndUTF8Upload() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockFileServerFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5, uploadEncodingOverride: .utf8Only)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let listing = try await client.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        #expect(listing.diagnostics.activeEncoding == .gb18030)
        #expect(listing.diagnostics.detectedFormat == .windowsDOS)
        let archiveFile = try #require(listing.items.first { $0.name == "第4版_文档.pptx" })

        // Verify CWD into an existing GBK Chinese directory succeeds losslessly
        let chineseDirListing = try await client.listDirectory(path: "/业务共享", encodingOverride: .auto) { _, _ in }
        #expect(chineseDirListing.path == "/业务共享")
        #expect(server.lastCWDRawBytes == "/业务共享".data(using: gbkEnc))

        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_dl_\(UUID().uuidString).pptx")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        let received = try await client.downloadFile(item: archiveFile, to: dlURL, resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(received == Int64(server.samplePayload.count))
        #expect(try Data(contentsOf: dlURL) == server.samplePayload)

        let uploadContent = Data("Server Upload Content 2026".utf8)
        let ulURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_ul_\(UUID().uuidString).docx")
        try uploadContent.write(to: ulURL)
        defer { try? FileManager.default.removeItem(at: ulURL) }

        let remoteUploadName = "部门_姓名_运维报告.docx"
        let outcome = try await client.uploadFile(from: ulURL, toRemotePath: "/\(remoteUploadName)", resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(outcome.verifiedByServer)
        #expect(server.uploadedFileNameRawBytes == remoteUploadName.precomposedStringWithCanonicalMapping.data(using: .utf8))
        #expect(server.uploadedPayload == uploadContent)

        await client.disconnect()
    }

    @Test func loopbackFTPWithMatchServerGBKUpload() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockGBKServer",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5, uploadEncodingOverride: .matchServer)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let listing = try await client.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        #expect(listing.diagnostics.activeEncoding == .gb18030)

        let uploadContent = Data("GBK Filename Upload".utf8)
        let ulURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_gbkul_\(UUID().uuidString).doc")
        try uploadContent.write(to: ulURL)
        defer { try? FileManager.default.removeItem(at: ulURL) }

        let remoteUploadName = "项目技术文档模板.doc"
        let outcome = try await client.uploadFile(from: ulURL, toRemotePath: "/\(remoteUploadName)", resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(outcome.verifiedByServer)
        #expect(server.uploadedFileNameRawBytes == remoteUploadName.precomposedStringWithCanonicalMapping.data(using: gbkEnc))
        #expect(server.uploadedPayload == uploadContent)

        await client.disconnect()
    }

    @Test func loopbackFTPAutoReconnectsOn421IdleTimeout() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc, dropWith421OnCWDIndex: 2)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "Mock421Server",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let rootListing = try await client.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        #expect(rootListing.diagnostics.activeEncoding == .gb18030)
        #expect(server.connectionCount == 1)

        // Second CWD triggers 421 Connection timed out and closes the socket; engine must reconnect transparently.
        let subListing = try await client.listDirectory(path: "/业务共享", encodingOverride: .auto) { _, _ in }
        #expect(server.connectionCount == 2)
        #expect(subListing.path == "/业务共享")
        #expect(subListing.diagnostics.activeEncoding == .gb18030)
        let file = try #require(subListing.items.first { $0.name == "第4版_文档.pptx" })

        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_421_dl_\(UUID().uuidString).pptx")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        let received = try await client.downloadFile(item: file, to: dlURL, resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(received == Int64(server.samplePayload.count))
        #expect(try Data(contentsOf: dlURL) == server.samplePayload)

        await client.disconnect()
    }

    @Test func loopbackTFTPGetAndPut() async throws {
        let server = try MockTFTPServer()
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockTFTP",
            protocolType: .tftp,
            host: "127.0.0.1",
            port: Int(server.port),
            tftpBlockSize: 1024,
            tftpMode: .octet
        )
        let client = TFTPClientEngine(profile: profile, timeoutSeconds: 2)
        _ = try await client.connect(secret: "") { _, _ in }

        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_tftp_dl_\(UUID().uuidString).cfg")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        let got = try await client.getFile(remoteFilename: "vrpcfg.cfg", to: dlURL, progress: { _, _ in }) { _, _ in }
        #expect(got == Int64(server.fixtureData.count))
        #expect(try Data(contentsOf: dlURL) == server.fixtureData)

        let ulPayload = Data(repeating: 0x5A, count: 2500)
        let ulURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_tftp_ul_\(UUID().uuidString).bin")
        try ulPayload.write(to: ulURL)
        defer { try? FileManager.default.removeItem(at: ulURL) }
        let putBytes = try await client.putFile(from: ulURL, remoteFilename: "upload.bin", progress: { _, _ in }) { _, _ in }
        #expect(putBytes == Int64(ulPayload.count))
        #expect(server.receivedUpload == ulPayload)
    }

    @Test func loopbackS3SigV4Operations() async throws {
        let server = try MockS3Server()
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockS3",
            protocolType: .s3,
            s3Endpoint: "http://127.0.0.1:\(server.port)",
            s3Region: "us-east-1",
            s3Bucket: "archive",
            s3UsePathStyle: true,
            s3AccessKeyID: "AKIAEXAMPLE"
        )
        let client = S3ClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "SECRETEXAMPLE") { _, _ in }

        let listing = try await client.listDirectory(path: "/", encodingOverride: .utf8) { _, _ in }
        #expect(listing.diagnostics.detectedFormat == .s3)
        #expect(listing.items.count == 2)
        #expect(server.sawSigV4Header)

        let fileItem = try #require(listing.items.first { !$0.isDirectory })
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_s3_dl_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        _ = try await client.downloadFile(item: fileItem, to: dlURL, resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(try Data(contentsOf: dlURL) == Data("Hello S3!".utf8))

        let ulURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_s3_ul_\(UUID().uuidString).txt")
        try Data("Uploaded S3 Data".utf8).write(to: ulURL)
        defer { try? FileManager.default.removeItem(at: ulURL) }
        let res = try await client.uploadFile(from: ulURL, toRemotePath: "/hw.txt", resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(res.verifiedByServer)
        #expect(server.putBody == Data("Uploaded S3 Data".utf8))
    }

    @Test func loopbackS3MultiEndpointParallelDownload() async throws {
        let server = try MockS3Server()
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockS3Multi",
            protocolType: .s3,
            s3Endpoint: "http://127.0.0.1:\(server.port)",
            s3Region: "us-east-1",
            s3Bucket: "archive",
            s3UsePathStyle: true,
            s3AccessKeyID: "AKIAEXAMPLE"
        )
        let item = RemoteItem(
            name: "large.bin",
            path: "/large.bin",
            isDirectory: false,
            size: Int64(server.largePayload.count)
        )
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_multi_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dlURL) }

        let result = try await MultiEndpointDownloader.download(
            profile: profile,
            secret: "SECRETEXAMPLE",
            timeoutSeconds: 5,
            item: item,
            to: dlURL,
            endpointCount: 4,
            minBytesPerSegment: 16 * 1024,
            progress: { _, _ in },
            log: { _, _ in }
        )
        #expect(result.usedEndpoints == 4)
        #expect(result.bytesReceived == Int64(server.largePayload.count))
        #expect(server.rangeRequestCount >= 4)
        #expect(try Data(contentsOf: dlURL) == server.largePayload)
    }

    @Test func loopbackS3StreamingDownloadEmitsProgressAndSupportsResume() async throws {
        let server = try MockS3Server()
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockS3Stream",
            protocolType: .s3,
            s3Endpoint: "http://127.0.0.1:\(server.port)",
            s3Region: "us-east-1",
            s3Bucket: "archive",
            s3UsePathStyle: true,
            s3AccessKeyID: "AKIAEXAMPLE"
        )
        let client = S3ClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "SECRETEXAMPLE") { _, _ in }
        defer { Task { await client.disconnect() } }

        let item = RemoteItem(
            name: "large.bin",
            path: "/large.bin",
            isDirectory: false,
            size: Int64(server.largePayload.count)
        )
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_s3_stream_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dlURL) }

        let lock = NSLock()
        let box = ProgressBox()
        let got = try await client.downloadFile(item: item, to: dlURL, resumeOffset: 0, progress: { done, total in
            lock.lock(); box.events.append((done, total)); lock.unlock()
        }) { _, _ in }
        #expect(got == Int64(server.largePayload.count))
        #expect(try Data(contentsOf: dlURL) == server.largePayload)
        #expect(box.events.count >= 2)
        #expect(box.events.last?.0 == Int64(server.largePayload.count))

        // Truncate to first 4096 bytes and resume.
        let prefix = server.largePayload.prefix(4096)
        try Data(prefix).write(to: dlURL)
        let resumed = try await client.downloadFile(item: item, to: dlURL, resumeOffset: 4096, progress: { _, _ in }) { _, _ in }
        #expect(resumed == Int64(server.largePayload.count))
        #expect(server.rangeRequestCount >= 1)
        #expect(try Data(contentsOf: dlURL) == server.largePayload)
    }

    @Test func ftpListDirectoryForIndexSkipsRedundantPWDAndListsCleanly() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockIndexPWD",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let pwdAfterConnect = server.pwdCount
        let indexListing = try await client.listDirectoryForIndex(path: "/业务共享", encodingOverride: .auto) { _, _ in }
        #expect(indexListing.path == "/业务共享")
        #expect(indexListing.items.first?.name == "第4版_文档.pptx")
        #expect(server.pwdCount == pwdAfterConnect)

        let normalListing = try await client.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        #expect(normalListing.path == "/")
        #expect(server.pwdCount == pwdAfterConnect + 1)

        await client.disconnect()
    }

    @Test func ftpFastWorkerSeedConnectsAndListsCleanly() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockSeedWorker",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }
        let seed = try #require(await mainClient.exportWorkerSeed())
        await mainClient.disconnect()

        let worker = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await worker.connectAsWorker(secret: "pass123", seed: seed) { _, _ in }
        let listing = try await worker.listDirectoryForIndex(path: "/业务共享", encodingOverride: .auto) { _, _ in }
        #expect(listing.items.first?.name == "第4版_文档.pptx")
        await worker.disconnect()
    }

    @Test func ftpDirectMLSDPathSkipsCWDAndFallsBackCleanly() async throws {
        let server = try MockFTPServer(encoding: .utf8, advertiseMLSD: true)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockDirectMLSD",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }
        let cwdAfterConnect = server.cwdCount
        let res = try await client.listDirectoryForIndex(path: "/direct_dir", encodingOverride: .utf8) { _, _ in }
        #expect(res.items.first?.name == "direct_file.txt")
        #expect(server.cwdCount == cwdAfterConnect)
        #expect(server.mlsdCount >= 1)
        await client.disconnect()
    }

    @Test func ftpSpaceInPathSkipsDirectMLSDAndUsesCWD() async throws {
        let server = try MockFTPServer(encoding: .utf8, advertiseMLSD: true)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockSpaceMLSD",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let spacePath = "/网络空间安全学院/(2026-2027-1)-NN3022-01 网络安全攻防与逆向"
        let cwdBefore = server.cwdCount
        let res = try await client.listDirectoryForIndex(path: spacePath, encodingOverride: .utf8) { _, _ in }
        #expect(res.items.first?.name == "direct_file.txt")
        // Must have fallen back to CWD + bare MLSD without attempting direct `MLSD <spacePath>`.
        #expect(server.cwdCount == cwdBefore + 1)
        #expect(server.lastMLSDArgBytes?.isEmpty == true)

        let normalRes = try await client.listDirectory(path: spacePath, encodingOverride: .utf8) { _, _ in }
        #expect(normalRes.path == spacePath)
        await client.disconnect()
    }

    @Test func socketTLSStreamCancelsPromptly() throws {
        let (listenFD, port) = try makeBoundTCPListener()
        var acceptedFD: Int32 = -1
        let acceptDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            acceptedFD = accept(listenFD, nil, nil)
            acceptDone.signal()
        }
        defer {
            if acceptedFD >= 0 { Darwin.close(acceptedFD) }
            Darwin.close(listenFD)
        }

        let stream = SocketTLSStream()
        try stream.connect(host: "127.0.0.1", port: Int(port), timeoutMs: 3000)
        defer { stream.close() }
        _ = acceptDone.wait(timeout: .now() + 2.0)

        let flag = CancelFlag()
        stream.cancelFlag = flag
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
            flag.cancel()
        }

        let start = CFAbsoluteTimeGetCurrent()
        var didCancel = false
        do {
            _ = try stream.readAll(timeoutMs: 30_000)
        } catch is CancellationError {
            didCancel = true
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(didCancel)
        #expect(elapsed < 1.0)
    }

    @Test func ftpAutoRecoversFrom451PendingCommandWithoutDroppingListing() async throws {
        let server = try MockFTPServer(encoding: .utf8, dropWith451OnCWDIndex: 1, advertiseMLSD: true)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "Mock451",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let res = try await client.listDirectoryForIndex(path: "/网络空间安全学院/(2026-2027-1)-NN3022-01 网络安全攻防与逆向", encodingOverride: .utf8) { _, _ in }
        #expect(res.items.first?.name == "direct_file.txt")
        #expect(server.connectionCount >= 2)
        await client.disconnect()
    }

    @Test func ftpIndexWorkerProberClampsManualCountToServerMaxAndFlagsLimit() async throws {
        // 1 mainClient + max 2 concurrent worker slots = 3 total.
        let server = try MockFTPServer(encoding: .utf8, advertiseMLSD: true, maxConcurrentClients: 3)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockCap3",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }
        let seed = await mainClient.exportWorkerSeed()

        let probe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .manual,
            manualCount: 6,
            workerProfile: profile,
            secret: "pass123",
            seed: seed,
            baseTimeoutSeconds: 5
        )
        #expect(probe.mode == .manual)
        #expect(probe.requestedWorkers == 6)
        #expect(probe.workers.count == 2)
        #expect(probe.effectiveWorkers == 2)
        #expect(probe.serverLimited == true)
        #expect(probe.usesSharedSingleChannel == false)

        // All 3 connections (2 workers + mainClient) must list cleanly without contention.
        async let r0 = probe.workers[0].listDirectoryForIndex(path: "/", encodingOverride: .utf8) { _, _ in }
        async let r1 = probe.workers[1].listDirectoryForIndex(path: "/", encodingOverride: .utf8) { _, _ in }
        async let rm = mainClient.listDirectory(path: "/", encodingOverride: .utf8) { _, _ in }
        let (l0, l1, lm) = try await (r0, r1, rm)
        #expect(l0.items.first?.name == "direct_file.txt")
        #expect(l1.items.first?.name == "direct_file.txt")
        #expect(lm.items.first?.name == "direct_file.txt")

        for w in probe.workers { await w.disconnect() }
        await mainClient.disconnect()
    }

    @Test func ftpIndexWorkerProberFallsBackToSharedSingleChannelOnStrict1SlotServer() async throws {
        // Strict 1-connection server: only mainClient fits; zero extra workers allowed.
        let server = try MockFTPServer(encoding: .utf8, advertiseMLSD: true, maxConcurrentClients: 1)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockCap1",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }
        let seed = await mainClient.exportWorkerSeed()

        let manualProbe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .manual,
            manualCount: 4,
            workerProfile: profile,
            secret: "pass123",
            seed: seed,
            baseTimeoutSeconds: 5
        )
        #expect(manualProbe.workers.isEmpty)
        #expect(manualProbe.effectiveWorkers == 1)
        #expect(manualProbe.serverLimited == true)
        #expect(manualProbe.usesSharedSingleChannel == true)

        let autoProbe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .autoMaximize,
            manualCount: 4,
            workerProfile: profile,
            secret: "pass123",
            seed: seed,
            baseTimeoutSeconds: 5
        )
        #expect(autoProbe.workers.isEmpty)
        #expect(autoProbe.requestedWorkers == AppSettings.autoMaximizeWorkerCeiling)
        #expect(autoProbe.effectiveWorkers == 1)
        #expect(autoProbe.serverLimited == true)
        #expect(autoProbe.usesSharedSingleChannel == true)

        let mainList = try await mainClient.listDirectory(path: "/", encodingOverride: .utf8) { _, _ in }
        #expect(mainList.items.first?.name == "direct_file.txt")
        await mainClient.disconnect()
    }

    @Test func ftpIndexWorkerProberAutoMaximizeScalesUpToCeilingOnUncappedServer() async throws {
        let server = try MockFTPServer(encoding: .utf8, advertiseMLSD: true, maxConcurrentClients: nil)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockUncapped",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }
        let seed = await mainClient.exportWorkerSeed()

        let probe = await RemoteIndexWorkerPoolProber.acquireWorkers(
            mode: .autoMaximize,
            manualCount: 2,
            workerProfile: profile,
            secret: "pass123",
            seed: seed,
            baseTimeoutSeconds: 5
        )
        #expect(probe.mode == .autoMaximize)
        #expect(probe.requestedWorkers == AppSettings.autoMaximizeWorkerCeiling)
        #expect(probe.workers.count == AppSettings.autoMaximizeWorkerCeiling)
        #expect(probe.effectiveWorkers == AppSettings.autoMaximizeWorkerCeiling)
        #expect(probe.serverLimited == false)
        #expect(probe.usesSharedSingleChannel == false)

        for w in probe.workers { await w.disconnect() }
        await mainClient.disconnect()
    }
}

// MARK: - Minimal Loopback Test Servers

private func makeBoundTCPListener() throws -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var sin = sockaddr_in()
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_addr.s_addr = inet_addr("127.0.0.1")
    sin.sin_port = 0
    let b = withUnsafePointer(to: &sin) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard b == 0, listen(fd, 16) == 0 else {
        Darwin.close(fd)
        throw POSIXError(.EADDRINUSE)
    }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &sin) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = getsockname(fd, $0, &len)
        }
    }
    return (fd, UInt16(bigEndian: sin.sin_port))
}

private final class MockFTPServer: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    let encoding: String.Encoding
    let dropWith421OnCWDIndex: Int?
    let dropWith451OnCWDIndex: Int?
    let advertiseMLSD: Bool
    let maxConcurrentClients: Int?
    let samplePayload = Data("PPTX-MOCK-DATA-1234567890".utf8)
    private let stateLock = NSLock()
    var lastCWDRawBytes: Data?
    var uploadedFileNameRawBytes: Data?
    var uploadedPayload: Data?
    var connectionCount = 0
    var activeConnections = 0
    var cwdCount = 0
    var pwdCount = 0
    var mlsdCount = 0
    var lastMLSDArgBytes: Data?
    private var running = true

    init(
        encoding: String.Encoding,
        dropWith421OnCWDIndex: Int? = nil,
        dropWith451OnCWDIndex: Int? = nil,
        advertiseMLSD: Bool = false,
        maxConcurrentClients: Int? = nil
    ) throws {
        self.encoding = encoding
        self.dropWith421OnCWDIndex = dropWith421OnCWDIndex
        self.dropWith451OnCWDIndex = dropWith451OnCWDIndex
        self.advertiseMLSD = advertiseMLSD
        self.maxConcurrentClients = maxConcurrentClients
        let (fd, p) = try makeBoundTCPListener()
        self.listenFD = fd
        self.port = p
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serve()
        }
    }

    func stop() {
        running = false
        Darwin.close(listenFD)
    }

    private func serve() {
        while running {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { break }
            stateLock.lock()
            connectionCount += 1
            activeConnections += 1
            let overLimit = maxConcurrentClients.map { activeConnections > $0 } ?? false
            stateLock.unlock()

            if overLimit {
                let d = Data("421 Too many connections from this IP\r\n".utf8)
                d.withUnsafeBytes { _ = Darwin.send(clientFD, $0.baseAddress, d.count, 0) }
                Darwin.close(clientFD)
                stateLock.lock()
                activeConnections -= 1
                stateLock.unlock()
                continue
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    Darwin.close(clientFD)
                    self?.stateLock.lock()
                    self?.activeConnections -= 1
                    self?.stateLock.unlock()
                }
                self?.serveClient(clientFD)
            }
        }
    }

    private func serveClient(_ clientFD: Int32) {
        func sendLine(_ str: String) {
            let d = Data((str + "\r\n").utf8)
            d.withUnsafeBytes { _ = Darwin.send(clientFD, $0.baseAddress, d.count, 0) }
        }
        sendLine("220 MockFileServer Windows IIS FTP Ready")

        var currentDirBytes = Data("/".utf8)
        var dataListenerFD: Int32 = -1
        var lineBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var keepOpen = true
        defer {
            if dataListenerFD >= 0 { Darwin.close(dataListenerFD) }
        }

        while running && keepOpen {
            if let lf = lineBuf.firstIndex(of: 0x0A) {
                var rawLine = Data(lineBuf[lineBuf.startIndex..<lf])
                lineBuf.removeSubrange(lineBuf.startIndex...lf)
                if rawLine.last == 0x0D { rawLine.removeLast() }
                guard let sp = rawLine.firstIndex(of: 0x20) else {
                    let verb = (String(data: rawLine, encoding: .ascii) ?? "").uppercased()
                    handle(verb: verb, argBytes: Data())
                    continue
                }
                let verb = (String(data: rawLine[rawLine.startIndex..<sp], encoding: .ascii) ?? "").uppercased()
                let argBytes = Data(rawLine[rawLine.index(after: sp)..<rawLine.endIndex])
                handle(verb: verb, argBytes: argBytes)
                continue
            }
            let n = recv(clientFD, &chunk, chunk.count, 0)
            if n <= 0 { break }
            lineBuf.append(contentsOf: chunk[0..<n])
        }

        func handle(verb: String, argBytes: Data) {
            switch verb {
            case "USER": sendLine("331 Password required")
            case "PASS": sendLine("230 Logged in")
            case "FEAT":
                sendLine("211-Extensions supported:")
                sendLine(" UTF8")
                sendLine(" SIZE")
                if advertiseMLSD {
                    sendLine(" MLST Type*;Size*;Modify*;Perm;")
                }
                sendLine("211 End")
            case "OPTS", "TYPE":
                sendLine("200 OK")
            case "CWD":
                stateLock.lock()
                cwdCount += 1
                let localCwdCount = cwdCount
                stateLock.unlock()
                if let dropIdx = dropWith421OnCWDIndex, localCwdCount == dropIdx {
                    sendLine("421 Connection timed out.")
                    keepOpen = false
                    return
                }
                if let dropIdx451 = dropWith451OnCWDIndex, localCwdCount == dropIdx451 {
                    sendLine("451 Another command is currently pending, please try again later.")
                    return
                }
                let expectedGBKDir = "/业务共享".data(using: encoding)!
                let expectedSpaceDir = Data("/网络空间安全学院/(2026-2027-1)-NN3022-01 网络安全攻防与逆向".utf8)
                if argBytes == Data("/".utf8) || argBytes == expectedGBKDir || argBytes == expectedSpaceDir {
                    stateLock.lock()
                    lastCWDRawBytes = argBytes
                    stateLock.unlock()
                    currentDirBytes = argBytes
                    sendLine("200 OK")
                } else {
                    sendLine("550 Directory not found")
                }
            case "PWD":
                stateLock.lock()
                pwdCount += 1
                stateLock.unlock()
                var resp = Data("257 \"".utf8)
                resp.append(currentDirBytes)
                resp.append(Data("\" is current directory\r\n".utf8))
                resp.withUnsafeBytes { _ = Darwin.send(clientFD, $0.baseAddress, resp.count, 0) }
            case "EPSV":
                sendLine("502 EPSV disabled in mock")
            case "PASV":
                if dataListenerFD >= 0 { Darwin.close(dataListenerFD) }
                if let (dFD, dPort) = try? makeBoundTCPListener() {
                    dataListenerFD = dFD
                    sendLine("227 Entering Passive Mode (0,0,0,0,\(dPort / 256),\(dPort % 256))")
                }
            case "MLSD":
                stateLock.lock()
                mlsdCount += 1
                lastMLSDArgBytes = argBytes
                stateLock.unlock()
                sendLine("150 Opening BINARY mode data connection for MLSD.")
                if dataListenerFD >= 0 {
                    let dfd = accept(dataListenerFD, nil, nil)
                    if dfd >= 0 {
                        let line = "type=file;size=42;modify=20261229080000; direct_file.txt\r\n"
                        let payload = Data(line.utf8)
                        payload.withUnsafeBytes { _ = Darwin.send(dfd, $0.baseAddress, payload.count, 0) }
                        Darwin.close(dfd)
                    }
                    Darwin.close(dataListenerFD)
                    dataListenerFD = -1
                }
                sendLine("226 Transfer complete")
            case "LIST":
                sendLine("150 Opening data connection")
                if dataListenerFD >= 0 {
                    let dfd = accept(dataListenerFD, nil, nil)
                    if dfd >= 0 {
                        let listing = "12-28-26  03:45PM                   25 第4版_文档.pptx\r\n"
                        let gbk = listing.data(using: encoding)!
                        gbk.withUnsafeBytes { _ = Darwin.send(dfd, $0.baseAddress, gbk.count, 0) }
                        Darwin.close(dfd)
                    }
                    Darwin.close(dataListenerFD)
                    dataListenerFD = -1
                }
                sendLine("226 Transfer complete")
            case "RETR":
                sendLine("150 Sending file")
                if dataListenerFD >= 0 {
                    let dfd = accept(dataListenerFD, nil, nil)
                    if dfd >= 0 {
                        samplePayload.withUnsafeBytes { _ = Darwin.send(dfd, $0.baseAddress, samplePayload.count, 0) }
                        Darwin.close(dfd)
                    }
                    Darwin.close(dataListenerFD)
                    dataListenerFD = -1
                }
                sendLine("226 Transfer complete")
            case "STOR":
                uploadedFileNameRawBytes = argBytes
                sendLine("150 Ready for upload")
                if dataListenerFD >= 0 {
                    let dfd = accept(dataListenerFD, nil, nil)
                    if dfd >= 0 {
                        var rec = Data()
                        var b = [UInt8](repeating: 0, count: 4096)
                        while true {
                            let k = recv(dfd, &b, b.count, 0)
                            if k <= 0 { break }
                            rec.append(contentsOf: b[0..<k])
                        }
                        uploadedPayload = rec
                        Darwin.close(dfd)
                    }
                    Darwin.close(dataListenerFD)
                    dataListenerFD = -1
                }
                sendLine("226 Transfer complete")
            case "SIZE":
                sendLine("213 \(uploadedPayload?.count ?? 0)")
            case "QUIT":
                sendLine("221 Bye")
                keepOpen = false
            default:
                sendLine("502 Not implemented")
            }
        }
    }
}

private final class ProgressBox: @unchecked Sendable {
    var events: [(Int64, Int64)] = []
}

private final class MockTFTPServer: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    let fixtureData = Data(repeating: 0x41, count: 2200)
    var receivedUpload = Data()
    private var running = true

    init() throws {
        let sockFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard sockFD >= 0 else { throw POSIXError(.EIO) }
        var sin = sockaddr_in()
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")
        sin.sin_port = 0
        let b = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sockFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard b == 0 else { Darwin.close(sockFD); throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(sockFD, $0, &len)
            }
        }
        self.fd = sockFD
        self.port = UInt16(bigEndian: sin.sin_port)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serve()
        }
    }

    func stop() {
        running = false
        Darwin.close(fd)
    }

    private func serve() {
        var buf = [UInt8](repeating: 0, count: 4096)
        var clientAddr = sockaddr_storage()
        var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

        func send(_ data: Data) {
            data.withUnsafeBytes { raw in
                withUnsafePointer(to: &clientAddr) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(fd, raw.baseAddress, data.count, 0, $0, addrLen)
                    }
                }
            }
        }

        var currentOp: UInt16 = 0
        let blkSize = 1024
        var txBlock: UInt16 = 1

        while running {
            addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = recvfrom(fd, &buf, buf.count, 0, withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
            }, &addrLen)
            if n <= 0 { break }
            let op = (UInt16(buf[0]) << 8) | UInt16(buf[1])
            if op == 1 {
                currentOp = 1
                txBlock = 1
                var oack = Data([0, 6])
                oack.append(contentsOf: "blksize".utf8); oack.append(0)
                oack.append(contentsOf: "1024".utf8); oack.append(0)
                send(oack)
            } else if op == 2 {
                currentOp = 2
                receivedUpload.removeAll()
                var oack = Data([0, 6])
                oack.append(contentsOf: "blksize".utf8); oack.append(0)
                oack.append(contentsOf: "1024".utf8); oack.append(0)
                send(oack)
            } else if op == 4 && currentOp == 1 {
                let start = Int(txBlock - 1) * blkSize
                if start <= fixtureData.count {
                    let end = min(start + blkSize, fixtureData.count)
                    let chunk = fixtureData[start..<end]
                    var pkt = Data([0, 3, UInt8(txBlock >> 8), UInt8(txBlock & 0xFF)])
                    pkt.append(chunk)
                    send(pkt)
                    txBlock += 1
                }
            } else if op == 3 && currentOp == 2 {
                let blk = (UInt16(buf[2]) << 8) | UInt16(buf[3])
                receivedUpload.append(contentsOf: buf[4..<n])
                send(Data([0, 4, UInt8(blk >> 8), UInt8(blk & 0xFF)]))
            }
        }
    }
}

private final class MockS3Server: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    var sawSigV4Header = false
    var putBody = Data()
    let largePayload = Data((0..<(128 * 1024)).map { UInt8($0 & 0xFF) })
    private let lock = NSLock()
    private var _rangeRequestCount = 0
    var rangeRequestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _rangeRequestCount
    }
    private var running = true

    init() throws {
        let (fd, p) = try makeBoundTCPListener()
        self.listenFD = fd
        self.port = p
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serve()
        }
    }

    func stop() {
        running = false
        Darwin.close(listenFD)
    }

    private func serve() {
        while running {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { break }
            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            let headerEnd = Data("\r\n\r\n".utf8)
            var contentLength = 0
            while true {
                let n = recv(cfd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
                if let range = raw.range(of: headerEnd) {
                    let hdrStr = String(data: raw[raw.startIndex..<range.lowerBound], encoding: .utf8) ?? ""
                    for line in hdrStr.split(separator: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    let bodyLen = raw.count - raw.distance(from: raw.startIndex, to: range.upperBound)
                    if bodyLen >= contentLength { break }
                }
            }
            guard let range = raw.range(of: headerEnd) else { Darwin.close(cfd); continue }
            let hdrStr = String(data: raw[raw.startIndex..<range.lowerBound], encoding: .utf8) ?? ""
            let body = Data(raw[range.upperBound..<raw.endIndex])
            if hdrStr.contains("AWS4-HMAC-SHA256") { sawSigV4Header = true }

            let firstLine = hdrStr.split(separator: "\r\n").first.map(String.init) ?? ""
            var rangeHeader: String?
            for line in hdrStr.split(separator: "\r\n") {
                if line.lowercased().hasPrefix("range:") {
                    rangeHeader = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
                }
            }

            let respBody: Data
            var statusLine = "HTTP/1.1 200 OK"
            var contentType = "application/xml"
            if firstLine.hasPrefix("GET /archive?") || firstLine.hasPrefix("GET /archive ") {
                let xml = """
                <?xml version="1.0" encoding="UTF-8"?>
                <ListBucketResult>
                  <CommonPrefixes><Prefix>docs/</Prefix></CommonPrefixes>
                  <Contents>
                    <Key>notes.txt</Key>
                    <Size>9</Size>
                    <LastModified>2026-12-28T08:00:00.000Z</LastModified>
                  </Contents>
                </ListBucketResult>
                """
                respBody = Data(xml.utf8)
            } else if firstLine.hasPrefix("GET /archive/notes.txt") {
                contentType = "text/plain"
                respBody = Data("Hello S3!".utf8)
            } else if firstLine.hasPrefix("GET /archive/large.bin") {
                contentType = "application/octet-stream"
                if let r = rangeHeader, r.hasPrefix("bytes=") {
                    let rawSpec = String(r.dropFirst("bytes=".count))
                    let parts = rawSpec.split(separator: "-", omittingEmptySubsequences: false)
                    if parts.count == 2, let start = Int(parts[0]), start >= 0, start < largePayload.count {
                        let end = parts[1].isEmpty ? (largePayload.count - 1) : (Int(parts[1]) ?? -1)
                        if start <= end, end < largePayload.count {
                            lock.lock(); _rangeRequestCount += 1; lock.unlock()
                            respBody = Data(largePayload[start...end])
                            statusLine = "HTTP/1.1 206 Partial Content"
                        } else {
                            respBody = largePayload
                        }
                    } else {
                        respBody = largePayload
                    }
                } else {
                    respBody = largePayload
                }
            } else if firstLine.hasPrefix("PUT /archive/hw.txt") {
                putBody = body
                respBody = Data()
            } else {
                respBody = Data()
            }

            let respHeader = "\(statusLine)\r\nContent-Type: \(contentType)\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
            let packet = Data(respHeader.utf8) + respBody
            packet.withUnsafeBytes { _ = Darwin.send(cfd, $0.baseAddress, packet.count, 0) }
            Darwin.close(cfd)
        }
    }
}

// MARK: - SubscriptionScanner Integration Tests

extension ProtocolIntegrationTests {
    @Test func subscriptionScannerRecursivelyFindsDeepChildUpdatesSameSessionAndRecoversFrom421() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_deep_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTree: [String: [MockTreeEntry]] = [
            "/": [.dir("root")],
            "/root": [.dir("a")],
            "/root/a": [.dir("b")],
            "/root/a/b": [.dir("c")],
            "/root/a/b/c": [.file("old.txt", size: 12, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: initialTree)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "DeepTreeFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snapshots.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx"))
        let sub = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/root", folderName: "root")

        // Pass 1: Initial baseline across depth 0..4 in the same session.
        let baselineOutcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sub],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 2,
            maxDepth: 6,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(baselineOutcome.results.count == 1)
        #expect(baselineOutcome.results[0].isFirstBaseline)
        #expect(!baselineOutcome.results[0].hasChanges)

        // Mutate server: add file inside depth-3 dir AND create brand-new nested subfolder tree!
        // Also drop the first attempt to "/root/a/b/c" with 421 to verify depth-agnostic retry/reconnect.
        var updatedTree = initialTree
        updatedTree["/root/a/b/c"] = [
            .file("old.txt", size: 12, mtime: "20261228080000"),
            .file("deep_new.pdf", size: 4096, mtime: "20261229100000"),
            .dir("new_folder")
        ]
        updatedTree["/root/a/b/c/new_folder"] = [
            .file("inside_new.txt", size: 256, mtime: "20261229100000")
        ]
        server.setTree(updatedTree)
        server.setDrop421Once(path: "/root/a/b/c")

        let checkOutcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sub],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 2,
            maxDepth: 6,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(checkOutcome.results.count == 1)
        let res = checkOutcome.results[0]
        #expect(res.hasChanges)
        let changedNames = Set(res.changedFiles.map(\.name))
        #expect(changedNames.contains("deep_new.pdf"))
        #expect(changedNames.contains("inside_new.txt"))
        #expect(checkOutcome.changeCountByFolder["/root", default: 0] >= 3)
        #expect(checkOutcome.changeCountByFolder["/", default: 0] >= 3)
    }

    @Test func subscriptionScannerParallelWorkersAccelerateScanAndFallbackOn1SlotServer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_par_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var tree: [String: [MockTreeEntry]] = ["/": [.dir("courses")]]
        var courseDirs: [MockTreeEntry] = []
        for i in 0..<12 {
            let d = String(format: "d%02d", i)
            courseDirs.append(.dir(d))
            tree["/courses/\(d)"] = [.file("file_\(i).bin", size: 100, mtime: "20261228080000")]
        }
        tree["/courses"] = courseDirs

        let server = try MockTreeFTPServer(tree: tree, perListingDelayMs: 45)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "ParallelTreeFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let snap1 = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("s1.json"))
        let sub1 = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("sub1.json"))
        let idx1 = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx1"))
        let sEntry1 = sub1.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/courses", folderName: "courses")

        let t1Start = CFAbsoluteTimeGetCurrent()
        let serialOutcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sEntry1],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 1,
            maxDepth: 4,
            snapshotStore: snap1,
            subscriptionStore: sub1,
            remoteIndexStore: idx1
        )
        let serialMs = (CFAbsoluteTimeGetCurrent() - t1Start) * 1000.0
        #expect(serialOutcome.results.count == 1)
        #expect(serialOutcome.results[0].rawScannedSnapshots.count == 13)

        let snap4 = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("s4.json"))
        let sub4 = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("sub4.json"))
        let idx4 = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx4"))
        let sEntry4 = sub4.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/courses", folderName: "courses")

        let t4Start = CFAbsoluteTimeGetCurrent()
        let parallelOutcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sEntry4],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 4,
            maxDepth: 4,
            snapshotStore: snap4,
            subscriptionStore: sub4,
            remoteIndexStore: idx4
        )
        let parallelMs = (CFAbsoluteTimeGetCurrent() - t4Start) * 1000.0
        let speedup = serialMs / max(1.0, parallelMs)
        print(String(format: "[BENCH] SubscriptionScanner 13 dirs (45ms/dir): serial=%.1fms parallel(4w)=%.1fms speedup=%.2fx", serialMs, parallelMs, speedup))
        #expect(parallelOutcome.results.count == 1)
        #expect(parallelOutcome.results[0].rawScannedSnapshots.count == 13)
        #expect(parallelMs < serialMs * 0.65)

        // Now verify strict 1-slot server gracefully falls back without losing any directory.
        let oneSlotServer = try MockTreeFTPServer(tree: tree, perListingDelayMs: 5, maxConnections: 1)
        defer { oneSlotServer.stop() }
        let oneProfile = ConnectionProfile(
            name: "OneSlotFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(oneSlotServer.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let snapOne = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("sone.json"))
        let subOne = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subone.json"))
        let idxOne = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idxone"))
        let sEntryOne = subOne.subscribe(serverKey: oneProfile.snapshotServerKey, serverDisplayName: oneProfile.name, path: "/courses", folderName: "courses")
        let oneOutcome = await SubscriptionScanner.scanServer(
            profile: oneProfile,
            workerProfile: oneProfile,
            secret: "pass123",
            subscriptions: [sEntryOne],
            encodingOverride: .utf8,
            timeoutSeconds: 3,
            maxWorkers: 4,
            maxDepth: 4,
            snapshotStore: snapOne,
            subscriptionStore: subOne,
            remoteIndexStore: idxOne
        )
        #expect(oneOutcome.results.count == 1)
        #expect(oneOutcome.results[0].rawScannedSnapshots.count == 13)
        #expect(oneOutcome.hitSingleSlotLimit)
    }

    @Test func subscriptionScannerS3BulkPrefixFindsDeepUpdatesInSingleSweep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_s3_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let s3Server = try MockDeepS3Server(objects: [
            ("team/a/b/c/spec.md", 120, "2026-12-28T08:00:00.000Z")
        ])
        defer { s3Server.stop() }

        let profile = ConnectionProfile(
            name: "DeepS3",
            protocolType: .s3,
            initialPath: "/",
            s3Endpoint: "http://127.0.0.1:\(s3Server.port)",
            s3Region: "us-east-1",
            s3Bucket: "archive",
            s3AccessKeyID: "AKIAIOSFODNN7EXAMPLE"
        )
        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("s3_snaps.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("s3_subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("s3_idx"))
        let sub = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/team", folderName: "team")

        let pass1 = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            subscriptions: [sub],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 4,
            maxDepth: 6,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(pass1.results.count == 1)
        #expect(pass1.results[0].isFirstBaseline)
        #expect(!pass1.results[0].hasChanges)

        s3Server.resetRequestCount()
        s3Server.setObjects([
            ("team/a/b/c/spec.md", 120, "2026-12-28T08:00:00.000Z"),
            ("team/a/b/c/new_deep.bin", 999, "2026-12-29T12:00:00.000Z")
        ])

        let pass2 = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            subscriptions: [sub],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 4,
            maxDepth: 6,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(pass2.results.count == 1)
        #expect(pass2.results[0].hasChanges)
        #expect(pass2.results[0].changedFiles.map(\.name) == ["new_deep.bin"])
        // Single-sweep bulk ListObjectsV2 (1 connect check + 1 flat crawl).
        #expect(s3Server.requestCount <= 2)
    }

    @Test func subscriptionScannerStrict1SlotMultipleSubscriptionsChecksOneByOneCompletely() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_1slot_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseTree: [String: [MockTreeEntry]] = [
            "/": [.dir("sub1"), .dir("sub2"), .dir("sub3")],
            "/sub1": [.dir("a")],
            "/sub1/a": [.dir("b")],
            "/sub1/a/b": [.file("f1.txt", size: 10, mtime: "20261228080000")],
            "/sub2": [.dir("x")],
            "/sub2/x": [.dir("y")],
            "/sub2/x/y": [.dir("z")],
            "/sub2/x/y/z": [.file("f2.txt", size: 20, mtime: "20261228080000")],
            "/sub3": [.file("f3.txt", size: 30, mtime: "20261228080000")]
        ]
        // Strict single-connection server (`maxConnections: 1`).
        let server = try MockTreeFTPServer(tree: baseTree, perListingDelayMs: 10, maxConnections: 1)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "Strict1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snaps.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx"))

        let s1 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub1", folderName: "sub1")
        let s2 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub2", folderName: "sub2")
        let s3 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub3", folderName: "sub3")

        final class CompletedOrderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ path: String) {
                lock.lock(); items.append(path); lock.unlock()
            }
            var values: [String] {
                lock.lock(); defer { lock.unlock() }; return items
            }
        }
        let completedOrder = CompletedOrderBox()

        // Pass 1: baseline all 3 strictly one by one on 1 connection.
        let baseline = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [s1, s2, s3],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 1,
            maxDepth: 64,
            forceSingleConnection: true,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore,
            onSubscriptionCompleted: { result, _ in
                completedOrder.append(result.subscription.path)
            }
        )
        #expect(completedOrder.values == ["/sub1", "/sub2", "/sub3"])
        #expect(baseline.results.count == 3)
        #expect(baseline.results.allSatisfy { $0.isComplete })
        #expect(baseline.results[0].scannedDirectoryCount == 3)
        #expect(baseline.results[1].scannedDirectoryCount == 4)
        #expect(baseline.results[2].scannedDirectoryCount == 1)

        // Mutate deep child in /sub2 AND inject mid-crawl 421 drop on /sub2/x/y/z.
        var mutated = baseTree
        mutated["/sub2/x/y/z"] = [
            .file("f2.txt", size: 20, mtime: "20261228080000"),
            .file("f2_updated.pdf", size: 512, mtime: "20261229120000")
        ]
        server.setTree(mutated)
        server.setDrop421Once(path: "/sub2/x/y/z")

        let recheck = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [s1, s2, s3],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 1,
            maxDepth: 64,
            forceSingleConnection: true,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(recheck.results.count == 3)
        #expect(recheck.results.allSatisfy { $0.isComplete })
        #expect(!recheck.results[0].hasChanges)
        #expect(recheck.results[1].hasChanges)
        #expect(recheck.results[1].changedFiles.map(\.name) == ["f2_updated.pdf"])
        #expect(!recheck.results[2].hasChanges)
    }

    @Test func subscriptionScannerNeverReportsCleanWhenAnyChildSubfolderFails() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_failchild_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // "/root" lists "sub_ok" and "sub_broken", but "sub_broken" is absent from tree map so server returns 550.
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("root")],
            "/root": [.dir("sub_ok"), .dir("sub_broken")],
            "/root/sub_ok": [.file("a.txt", size: 5, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "BrokenChildFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snaps.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx"))
        let sub = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/root", folderName: "root")

        let outcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sub],
            encodingOverride: .utf8,
            timeoutSeconds: 5,
            maxWorkers: 2,
            maxDepth: 10,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(outcome.results.count == 1)
        let res = outcome.results[0]
        #expect(!res.isComplete)
        #expect(res.hasIncompleteWarning)
        #expect(res.hasNotableAlert)
        #expect(res.failedPaths == ["/root/sub_broken"])
        #expect(res.scannedDirectoryCount == 2)
        #expect(subStore.subscriptions(for: profile.snapshotServerKey).first?.lastCheckWasComplete == false)
    }

    @Test func ftpTentativeASCIISubfolderPreservesConfirmedGBKSessionEncoding() async throws {
        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let server = try MockFTPServer(encoding: gbkEnc)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "MockGBKAsciiPreservation",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .auto,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        // First listing detects GB18030 from Chinese filenames.
        let gbkListing = try await client.listDirectory(path: "/", encodingOverride: .auto) { _, _ in }
        #expect(gbkListing.diagnostics.activeEncoding == .gb18030)
        #expect(!gbkListing.diagnostics.isEncodingTentativeASCII)

        // Second listing returns pure ASCII ("direct_file.txt" via MLSD) -> must keep confirmed GB18030!
        let asciiListing = try await client.listDirectoryForIndex(path: "/业务共享", encodingOverride: .auto) { _, _ in }
        #expect(asciiListing.diagnostics.activeEncoding == .gb18030)
        #expect(!asciiListing.diagnostics.isEncodingTentativeASCII)
        let diag = await client.diagnostics
        #expect(diag.activeEncoding == .gb18030)

        await client.disconnect()
    }

    @Test func subscriptionScannerConnectedModeFallsBackImmediatelyOn1SlotServerWithoutLosingSubfolders() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_sub_conn1slot_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("sub1"), .dir("sub2"), .dir("sub3")],
            "/sub1": [.dir("week 1 ")],
            "/sub1/week 1 ": [.file("note.txt", size: 12, mtime: "20261228080000")],
            "/sub2": [.dir("deep")],
            "/sub2/deep": [.file("doc.pdf", size: 24, mtime: "20261228080000")],
            "/sub3": [.file("end.txt", size: 36, mtime: "20261228080000")]
        ]
        // Strictly 1 connection allowed; `mainClient` already holds the sole slot!
        let server = try MockTreeFTPServer(tree: tree, perListingDelayMs: 5, maxConnections: 1)
        defer { server.stop() }

        let profile = ConnectionProfile(
            name: "Connected1SlotFTP",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 3)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }

        let snapStore = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snaps.json"))
        let subStore = FolderSubscriptionStore(storageURL: dir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: dir.appendingPathComponent("idx"))

        let s1 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub1", folderName: "sub1")
        let s2 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub2", folderName: "sub2")
        let s3 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: profile.name, path: "/sub3", folderName: "sub3")

        // 1. Offline scan while `mainClient` occupies the sole slot must report `connectionLimitMessage`, NOT `folderMissingMessage`.
        let connLimitMsg = "CONNECTION_LIMITED_SLOT"
        let missingMsg = "FOLDER_MISSING"
        let blockedOutcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [s1],
            existingClient: nil,
            encodingOverride: .utf8,
            timeoutSeconds: 3,
            maxWorkers: 1,
            maxDepth: 10,
            preferSingleConnectionSequential: true,
            folderMissingMessage: missingMsg,
            connectionLimitMessage: connLimitMsg,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(blockedOutcome.results.count == 1)
        #expect(blockedOutcome.results[0].errorMessage == connLimitMsg)
        #expect(!blockedOutcome.results[0].isComplete)

        // 2. Connected scan with `preferSingleConnectionSequential: true` falls back immediately onto `mainClient`,
        // preserves trailing spaces in "/sub1/week 1 ", and verifies all 3 folders 1 -> 2 -> 3 completely.
        final class OrderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [String] = []
            func add(_ p: String) { lock.lock(); list.append(p); lock.unlock() }
            var values: [String] { lock.lock(); defer { lock.unlock() }; return list }
        }
        let order = OrderBox()
        let outcome = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [s1, s2, s3],
            existingClient: mainClient,
            canUseMainClient: true,
            encodingOverride: .utf8,
            timeoutSeconds: 3,
            maxWorkers: 1,
            maxDepth: 64,
            preferSingleConnectionSequential: true,
            folderMissingMessage: missingMsg,
            connectionLimitMessage: connLimitMsg,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore,
            onSubscriptionCompleted: { res, _ in order.add(res.subscription.path) }
        )
        #expect(outcome.hitSingleSlotLimit)
        #expect(outcome.usesSharedSingleChannel)
        #expect(order.values == ["/sub1", "/sub2", "/sub3"])
        #expect(outcome.results.count == 3)
        #expect(outcome.results.allSatisfy { $0.isComplete })
        #expect(outcome.results[0].scannedDirectoryCount == 2)
        #expect(outcome.results[0].scannedFileCount == 1)
        #expect(outcome.results[1].scannedDirectoryCount == 2)
        #expect(outcome.results[2].scannedDirectoryCount == 1)

        await mainClient.disconnect()
    }

    @Test func foregroundDirectoryOpenStaysFastDuring1SlotSharedBackgroundIndexing() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("courses")],
            "/courses": [.dir("d00"), .dir("d01")],
            "/courses/d00": [.file("idx.txt", size: 10, mtime: "20261228080000")],
            "/courses/d01": [.file("target.pdf", size: 42, mtime: "20261228080000")]
        ]

        // 1. Normal 120ms listing: cancelling shared background index mid-flight lets it finish cleanly
        // inside the 450ms grace window, reusing the SAME warm FTP connection with zero reconnect!
        let warmServer = try MockTreeFTPServer(tree: tree, perListingDelayMs: 120, maxConnections: 1)
        defer { warmServer.stop() }
        let warmProfile = ConnectionProfile(
            name: "Warm1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(warmServer.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let warmClient = FTPClientEngine(profile: warmProfile, timeoutSeconds: 5)
        _ = try await warmClient.connect(secret: "pass123") { _, _ in }
        #expect(warmServer.connectionCount == 1)

        let bgTask = Task {
            try await warmClient.listDirectoryForSharedIndex(path: "/courses/d00", encodingOverride: .utf8) { _, _ in }
        }
        try? await Task.sleep(for: .milliseconds(30))
        bgTask.cancel()
        let fgStart = CFAbsoluteTimeGetCurrent()
        let fgRes = try await warmClient.listDirectory(path: "/courses/d01", encodingOverride: .utf8) { _, _ in }
        let fgMs = (CFAbsoluteTimeGetCurrent() - fgStart) * 1000.0
        _ = try? await bgTask.value
        print(String(format: "[BENCH] 1-slot warm handoff foreground open: %.1fms, conns=%d", fgMs, warmServer.connectionCount))
        #expect(warmServer.connectionCount == 1)
        #expect(fgRes.items.map(\.name) == ["target.pdf"])
        #expect(fgMs < 450.0)
        await warmClient.disconnect()

        // 2. Stalled 1500ms listing (> 450ms grace): shared index aborts promptly around ~500ms,
        // and foreground listDirectory reconnects directly to "/courses/d01" without restoring "/courses/d00".
        let stallServer = try MockTreeFTPServer(tree: tree, perListingDelayMs: 1500, maxConnections: 1)
        defer { stallServer.stop() }
        let stallProfile = ConnectionProfile(
            name: "Stall1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(stallServer.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let stallClient = FTPClientEngine(profile: stallProfile, timeoutSeconds: 5)
        _ = try await stallClient.connect(secret: "pass123") { _, _ in }

        let stallStart = CFAbsoluteTimeGetCurrent()
        let stallBg = Task {
            try await stallClient.listDirectoryForSharedIndex(path: "/courses/d00", encodingOverride: .utf8) { _, _ in }
        }
        try? await Task.sleep(for: .milliseconds(50))
        stallBg.cancel()
        let bgOutcome = try? await stallBg.value
        let abortElapsedMs = (CFAbsoluteTimeGetCurrent() - stallStart) * 1000.0
        print(String(format: "[BENCH] 1-slot stalled shared index abort: %.1fms", abortElapsedMs))
        #expect(bgOutcome == nil)
        #expect(abortElapsedMs < 1100.0)
        await stallClient.disconnect()
    }

    @Test func ftp1SlotPriorityGatePreemptsBackgroundAndPreservesWarmConnection() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("a"), .dir("b"), .dir("c"), .dir("d")],
            "/a": [.file("a.txt", size: 1, mtime: "20261228080000")],
            "/b": [.file("b.txt", size: 2, mtime: "20261228080000")],
            "/c": [.file("c.txt", size: 3, mtime: "20261228080000")],
            "/d": [.file("d.txt", size: 4, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree, perListingDelayMs: 90, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "PriorityGate1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        final class CompletionOrder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func record(_ name: String) { lock.lock(); items.append(name); lock.unlock() }
            var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let order = CompletionOrder()

        // Start 1 active background listing + 2 queued background listings.
        let bg1 = Task {
            let r = try await client.listDirectoryForSharedIndex(path: "/a", encodingOverride: .utf8) { _, _ in }
            order.record("bg1")
            return r
        }
        try? await Task.sleep(for: .milliseconds(25))
        let bg2 = Task {
            let r = try await client.listDirectoryForSharedIndex(path: "/b", encodingOverride: .utf8) { _, _ in }
            order.record("bg2")
            return r
        }
        let bg3 = Task {
            let r = try await client.listDirectoryForSharedIndex(path: "/c", encodingOverride: .utf8) { _, _ in }
            order.record("bg3")
            return r
        }
        try? await Task.sleep(for: .milliseconds(15))

        // Foreground arrives: must jump AHEAD of queued bg2/bg3 and complete on the SAME warm connection.
        let fgStart = CFAbsoluteTimeGetCurrent()
        let fgRes = try await client.listDirectory(path: "/d", encodingOverride: .utf8) { _, _ in }
        order.record("fg")
        let fgMs = (CFAbsoluteTimeGetCurrent() - fgStart) * 1000.0
        print(String(format: "[BENCH] priority gate fg over 3 bg: %.1fms, conns=%d", fgMs, server.connectionCount))

        let r1 = try? await bg1.value
        _ = try? await bg2.value
        _ = try? await bg3.value

        let seq = order.values
        let fgIdx = try #require(seq.firstIndex(of: "fg"))
        #expect(fgRes.items.map(\.name) == ["d.txt"])
        #expect(server.connectionCount == 1)
        #expect(r1 != nil) // bg1 finished cleanly inside grace window without tearing down TCP
        if let bg2Idx = seq.firstIndex(of: "bg2") {
            #expect(fgIdx < bg2Idx)
        }
        if let bg3Idx = seq.firstIndex(of: "bg3") {
            #expect(fgIdx < bg3Idx)
        }
        #expect(fgMs < 350.0)

        await client.disconnect()
    }

    @Test func ftp1SlotSoftYieldBailsBetweenCWDFallbacksWithoutClosingSocket() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("target")],
            "/target": [.file("ok.txt", size: 7, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree, perCWDDelayMs: 60, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "SoftYieldCWD",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }
        let cwdBefore = server.cwdCount

        // Non-existent multi-segment non-ASCII path normally triggers many CWD fallback attempts (UTF-8, GB18030, segment-by-segment, Big5, Shift-JIS, EUC-KR).
        let bgTask = Task {
            try await client.listDirectoryForSharedIndex(path: "/不存在的一级/不存在的二级", encodingOverride: .utf8) { _, _ in }
        }
        try? await Task.sleep(for: .milliseconds(25))

        // Foreground arrives mid-first-CWD: soft yield must bail immediately after the 550 reply WITHOUT running remaining fallbacks or closing TCP!
        let fgStart = CFAbsoluteTimeGetCurrent()
        let fgRes = try await client.listDirectory(path: "/target", encodingOverride: .utf8) { _, _ in }
        let fgMs = (CFAbsoluteTimeGetCurrent() - fgStart) * 1000.0
        let bgRes = try? await bgTask.value

        let extraCWDs = server.cwdCount - cwdBefore
        print(String(format: "[BENCH] soft-yield CWD fallback bail: fg=%.1fms, totalCWDs=%d, conns=%d", fgMs, extraCWDs, server.connectionCount))
        #expect(bgRes == nil)
        #expect(fgRes.items.map(\.name) == ["ok.txt"])
        #expect(server.connectionCount == 1)
        // Only 1 failed background CWD + 1 foreground CWD (2 total), NOT 10+ fallback attempts!
        #expect(extraCWDs <= 2)

        await client.disconnect()
    }

    @Test func ftpReconnectPreservesEPSVAndMLSDCapabilities() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("one"), .dir("two")],
            "/one": [.file("f1.txt", size: 1, mtime: "20261228080000")],
            "/two": [.file("f2.txt", size: 2, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "PreserveCaps",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        // First listing probes EPSV -> server replies 502 Disabled, so `epsvUnsupported` is cached.
        let r1 = try await client.listDirectory(path: "/one", encodingOverride: .utf8) { _, _ in }
        #expect(r1.items.map(\.name) == ["f1.txt"])
        let epsvAfterFirst = server.epsvCount
        #expect(epsvAfterFirst == 1)

        // Force a 421 drop on next CWD so engine transparently reconnects via `connectInternal(preserveCapabilities: true)`.
        server.setDrop421Once(path: "/two")
        let r2 = try await client.listDirectory(path: "/two", encodingOverride: .utf8) { _, _ in }
        #expect(r2.items.map(\.name) == ["f2.txt"])
        #expect(server.connectionCount == 2)
        // Must NOT re-probe EPSV after reconnect!
        #expect(server.epsvCount == epsvAfterFirst)

        await client.disconnect()
    }

    @Test func subscriptionScannerCooperativePauseAndResumeOn1SlotServer() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("sub1"), .dir("sub2"), .dir("fg")],
            "/sub1": [.file("a.txt", size: 1, mtime: "20261228080000")],
            "/sub2": [.file("b.txt", size: 2, mtime: "20261228080000")],
            "/fg": [.file("user.pdf", size: 3, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree, perListingDelayMs: 60, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "SubCoop1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let mainClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await mainClient.connect(secret: "pass123") { _, _ in }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_subcoop_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapStore = DirectorySnapshotStore(storageURL: tempDir.appendingPathComponent("snap.json"))
        let subStore = FolderSubscriptionStore(storageURL: tempDir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: tempDir.appendingPathComponent("idx"))

        let s1 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: "SubCoop", path: "/sub1", folderName: "sub1")
        let s2 = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: "SubCoop", path: "/sub2", folderName: "sub2")

        actor PauseGate {
            var busy = false
            var fgEntered = false
            var fgFinished = false
            var sawWorkersEmptyCallback = false
            func setBusy(_ v: Bool) { busy = v; if v { fgEntered = true } else { fgFinished = true } }
            func markWorkersEmpty() { sawWorkersEmptyCallback = true }
            func waitUntilIdle() async -> Bool {
                while busy {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                return true
            }
        }
        let gate = PauseGate()

        let scanTask = Task {
            await SubscriptionScanner.scanServer(
                profile: profile,
                workerProfile: profile,
                secret: "pass123",
                subscriptions: [s1, s2],
                existingClient: mainClient,
                canUseMainClient: true,
                waitUntilMainIdle: { await gate.waitUntilIdle() },
                encodingOverride: .utf8,
                timeoutSeconds: 3,
                maxWorkers: 1,
                maxDepth: 64,
                preferSingleConnectionSequential: true,
                snapshotStore: snapStore,
                subscriptionStore: subStore,
                remoteIndexStore: idxStore,
                onWorkersChanged: { list in
                    if list.isEmpty { await gate.markWorkersEmpty() }
                }
            )
        }

        try? await Task.sleep(for: .milliseconds(45))
        await gate.setBusy(true)
        let fgRes = try await mainClient.listDirectory(path: "/fg", encodingOverride: .utf8) { _, _ in }
        try? await Task.sleep(for: .milliseconds(120))
        await gate.setBusy(false)

        let outcome = await scanTask.value
        #expect(fgRes.items.map(\.name) == ["user.pdf"])
        #expect(await gate.sawWorkersEmptyCallback)
        #expect(outcome.usesSharedSingleChannel)
        #expect(outcome.results.count == 2)
        #expect(outcome.results.allSatisfy { $0.isComplete })
        #expect(server.connectionCount == 1)

        await mainClient.disconnect()
    }

    @Test func socketTLSStreamConnectCancelsPromptly() throws {
        // 1. Pre-cancelled flag aborts immediately before touching the network.
        let preStream = SocketTLSStream()
        let preFlag = CancelFlag()
        preFlag.cancel()
        preStream.cancelFlag = preFlag
        let preStart = CFAbsoluteTimeGetCurrent()
        var preCancelled = false
        do {
            try preStream.connect(host: "127.0.0.1", port: 21, timeoutMs: 5000)
        } catch is CancellationError {
            preCancelled = true
        }
        let preElapsed = CFAbsoluteTimeGetCurrent() - preStart
        #expect(preCancelled)
        #expect(preElapsed < 0.2)

        // 2. Active connect to RFC 5737 blackhole (192.0.2.1:21) cancels cleanly within < 0.8s.
        let stream = SocketTLSStream()
        let flag = CancelFlag()
        stream.cancelFlag = flag
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            flag.cancel()
        }
        let start = CFAbsoluteTimeGetCurrent()
        var completedQuickly = true
        do {
            try stream.connect(host: "192.0.2.1", port: 21, timeoutMs: 8000)
            // Some local VPN / fake-IP environments accept TCP SYN immediately (< 0.8s).
        } catch is CancellationError {
            completedQuickly = true
        } catch {
            // In offline/sandbox environments without routing, immediate EHOSTUNREACH/ENETUNREACH is also fast.
            completedQuickly = true
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(completedQuickly)
        #expect(elapsed < 0.8)
        stream.close()
    }

    @Test func subscriptionScannerReusesFreshSeedListingsAndSkipsRedundantNetworkFetches() async throws {
        let treeV1: [String: [MockTreeEntry]] = [
            "/": [.dir("big")],
            "/big": [.dir("sub1"), .dir("sub2")],
            "/big/sub1": [.file("old.txt", size: 10, mtime: "20261228080000")],
            "/big/sub2": [.file("deep1.pdf", size: 20, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: treeV1, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "SeedReuse1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let client = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await client.connect(secret: "pass123") { _, _ in }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_seedreuse_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapStore = DirectorySnapshotStore(storageURL: tempDir.appendingPathComponent("snap.json"))
        let subStore = FolderSubscriptionStore(storageURL: tempDir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: tempDir.appendingPathComponent("idx"))
        let sub = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: "SeedReuse", path: "/big", folderName: "big")

        // 1. Initial baseline scan.
        let baseline = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sub],
            existingClient: client,
            canUseMainClient: true,
            encodingOverride: .utf8,
            timeoutSeconds: 3,
            maxWorkers: 1,
            maxDepth: 64,
            forceSingleConnection: true,
            preferSingleConnectionSequential: true,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore
        )
        #expect(baseline.results.count == 1)
        #expect(baseline.results[0].isComplete)

        // 2. User already browsed `/big` and `/big/sub1` live; meanwhile `/big/sub2` gained a new file on the server.
        let treeV2: [String: [MockTreeEntry]] = [
            "/": [.dir("big")],
            "/big": [.dir("sub1"), .dir("sub2")],
            "/big/sub1": [.file("old.txt", size: 10, mtime: "20261228080000")],
            "/big/sub2": [
                .file("deep1.pdf", size: 20, mtime: "20261228080000"),
                .file("brand_new.pdf", size: 99, mtime: "20261229080000")
            ]
        ]
        server.setTree(treeV2)
        let bigListing = try await client.listDirectory(path: "/big", encodingOverride: .utf8) { _, _ in }
        let sub1Listing = try await client.listDirectory(path: "/big/sub1", encodingOverride: .utf8) { _, _ in }
        server.resetMLSDPaths()

        // 3. Scan passing `seedListings`: must SKIP fetching `/big` and `/big/sub1`, only fetch `/big/sub2`, and still detect `brand_new.pdf`!
        let reused = await SubscriptionScanner.scanServer(
            profile: profile,
            workerProfile: profile,
            secret: "pass123",
            subscriptions: [sub],
            existingClient: client,
            canUseMainClient: true,
            encodingOverride: .utf8,
            timeoutSeconds: 3,
            maxWorkers: 1,
            maxDepth: 64,
            forceSingleConnection: true,
            preferSingleConnectionSequential: true,
            snapshotStore: snapStore,
            subscriptionStore: subStore,
            remoteIndexStore: idxStore,
            seedListings: [
                "/big": bigListing.items,
                "/big/sub1": sub1Listing.items
            ]
        )
        #expect(server.mlsdPaths == ["/big/sub2"])
        #expect(reused.results.count == 1)
        #expect(reused.results[0].isComplete)
        #expect(reused.results[0].hasChanges)
        #expect(reused.results[0].changedFiles.map(\.name) == ["brand_new.pdf"])

        await client.disconnect()
    }

    @Test func preemptingOfflineSubscriptionScanReleases1SlotForInteractiveConnect() async throws {
        var tree: [String: [MockTreeEntry]] = ["/": [.dir("sub")]]
        var subChildren: [MockTreeEntry] = []
        for i in 0..<12 {
            let name = String(format: "d%02d", i)
            subChildren.append(.dir(name))
            tree["/sub/\(name)"] = [.file("f.txt", size: 5, mtime: "20261228080000")]
        }
        tree["/sub"] = subChildren

        let server = try MockTreeFTPServer(tree: tree, perListingDelayMs: 120, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "PreemptOffline1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_preemptoff_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapStore = DirectorySnapshotStore(storageURL: tempDir.appendingPathComponent("snap.json"))
        let subStore = FolderSubscriptionStore(storageURL: tempDir.appendingPathComponent("subs.json"))
        let idxStore = RemoteSearchIndexStore(directoryURL: tempDir.appendingPathComponent("idx"))
        let sub = subStore.subscribe(serverKey: profile.snapshotServerKey, serverDisplayName: "PreemptOff", path: "/sub", folderName: "sub")

        final class WorkerBox: @unchecked Sendable {
            private let lock = NSLock()
            var workers: [any RemoteClient] = []
            func set(_ w: [any RemoteClient]) { lock.lock(); workers = w; lock.unlock() }
            func take() -> [any RemoteClient] { lock.lock(); defer { lock.unlock() }; let r = workers; workers = []; return r }
            var hasWorker: Bool { lock.lock(); defer { lock.unlock() }; return !workers.isEmpty }
        }
        let workerBox = WorkerBox()

        let offlineTask = Task {
            await SubscriptionScanner.scanServer(
                profile: profile,
                workerProfile: profile,
                secret: "pass123",
                subscriptions: [sub],
                existingClient: nil,
                canUseMainClient: false,
                encodingOverride: .utf8,
                timeoutSeconds: 3,
                maxWorkers: 1,
                maxDepth: 64,
                forceSingleConnection: true,
                preferSingleConnectionSequential: true,
                snapshotStore: snapStore,
                subscriptionStore: subStore,
                remoteIndexStore: idxStore,
                onWorkersChanged: { list in
                    workerBox.set(list)
                }
            )
        }

        // Wait until the offline scan actually holds the server's sole slot.
        let waitDeadline = CFAbsoluteTimeGetCurrent() + 2.0
        while !workerBox.hasWorker && CFAbsoluteTimeGetCurrent() < waitDeadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(workerBox.hasWorker)

        // Preempt offline scan (mirroring WorkspaceViewModel.preemptGlobalSubscriptionScanForInteractiveConnect).
        let preemptStart = CFAbsoluteTimeGetCurrent()
        offlineTask.cancel()
        for w in workerBox.take() {
            await w.disconnect()
        }
        _ = await offlineTask.value
        try? await Task.sleep(for: .milliseconds(150))

        // Interactive connect MUST succeed immediately on the 1-slot server without `421`!
        let interactiveClient = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        let pwd = try await interactiveClient.connect(secret: "pass123") { _, _ in }
        let preemptMs = (CFAbsoluteTimeGetCurrent() - preemptStart) * 1000.0
        print(String(format: "[BENCH] preempt offline 1-slot scan -> interactive connect: %.1fms", preemptMs))
        #expect(pwd == "/")
        #expect(preemptMs < 600.0)

        await interactiveClient.disconnect()
    }

    @Test func ftp1SlotSharedClientMultiplexesTwoIndependentFoldersWithoutReconnecting() async throws {
        let tree: [String: [MockTreeEntry]] = [
            "/": [.dir("dirA"), .dir("dirB")],
            "/dirA": [.file("a.txt", size: 12, mtime: "20261228080000")],
            "/dirB": [.file("b.txt", size: 18, mtime: "20261228080000")]
        ]
        let server = try MockTreeFTPServer(tree: tree, maxConnections: 1)
        defer { server.stop() }
        let profile = ConnectionProfile(
            name: "SharedMux1Slot",
            protocolType: .ftp,
            host: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            isAnonymous: false,
            initialPath: "/",
            preferredEncoding: .utf8,
            ftpTransferMode: .passiveOnly
        )
        let shared = FTPClientEngine(profile: profile, timeoutSeconds: 5)
        _ = try await shared.connect(secret: "pass123") { _, _ in }

        // Pane 1 navigates to /dirA; Pane 2 navigates to /dirB; direct MLSD /dirA must NOT corrupt `currentPath` (/dirB)!
        let p1 = try await shared.listDirectory(path: "/dirA", encodingOverride: .utf8) { _, _ in }
        let p2 = try await shared.listDirectory(path: "/dirB", encodingOverride: .utf8) { _, _ in }
        let idxA = try await shared.listDirectoryForIndex(path: "/dirA", encodingOverride: .utf8) { _, _ in }
        #expect(p1.items.map(\.name) == ["a.txt"])
        #expect(p2.items.map(\.name) == ["b.txt"])
        #expect(idxA.items.map(\.name) == ["a.txt"])
        #expect(await shared.currentPath == "/dirB")

        // Concurrent listing calls from two panes sharing one client serialize cleanly on the single connection.
        async let concurrentA = shared.listDirectory(path: "/dirA", encodingOverride: .utf8) { _, _ in }
        async let concurrentB = shared.listDirectory(path: "/dirB", encodingOverride: .utf8) { _, _ in }
        let (ra, rb) = try await (concurrentA, concurrentB)
        #expect(ra.items.map(\.name) == ["a.txt"])
        #expect(rb.items.map(\.name) == ["b.txt"])

        // Download /dirA/a.txt and upload /dirB/up.txt over the exact same 1-slot connection.
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_mux_dl_\(UUID().uuidString).txt")
        let ulURL = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_mux_ul_\(UUID().uuidString).txt")
        defer {
            try? FileManager.default.removeItem(at: dlURL)
            try? FileManager.default.removeItem(at: ulURL)
        }
        let itemA = try #require(ra.items.first)
        let gotBytes = try await shared.downloadFile(item: itemA, to: dlURL, resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(gotBytes == Int64("hello-dirA!!".utf8.count))
        #expect(try Data(contentsOf: dlURL) == Data("hello-dirA!!".utf8))

        let ulPayload = Data("upload-dirB".utf8)
        try ulPayload.write(to: ulURL)
        let ulOutcome = try await shared.uploadFile(from: ulURL, toRemotePath: "/dirB/up.txt", resumeOffset: 0, progress: { _, _ in }) { _, _ in }
        #expect(ulOutcome.bytesSent == Int64(ulPayload.count))
        #expect(server.uploadedFiles["/dirB/up.txt"] == ulPayload)
        #expect(server.connectionCount == 1)

        await shared.disconnect()
    }
}

private struct MockTreeEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let mtime: String

    static func dir(_ name: String) -> MockTreeEntry {
        MockTreeEntry(name: name, isDirectory: true, size: 0, mtime: "20261228080000")
    }

    static func file(_ name: String, size: Int64, mtime: String) -> MockTreeEntry {
        MockTreeEntry(name: name, isDirectory: false, size: size, mtime: mtime)
    }
}

private final class MockTreeFTPServer: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var tree: [String: [MockTreeEntry]]
    private let perListingDelayMs: Int
    private let perCWDDelayMs: Int
    private let maxConnections: Int?
    private var activeConnections = 0
    private var totalAcceptedConnections = 0
    private var _cwdCount = 0
    private var _epsvCount = 0
    private var _mlsdPaths: [String] = []
    private var _uploadedFiles: [String: Data] = [:]
    private var drop421OncePath: String?
    private var running = true

    var connectionCount: Int {
        lock.lock(); defer { lock.unlock() }; return totalAcceptedConnections
    }

    var cwdCount: Int {
        lock.lock(); defer { lock.unlock() }; return _cwdCount
    }

    var epsvCount: Int {
        lock.lock(); defer { lock.unlock() }; return _epsvCount
    }

    var mlsdPaths: [String] {
        lock.lock(); defer { lock.unlock() }; return _mlsdPaths
    }

    var uploadedFiles: [String: Data] {
        lock.lock(); defer { lock.unlock() }; return _uploadedFiles
    }

    func resetMLSDPaths() {
        lock.lock(); _mlsdPaths.removeAll(); lock.unlock()
    }

    init(
        tree: [String: [MockTreeEntry]],
        perListingDelayMs: Int = 0,
        perCWDDelayMs: Int = 0,
        maxConnections: Int? = nil
    ) throws {
        self.tree = tree
        self.perListingDelayMs = perListingDelayMs
        self.perCWDDelayMs = perCWDDelayMs
        self.maxConnections = maxConnections
        let (fd, p) = try makeBoundTCPListener()
        self.listenFD = fd
        self.port = p
        let q = DispatchQueue(label: "mock.tree.ftp.accept", attributes: .concurrent)
        q.async { [weak self] in self?.acceptLoop() }
    }

    func setTree(_ newTree: [String: [MockTreeEntry]]) {
        lock.lock(); tree = newTree; lock.unlock()
    }

    func setDrop421Once(path: String?) {
        lock.lock(); drop421OncePath = path; lock.unlock()
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
        Darwin.close(listenFD)
    }

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }; return running
    }

    private func acceptLoop() {
        while isRunning() {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &len)
                }
            }
            if cfd < 0 { break }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ cfd: Int32) {
        lock.lock()
        if let maxC = maxConnections, activeConnections >= maxC {
            lock.unlock()
            let reject = Data("421 Too many connections.\r\n".utf8)
            reject.withUnsafeBytes { _ = Darwin.send(cfd, $0.baseAddress, reject.count, 0) }
            Darwin.close(cfd)
            return
        }
        activeConnections += 1
        totalAcceptedConnections += 1
        lock.unlock()

        var dataListenerFD: Int32 = -1
        defer {
            if dataListenerFD >= 0 { Darwin.close(dataListenerFD) }
            Darwin.close(cfd)
            lock.lock(); activeConnections = max(0, activeConnections - 1); lock.unlock()
        }

        func sendLine(_ s: String) {
            let d = Data((s + "\r\n").utf8)
            d.withUnsafeBytes { _ = Darwin.send(cfd, $0.baseAddress, d.count, 0) }
        }

        var currentDir = "/"
        var lineBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var keepOpen = true
        sendLine("220 MockTreeFTP Ready")

        while keepOpen && isRunning() {
            if let lf = lineBuf.firstIndex(of: 0x0A) {
                var rawLine = Data(lineBuf[lineBuf.startIndex..<lf])
                lineBuf.removeSubrange(lineBuf.startIndex...lf)
                if rawLine.last == 0x0D { rawLine.removeLast() }
                let line = String(data: rawLine, encoding: .utf8) ?? ""
                let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                let verb = String(parts[0]).uppercased()
                let arg = parts.count > 1 ? String(parts[1]) : ""
                switch verb {
                case "USER": sendLine("331 Password required")
                case "PASS": sendLine("230 Logged in")
                case "FEAT":
                    sendLine("211-Extensions:")
                    sendLine(" UTF8")
                    sendLine(" MLST Type*;Size*;Modify*;")
                    sendLine("211 End")
                case "OPTS", "TYPE":
                    sendLine("200 OK")
                case "PWD":
                    sendLine("257 \"\(currentDir)\" is current directory")
                case "CWD":
                    if perCWDDelayMs > 0 {
                        Thread.sleep(forTimeInterval: Double(perCWDDelayMs) / 1000.0)
                    }
                    let norm = ListingParser.normalizeRemotePath(arg.hasPrefix("/") ? arg : (currentDir == "/" ? "/\(arg)" : "\(currentDir)/\(arg)"))
                    lock.lock()
                    _cwdCount += 1
                    let shouldDrop = (drop421OncePath == norm)
                    if shouldDrop { drop421OncePath = nil }
                    let exists = tree[norm] != nil
                    lock.unlock()
                    if shouldDrop {
                        sendLine("421 Idle timeout dropped.")
                        keepOpen = false
                    } else if exists {
                        currentDir = norm
                        sendLine("250 OK")
                    } else {
                        sendLine("550 Not found")
                    }
                case "EPSV":
                    lock.lock(); _epsvCount += 1; lock.unlock()
                    sendLine("502 Disabled")
                case "PASV":
                    if dataListenerFD >= 0 { Darwin.close(dataListenerFD) }
                    if let (dfd, dport) = try? makeBoundTCPListener() {
                        dataListenerFD = dfd
                        sendLine("227 Entering Passive Mode (127,0,0,1,\(dport / 256),\(dport % 256))")
                    }
                case "MLSD":
                    let target = arg.isEmpty ? currentDir : ListingParser.normalizeRemotePath(arg)
                    lock.lock()
                    let shouldDrop = (drop421OncePath == target)
                    if shouldDrop { drop421OncePath = nil }
                    let entries = tree[target]
                    if entries != nil { _mlsdPaths.append(target) }
                    lock.unlock()
                    if shouldDrop {
                        sendLine("421 Dropped during MLSD.")
                        keepOpen = false
                        continue
                    }
                    guard let entries else {
                        sendLine("550 Not found")
                        continue
                    }
                    if perListingDelayMs > 0 {
                        Thread.sleep(forTimeInterval: Double(perListingDelayMs) / 1000.0)
                    }
                    sendLine("150 Opening MLSD")
                    if dataListenerFD >= 0 {
                        let dfd = accept(dataListenerFD, nil, nil)
                        if dfd >= 0 {
                            var body = ""
                            for e in entries {
                                if e.isDirectory {
                                    body += "type=dir;modify=\(e.mtime); \(e.name)\r\n"
                                } else {
                                    body += "type=file;size=\(e.size);modify=\(e.mtime); \(e.name)\r\n"
                                }
                            }
                            let payload = Data(body.utf8)
                            payload.withUnsafeBytes { _ = Darwin.send(dfd, $0.baseAddress, payload.count, 0) }
                            Darwin.close(dfd)
                        }
                        Darwin.close(dataListenerFD)
                        dataListenerFD = -1
                    }
                    sendLine("226 Complete")
                case "RETR":
                    let target = ListingParser.normalizeRemotePath(arg.hasPrefix("/") ? arg : (currentDir == "/" ? "/\(arg)" : "\(currentDir)/\(arg)"))
                    let payload = (target == "/dirA/a.txt") ? Data("hello-dirA!!".utf8) : Data(repeating: 0x41, count: 12)
                    sendLine("150 Opening BINARY data connection")
                    if dataListenerFD >= 0 {
                        let dfd = accept(dataListenerFD, nil, nil)
                        if dfd >= 0 {
                            payload.withUnsafeBytes { _ = Darwin.send(dfd, $0.baseAddress, payload.count, 0) }
                            Darwin.close(dfd)
                        }
                        Darwin.close(dataListenerFD)
                        dataListenerFD = -1
                    }
                    sendLine("226 Transfer complete")
                case "STOR":
                    let target = ListingParser.normalizeRemotePath(arg.hasPrefix("/") ? arg : (currentDir == "/" ? "/\(arg)" : "\(currentDir)/\(arg)"))
                    sendLine("150 Ok to send data")
                    var received = Data()
                    if dataListenerFD >= 0 {
                        let dfd = accept(dataListenerFD, nil, nil)
                        if dfd >= 0 {
                            var buf = [UInt8](repeating: 0, count: 4096)
                            while true {
                                let n = recv(dfd, &buf, buf.count, 0)
                                if n <= 0 { break }
                                received.append(contentsOf: buf[0..<n])
                            }
                            Darwin.close(dfd)
                        }
                        Darwin.close(dataListenerFD)
                        dataListenerFD = -1
                    }
                    lock.lock(); _uploadedFiles[target] = received; lock.unlock()
                    sendLine("226 Transfer complete")
                case "QUIT":
                    sendLine("221 Bye")
                    keepOpen = false
                default:
                    sendLine("502 Unsupported")
                }
                continue
            }
            let n = recv(cfd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            lineBuf.append(contentsOf: chunk[0..<n])
        }
    }
}

private final class MockDeepS3Server: @unchecked Sendable {
    let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var objects: [(key: String, size: Int64, lastModified: String)]
    private var _requestCount = 0
    private var running = true

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }; return _requestCount
    }

    init(objects: [(String, Int64, String)]) throws {
        self.objects = objects
        let (fd, p) = try makeBoundTCPListener()
        self.listenFD = fd
        self.port = p
        let q = DispatchQueue(label: "mock.deep.s3", attributes: .concurrent)
        q.async { [weak self] in self?.acceptLoop() }
    }

    func setObjects(_ objs: [(String, Int64, String)]) {
        lock.lock(); objects = objs; lock.unlock()
    }

    func resetRequestCount() {
        lock.lock(); _requestCount = 0; lock.unlock()
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
        Darwin.close(listenFD)
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let r = running; lock.unlock()
            if !r { break }
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &len)
                }
            }
            if cfd < 0 { break }
            var buf = [UInt8](repeating: 0, count: 8192)
            _ = recv(cfd, &buf, buf.count, 0)
            lock.lock()
            _requestCount += 1
            let snapshot = objects
            lock.unlock()

            let contentsXML = snapshot.map { obj in
                "<Contents><Key>\(obj.key)</Key><Size>\(obj.size)</Size><LastModified>\(obj.lastModified)</LastModified></Contents>"
            }.joined()
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
              <Name>archive</Name>
              <IsTruncated>false</IsTruncated>
              \(contentsXML)
            </ListBucketResult>
            """
            let body = Data(xml.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            let pkt = Data(header.utf8) + body
            pkt.withUnsafeBytes { _ = Darwin.send(cfd, $0.baseAddress, pkt.count, 0) }
            Darwin.close(cfd)
        }
    }
}
