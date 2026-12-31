import Foundation
import Testing
@testable import YuanFTPCore

struct SnapshotAndFilterTests {
    @Test func directorySnapshotDiffAndAntiFlickerSessionRetention() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_snap_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let store = DirectorySnapshotStore(storageURL: tempFile)
        let serverKey = "ftp://ops@fileserver.example.com:21"
        let path = "/项目归档"

        let t0 = Date(timeIntervalSince1970: 1_766_000_000)
        let initialItems = [
            RemoteItem(name: "第1章.pptx", path: "/项目归档/第1章.pptx", isDirectory: false, size: 1000, modifiedAt: t0),
            RemoteItem(name: "第2章.pptx", path: "/项目归档/第2章.pptx", isDirectory: false, size: 2000, modifiedAt: t0),
            RemoteItem(name: "旧通知.txt", path: "/项目归档/旧通知.txt", isDirectory: false, size: 50, modifiedAt: t0)
        ]

        // 1. First visit sets baseline
        let firstDiff = store.recordAndDiff(serverKey: serverKey, path: path, items: initialItems, now: t0)
        #expect(firstDiff.isFirstVisit)
        #expect(!firstDiff.hasChanges)

        // 2. Simulate new connection session next day
        store.resetSession()
        let t1 = t0.addingTimeInterval(86400)
        let nextDayItems = [
            RemoteItem(name: "第1章.pptx", path: "/项目归档/第1章.pptx", isDirectory: false, size: 1000, modifiedAt: t0),
            RemoteItem(name: "第2章.pptx", path: "/项目归档/第2章.pptx", isDirectory: false, size: 2500, modifiedAt: t1),
            RemoteItem(name: "第3章.pptx", path: "/项目归档/第3章.pptx", isDirectory: false, size: 3000, modifiedAt: t1)
        ]

        let diff1 = store.recordAndDiff(serverKey: serverKey, path: path, items: nextDayItems, now: t1)
        #expect(!diff1.isFirstVisit)
        #expect(diff1.hasChanges)
        #expect(diff1.addedItems.map(\.name) == ["第3章.pptx"])
        #expect(diff1.modifiedItems.map(\.name) == ["第2章.pptx"])
        #expect(diff1.removedEntries.map(\.name) == ["旧通知.txt"])

        // 3. Refreshing within SAME session keeps badges (anti-flicker)
        let diffRefresh = store.recordAndDiff(serverKey: serverKey, path: path, items: nextDayItems, now: t1.addingTimeInterval(10))
        #expect(diffRefresh.hasChanges)
        #expect(diffRefresh.addedItems.count == 1)
        #expect(diffRefresh.modifiedItems.count == 1)

        // 4. Acknowledge clears badges immediately
        let ackDiff = store.acknowledge(serverKey: serverKey, path: path, currentItems: nextDayItems)
        #expect(!ackDiff.hasChanges)

        // 5. Reopening from disk in fresh store sees persisted latest snapshot
        let reloaded = DirectorySnapshotStore(storageURL: tempFile)
        let nextSession = reloaded.recordAndDiff(serverKey: serverKey, path: path, items: nextDayItems, now: t1.addingTimeInterval(3600))
        #expect(!nextSession.hasChanges)
    }

    @Test func uploadJunkFilterToggle() {
        #expect(UploadFilter.shouldSkip(fileName: ".DS_Store", filterEnabled: true))
        #expect(UploadFilter.shouldSkip(fileName: "._运维报告.docx", filterEnabled: true))
        #expect(UploadFilter.shouldSkip(fileName: "__MACOSX", filterEnabled: true))
        #expect(UploadFilter.shouldSkip(fileName: ".Spotlight-V100", filterEnabled: true))
        #expect(!UploadFilter.shouldSkip(fileName: "部门_姓名_运维报告.docx", filterEnabled: true))

        #expect(!UploadFilter.shouldSkip(fileName: ".DS_Store", filterEnabled: false))
        #expect(!UploadFilter.shouldSkip(fileName: "._运维报告.docx", filterEnabled: false))
        #expect(!UploadFilter.shouldSkip(fileName: "__MACOSX", filterEnabled: false))
    }

    @Test func credentialVaultRoundTrip() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_vault_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = CredentialVault(directoryURL: dir)
        vault.setSecret("s3cr3t!", for: "acct-1")
        #expect(vault.getSecret(for: "acct-1") == "s3cr3t!")
        vault.removeSecret(for: "acct-1")
        #expect(vault.getSecret(for: "acct-1") == nil)
    }

    @Test func multiPaneSettingsPersistenceAndRecentMRU() {
        let suiteName = "com.yuanftp.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = AppSettings(defaults: defaults)
        #expect(s1.autoScanSubfoldersOnConnect) // Enabled by default
        s1.autoScanSubfoldersOnConnect = false
        s1.savedLocalPanePaths = ["/tmp", "/Applications", "/Users", "/Library", "/System"]
        #expect(s1.savedLocalPanePaths.count == 4) // Clamped to max 4 panes
        s1.multiPaneDownloadTarget = 2
        s1.localPaneLayoutMode = "stack"
        s1.recordRecentLocalDirectory("/tmp")
        s1.recordRecentLocalDirectory("/Applications")
        s1.recordRecentLocalDirectory("/tmp") // Deduped and moved to front
        #expect(s1.recentLocalDirectories == ["/tmp", "/Applications"])

        // Simulate app restart with fresh AppSettings reading same UserDefaults
        let s2 = AppSettings(defaults: defaults)
        #expect(!s2.autoScanSubfoldersOnConnect)
        #expect(s2.savedLocalPanePaths == ["/tmp", "/Applications", "/Users", "/Library"])
        #expect(s2.multiPaneDownloadTarget == 2)
        #expect(s2.localPaneLayoutMode == "stack")
        #expect(s2.recentLocalDirectories == ["/tmp", "/Applications"])
    }

    @Test func resolveLocalPathInput() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_path_\(UUID().uuidString)", isDirectory: true)
        let sub = base.appendingPathComponent("sub", isDirectory: true)
        let file = sub.appendingPathComponent("demo.txt")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: file)
        defer { try? fm.removeItem(at: base) }

        let dirMatch = AppSettings.resolvePathInput(sub.path, relativeTo: base)
        #expect(dirMatch?.directoryURL.path == sub.standardizedFileURL.path)
        #expect(dirMatch?.selectFileURL == nil)

        let relMatch = AppSettings.resolvePathInput("sub", relativeTo: base)
        #expect(relMatch?.directoryURL.path == sub.standardizedFileURL.path)

        let fileMatch = AppSettings.resolvePathInput(file.path, relativeTo: base)
        #expect(fileMatch?.directoryURL.path == sub.standardizedFileURL.path)
        #expect(fileMatch?.selectFileURL?.path == file.standardizedFileURL.path)

        let tildeMatch = AppSettings.resolvePathInput("~", relativeTo: base)
        #expect(tildeMatch?.directoryURL.path == URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path)

        let missing = AppSettings.resolvePathInput("/definitely/nonexistent/yuanftp/path", relativeTo: base)
        #expect(missing == nil)
    }

    @Test func safeLocalDestinationBlocksTraversal() {
        let base = URL(fileURLWithPath: "/tmp/yuanftp_safe_base", isDirectory: true)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: "../etc/passwd") == nil)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: "..") == nil)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: ".") == nil)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: "/etc/passwd") == nil)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: "a\\b.txt") == nil)
        #expect(ListingParser.safeLocalDestination(baseDir: base, relativeName: "dir/file.txt") == nil)

        let normal = ListingParser.safeLocalDestination(baseDir: base, relativeName: "项目 报告.docx")
        #expect(normal?.path == "/tmp/yuanftp_safe_base/项目 报告.docx")
    }

    @Test func adjustedDownloadTargetTracksPaneRemoval() {
        // Removing pane before pinned target shifts target down
        #expect(AppSettings.adjustedDownloadTarget(currentTarget: 2, removedPaneIndex: 0, remainingPaneCount: 3) == 1)
        // Removing pinned target resets to ask (-1)
        #expect(AppSettings.adjustedDownloadTarget(currentTarget: 1, removedPaneIndex: 1, remainingPaneCount: 2) == -1)
        // Removing pane after pinned target keeps target
        #expect(AppSettings.adjustedDownloadTarget(currentTarget: 0, removedPaneIndex: 2, remainingPaneCount: 2) == 0)
        // Dropping to 1 remaining pane always resets to -1
        #expect(AppSettings.adjustedDownloadTarget(currentTarget: 0, removedPaneIndex: 1, remainingPaneCount: 1) == -1)
        // Already ask (-1) stays -1
        #expect(AppSettings.adjustedDownloadTarget(currentTarget: -1, removedPaneIndex: 0, remainingPaneCount: 2) == -1)
    }

    @Test func isLikelyTextDataGuardsBinaryFiles() {
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        #expect(!AppSettings.isLikelyTextData(pngHeader, fileExtension: "png"))
        #expect(!AppSettings.isLikelyTextData(pngHeader, fileExtension: "txt"))

        let pdfHeader = Data("%PDF-1.7\n\u{00}\u{01}\u{02}".utf8)
        #expect(!AppSettings.isLikelyTextData(pdfHeader, fileExtension: "pdf"))

        let utf8Text = Data("Hello, 你好世界!\nLine 2\tindented".utf8)
        #expect(AppSettings.isLikelyTextData(utf8Text, fileExtension: "txt"))
        #expect(AppSettings.isLikelyTextData(utf8Text, fileExtension: "unknownext"))
    }

    @Test func cachedLocalDateFormatterIsConsistent() {
        let date = Date(timeIntervalSince1970: 1_766_000_000)
        let first = TimeCalibrator.formatLocal(date)
        let second = TimeCalibrator.formatLocal(date)
        #expect(first == second)
        #expect(first.count == 16)
        #expect(TimeCalibrator.formatLocal(nil) == "--")
    }

    @Test func remoteItemSortingSupportsDefaultNameSizeAndModified() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_000)
        let t3 = Date(timeIntervalSince1970: 1_700_020_000)
        let items = [
            RemoteItem(name: "b.txt", path: "/b.txt", isDirectory: false, size: 500, modifiedAt: t1),
            RemoteItem(name: "zdir", path: "/zdir", isDirectory: true, size: 0, modifiedAt: t2),
            RemoteItem(name: "a.txt", path: "/a.txt", isDirectory: false, size: 100, modifiedAt: t3)
        ]

        let defaultSorted = RemoteItem.sortRemoteItems(items, field: .defaultOrder, ascending: true)
        #expect(defaultSorted.map(\.name) == ["zdir", "a.txt", "b.txt"])

        let nameAsc = RemoteItem.sortRemoteItems(items, field: .name, ascending: true)
        #expect(nameAsc.map(\.name) == ["a.txt", "b.txt", "zdir"])
        let nameDesc = RemoteItem.sortRemoteItems(items, field: .name, ascending: false)
        #expect(nameDesc.map(\.name) == ["zdir", "b.txt", "a.txt"])

        let sizeAsc = RemoteItem.sortRemoteItems(items, field: .size, ascending: true)
        #expect(sizeAsc.map(\.name) == ["zdir", "a.txt", "b.txt"])
        let sizeDesc = RemoteItem.sortRemoteItems(items, field: .size, ascending: false)
        #expect(sizeDesc.map(\.name) == ["b.txt", "a.txt", "zdir"])

        let modAsc = RemoteItem.sortRemoteItems(items, field: .modified, ascending: true)
        #expect(modAsc.map(\.name) == ["b.txt", "zdir", "a.txt"])
        let modDesc = RemoteItem.sortRemoteItems(items, field: .modified, ascending: false)
        #expect(modDesc.map(\.name) == ["a.txt", "zdir", "b.txt"])
    }

    @Test func transferHistoryStorePersistsAndRecoversStaleTasks() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_hist_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TransferHistoryStore(directoryURL: dir)
        let running = TransferTask(
            direction: .download,
            fileName: "big.bin",
            localURL: dir.appendingPathComponent("big.bin"),
            remotePath: "/big.bin",
            totalBytes: 1000,
            transferredBytes: 400,
            bytesPerSecond: 12000,
            status: .running,
            endpointCount: 4
        )
        let done = TransferTask(
            direction: .upload,
            fileName: "ok.txt",
            localURL: dir.appendingPathComponent("ok.txt"),
            remotePath: "/ok.txt",
            totalBytes: 10,
            transferredBytes: 10,
            status: .completed
        )
        store.saveTransfers([running, done])
        store.saveLogs([LogEntry(direction: .sent, message: "PWD"), LogEntry(direction: .received, message: "257 \"/\"")])

        // Simulate restart with fresh store instance
        let reloaded = TransferHistoryStore(directoryURL: dir)
        let loadedTransfers = reloaded.loadTransfers()
        #expect(loadedTransfers.count == 2)
        #expect(loadedTransfers[0].status == .cancelled)
        #expect(loadedTransfers[0].bytesPerSecond == 0)
        #expect(loadedTransfers[0].endpointCount == 4)
        #expect(loadedTransfers[1].status == .completed)

        let loadedLogs = reloaded.loadLogs()
        #expect(loadedLogs.count == 2)
        #expect(loadedLogs[1].message == "257 \"/\"")

        reloaded.clearTransfers()
        reloaded.clearLogs()
        #expect(reloaded.loadTransfers().isEmpty)
        #expect(reloaded.loadLogs().isEmpty)

        // Verify default mode is Standard Single-Connection
        let suiteName = "com.yuanftp.multi.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let s = AppSettings(defaults: defaults)
        #expect(!s.multiEndpointEnabled)
        #expect(s.multiEndpointCount == 4)
    }

    @Test func multiEndpointSegmentMathCoversFullFileWithoutGaps() {
        #expect(MultiEndpointDownloader.computeSegments(totalSize: 100, endpointCount: 4, minBytesPerSegment: 256).isEmpty)

        let segs = MultiEndpointDownloader.computeSegments(totalSize: 1_000_003, endpointCount: 4, minBytesPerSegment: 100_000)
        #expect(segs.count == 4)
        var cursor: Int64 = 0
        for seg in segs {
            #expect(seg.start == cursor)
            #expect(seg.length > 0)
            cursor += seg.length
        }
        #expect(cursor == 1_000_003)

        // Caps effective endpoint count when file is small relative to minBytesPerSegment
        let capped = MultiEndpointDownloader.computeSegments(totalSize: 600_000, endpointCount: 8, minBytesPerSegment: 256_000)
        #expect(capped.count == 2)
        #expect(capped.map(\.length).reduce(0, +) == 600_000)
    }

    @Test func fuzzyMatcherSupportsSubstringMultiWordSubsequenceAndPinyin() {
        let exact = FuzzyMatcher.score(query: "report.doc", name: "report.doc", path: "/a/report.doc")
        let prefix = FuzzyMatcher.score(query: "report", name: "report_final.doc", path: "/a/report_final.doc")
        let substr = FuzzyMatcher.score(query: "report", name: "final_report.doc", path: "/a/final_report.doc")
        #expect(exact != nil && prefix != nil && substr != nil)
        #expect(exact! > prefix! && prefix! > substr!)

        // Multi-word AND matching across folder path and filename
        #expect(FuzzyMatcher.score(query: "网络 模板", name: "项目技术文档模板.doc", path: "/网络攻防与渗透测试/项目技术文档模板.doc") != nil)
        #expect(FuzzyMatcher.score(query: "网络 不存在", name: "项目技术文档模板.doc", path: "/网络攻防与渗透测试/项目技术文档模板.doc") == nil)

        // Subsequence fuzzy matching
        #expect(FuzzyMatcher.score(query: "网安报", name: "网络安全实验报告.docx", path: "/网络安全实验报告.docx") != nil)
        #expect(FuzzyMatcher.score(query: "np01", name: "(2026-Q4)-NP0001-01", path: "/(2026-Q4)-NP0001-01") != nil)

        // Offline Chinese Pinyin full & initials
        let ouluKeys = FuzzyMatcher.pinyinKeys(for: "欧露")
        #expect(ouluKeys.full == "oulu")
        #expect(ouluKeys.initials == "ol")
        #expect(FuzzyMatcher.score(query: "oulu", name: "欧露", path: "/欧露", pinyinFull: ouluKeys.full, pinyinInitials: ouluKeys.initials) != nil)
        #expect(FuzzyMatcher.score(query: "ol", name: "欧露", path: "/欧露", pinyinFull: ouluKeys.full, pinyinInitials: ouluKeys.initials) != nil)

        let netKeys = FuzzyMatcher.pinyinKeys(for: "网络攻防与渗透测试")
        #expect(FuzzyMatcher.score(query: "wangluo", name: "网络攻防与渗透测试", path: "/网络攻防与渗透测试", pinyinFull: netKeys.full, pinyinInitials: netKeys.initials) != nil)
        #expect(FuzzyMatcher.score(query: "wlgf", name: "网络攻防与渗透测试", path: "/网络攻防与渗透测试", pinyinFull: netKeys.full, pinyinInitials: netKeys.initials) != nil)
    }

    @Test func remoteSearchIndexStorePersistsAndFuzzySearchesAcrossFolders() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_idx_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gbkEnc = RemoteEncodingOption.gb18030.stringEncoding
        let serverKey = "ftp://127.0.0.1:21/test"
        let store = RemoteSearchIndexStore(directoryURL: dir)

        let ouluRaw = Data([0xC5, 0xB7, 0xC2, 0xB6])
        let ouluItem = RemoteItem(name: "欧露", rawNameBytes: ouluRaw, path: "/学院/欧露", isDirectory: true)
        let oldDoc = RemoteItem(name: "旧资料.txt", path: "/学院/欧露/旧资料.txt", isDirectory: false, size: 12)
        let reportRaw = "实验报告.docx".data(using: gbkEnc)!
        let reportDoc = RemoteItem(name: "实验报告.docx", rawNameBytes: reportRaw, path: "/学院/欧露/实验报告.docx", isDirectory: false, size: 4096)

        store.updateDirectory(serverKey: serverKey, dirPath: "/学院", items: [ouluItem])
        store.updateDirectory(serverKey: serverKey, dirPath: "/学院/欧露", items: [oldDoc, reportDoc])

        // Reload fresh instance from disk to verify persistence & rawNameBytes fidelity
        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        let st = reloaded.stats(for: serverKey)
        #expect(st.directoryCount == 2)
        #expect(st.itemCount == 3)

        let pinyinHits = reloaded.search(serverKey: serverKey, query: "oulu")
        #expect(pinyinHits.first?.name == "欧露")
        #expect(pinyinHits.first?.rawNameBytes == ouluRaw)

        let fuzzyHits = reloaded.search(serverKey: serverKey, query: "ol 实报")
        #expect(fuzzyHits.count == 1)
        #expect(fuzzyHits.first?.path == "/学院/欧露/实验报告.docx")
        #expect(fuzzyHits.first?.rawNameBytes == reportRaw)

        // Updating a directory removes deleted items while leaving sibling folders intact
        reloaded.updateDirectory(serverKey: serverKey, dirPath: "/学院/欧露", items: [reportDoc])
        #expect(reloaded.search(serverKey: serverKey, query: "旧资料").isEmpty)
        let ouluHits = reloaded.search(serverKey: serverKey, query: "欧露")
        #expect(ouluHits.first?.name == "欧露")
        #expect(ouluHits.contains { $0.path == "/学院/欧露/实验报告.docx" })
    }

    @Test func remoteSearchPrioritizesCurrentFolderBeforeOtherFolders() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_prio_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverKey = "ftp://127.0.0.1:21/prio"
        let store = RemoteSearchIndexStore(directoryURL: dir)
        let exactOutside = RemoteItem(name: "实验报告.docx", path: "/其他学院/实验报告.docx", isDirectory: false, size: 100)
        let nestedInside = RemoteItem(name: "2026_实验报告.docx", path: "/当前学院/子目录/2026_实验报告.docx", isDirectory: false, size: 200)

        store.updateDirectory(serverKey: serverKey, dirPath: "/其他学院", items: [exactOutside])
        store.updateDirectory(serverKey: serverKey, dirPath: "/当前学院/子目录", items: [nestedInside])

        let hits = store.search(serverKey: serverKey, query: "实验报告.docx", preferredScopePrefix: "/当前学院")
        #expect(hits.count == 2)
        #expect(hits.first?.path == "/当前学院/子目录/2026_实验报告.docx")
        #expect(hits.last?.path == "/其他学院/实验报告.docx")
    }

    @Test func remoteSearchIndexStorePersistsResumableCheckpointAcrossRestarts() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_cp_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverKey = "ftp://127.0.0.1:21/resume"
        let store = RemoteSearchIndexStore(directoryURL: dir)
        store.updateDirectory(serverKey: serverKey, dirPath: "/A", items: [
            RemoteItem(name: "sub1", path: "/A/sub1", isDirectory: true)
        ])
        let cp = RemoteIndexCheckpoint(
            priorityRoot: "/A",
            phase: 1,
            phase1Queue: [
                RemoteIndexQueueItem(path: "/A/sub1", depth: 1),
                RemoteIndexQueueItem(path: "/A/sub2", depth: 1)
            ],
            phase2Queue: [],
            visitedDirs: ["/A"],
            phase2SeenDirs: [],
            phase1Done: 1,
            phase2Done: 0,
            isCompleted: false
        )
        store.saveCheckpoint(cp, for: serverKey)

        // Simulate app restart
        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        let pausedStats = reloaded.stats(for: serverKey)
        #expect(pausedStats.hasResumableCheckpoint)
        #expect(pausedStats.pendingDirectoryCount == 2)
        #expect(!pausedStats.isCompleted)

        let loadedCP = reloaded.loadCheckpoint(for: serverKey)
        #expect(loadedCP?.phase == 1)
        #expect(loadedCP?.visitedDirs == ["/A"])
        #expect(loadedCP?.phase1Queue.map(\.path) == ["/A/sub1", "/A/sub2"])

        // Mark completed and verify stats flip cleanly
        let doneCP = RemoteIndexCheckpoint(
            priorityRoot: "/A",
            phase: 2,
            phase1Queue: [],
            phase2Queue: [],
            visitedDirs: ["/A", "/A/sub1", "/A/sub2"],
            phase2SeenDirs: ["/"],
            phase1Done: 3,
            phase2Done: 0,
            isCompleted: true
        )
        reloaded.saveCheckpoint(doneCP, for: serverKey)

        let reloadedDone = RemoteSearchIndexStore(directoryURL: dir)
        let doneStats = reloadedDone.stats(for: serverKey)
        #expect(doneStats.isCompleted)
        #expect(!doneStats.hasResumableCheckpoint)
        #expect(doneStats.pendingDirectoryCount == 0)
    }

    @Test func autoIndexAndRemotePaneLayoutSettingsPersist() {
        let suiteName = "com.yuanftp.autoidx.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s = AppSettings(defaults: defaults)
        #expect(!s.autoBuildSearchIndexOnConnect)
        #expect(s.remotePaneLayoutMode == "grid")

        s.autoBuildSearchIndexOnConnect = true
        s.remotePaneLayoutMode = "stack"

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.autoBuildSearchIndexOnConnect)
        #expect(reloaded.remotePaneLayoutMode == "stack")
    }

    @Test func remoteFolderSizeCalculationAndSubtreePruningPersistsAcrossRestarts() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_rsize_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverKey = "ftp://127.0.0.1:21/sizes"
        let store = RemoteSearchIndexStore(directoryURL: dir)

        store.updateDirectory(serverKey: serverKey, dirPath: "/", items: [
            RemoteItem(name: "docs", path: "/docs", isDirectory: true),
            RemoteItem(name: "emptyDir", path: "/emptyDir", isDirectory: true),
            RemoteItem(name: "uncrawled", path: "/uncrawled", isDirectory: true)
        ])
        store.updateDirectory(serverKey: serverKey, dirPath: "/docs", items: [
            RemoteItem(name: "sub", path: "/docs/sub", isDirectory: true),
            RemoteItem(name: "a.pdf", path: "/docs/a.pdf", isDirectory: false, size: 1000)
        ])
        store.updateDirectory(serverKey: serverKey, dirPath: "/docs/sub", items: [
            RemoteItem(name: "b.bin", path: "/docs/sub/b.bin", isDirectory: false, size: 2500)
        ])
        store.updateDirectory(serverKey: serverKey, dirPath: "/emptyDir", items: [])

        // Uncrawled folder has no known size yet ("--")
        #expect(store.folderSize(serverKey: serverKey, path: "/uncrawled") == nil)
        // Genuinely empty crawled folder reports 0
        #expect(store.folderSize(serverKey: serverKey, path: "/emptyDir") == 0)
        // Recursive sums roll up through parent directories
        #expect(store.folderSize(serverKey: serverKey, path: "/docs/sub") == 2500)
        #expect(store.folderSize(serverKey: serverKey, path: "/docs") == 3500)
        #expect(store.folderSize(serverKey: serverKey, path: "/") == 3500)

        // Reload from disk and verify cached folder sizes survive restart
        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs") == 3500)
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs/sub") == 2500)
        let searchHits = reloaded.searchItems(serverKey: serverKey, query: "docs")
        let docsHit = searchHits.first { $0.path == "/docs" }
        #expect(docsHit?.calculatedSize == 3500)

        // Updating "/" without "docs" prunes the orphan subtree and recalculates "/"
        reloaded.updateDirectory(serverKey: serverKey, dirPath: "/", items: [
            RemoteItem(name: "emptyDir", path: "/emptyDir", isDirectory: true)
        ])
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs") == nil)
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs/sub") == nil)
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/") == 0)
    }

    @Test func localFolderSizeStoreCalculatesAndCachesNestedDirectoryBytes() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yuanftp_lsize_\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("nested", isDirectory: true)
        let cacheURL = root.appendingPathComponent("cache.json")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 1200).write(to: root.appendingPathComponent("f1.bin"))
        try Data(repeating: 0x22, count: 800).write(to: sub.appendingPathComponent("f2.bin"))
        defer { try? fm.removeItem(at: root) }

        let total = LocalFolderSizeStore.calculateDirectorySize(at: root)
        #expect(total == 2000)

        let store = LocalFolderSizeStore(storageURL: cacheURL)
        let mtime = (try? fm.attributesOfItem(atPath: root.path)[.modificationDate]) as? Date
        store.store(size: 2000, forPath: root.path, dirMtime: mtime)

        let reloaded = LocalFolderSizeStore(storageURL: cacheURL)
        let hit = reloaded.lookup(path: root.path, currentMtime: mtime)
        #expect(hit?.size == 2000)
        #expect(hit?.isFresh == true)

        let stale = reloaded.lookup(path: root.path, currentMtime: mtime?.addingTimeInterval(3600))
        #expect(stale?.size == 2000)
        #expect(stale?.isFresh == false)
    }

    @Test func fuzzyMatcherPinyinCacheAndByteFormatterConsistency() {
        let k1 = FuzzyMatcher.pinyinKeys(for: "资料归档")
        let k2 = FuzzyMatcher.pinyinKeys(for: "资料归档")
        #expect(k1.full == k2.full && k1.initials == k2.initials)
        #expect(k1.full == "ziliaoguidang")
        #expect(k1.initials == "zlgd")

        var dir = RemoteItem(name: "folder", path: "/folder", isDirectory: true)
        #expect(dir.formattedSize == "--")
        dir.isCalculatingSize = true
        #expect(dir.formattedSize == "...")
        dir.calculatedSize = 2048
        #expect(dir.formattedSize == ByteSizeFormatter.format(2048))
        #expect(dir.sortableSize == 2048)

        let big = RemoteItem(name: "a.bin", path: "/a.bin", isDirectory: false, size: 1024)
        let sorted = RemoteItem.sortRemoteItems([big, dir], field: .size, ascending: false)
        #expect(sorted.map(\.name) == ["folder", "a.bin"])
    }

    @Test func remoteCheckpointV1AutoUpgradesSoTruncatedIndexResumes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_v1cp_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let serverKey = "ftp://user@legacy.example.com:21"
        store.updateDirectory(serverKey: serverKey, dirPath: "/", items: [
            RemoteItem(name: "docs", path: "/docs", isDirectory: true)
        ])
        store.updateDirectory(serverKey: serverKey, dirPath: "/docs", items: [
            RemoteItem(name: "note.txt", path: "/docs/note.txt", isDirectory: false, size: 512)
        ])
        // Simulate legacy v1 checkpoint (schemaVersion == nil) falsely marked completed.
        let v1CP = RemoteIndexCheckpoint(
            schemaVersion: nil,
            priorityRoot: "/docs",
            phase: 2,
            phase1Queue: [],
            phase2Queue: [],
            visitedDirs: ["/", "/docs"],
            phase2SeenDirs: ["/"],
            phase1Done: 1,
            phase2Done: 1,
            isCompleted: true
        )
        store.saveCheckpoint(v1CP, for: serverKey, persist: true)

        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        let stats = reloaded.stats(for: serverKey)
        #expect(!stats.isCompleted)
        #expect(stats.hasResumableCheckpoint)
        #expect(reloaded.loadCheckpoint(for: serverKey)?.isCompleted == false)
        // Existing cached entries & folder sizes are preserved during upgrade.
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs") == 512)

        // Saving a v2 completed checkpoint under schema v3 also auto-upgrades to resumable.
        var v2CP = v1CP
        v2CP.schemaVersion = 2
        v2CP.isCompleted = true
        reloaded.saveCheckpoint(v2CP, for: serverKey, persist: true)
        #expect(!reloaded.stats(for: serverKey).isCompleted)
        #expect(reloaded.stats(for: serverKey).hasResumableCheckpoint)

        // Saving a current-version (v3) completed checkpoint stays marked completed.
        var v3CP = v1CP
        v3CP.schemaVersion = RemoteSearchIndexStore.currentCheckpointVersion
        v3CP.isCompleted = true
        reloaded.saveCheckpoint(v3CP, for: serverKey, persist: true)
        #expect(reloaded.stats(for: serverKey).isCompleted)
    }

    @Test func localSearchIndexStoreFindsFilesAcrossMultipleRootsWithPriorityAndPinyin() throws {
        let fm = FileManager.default
        let rootA = fm.temporaryDirectory.appendingPathComponent("yuanftp_ls_a_\(UUID().uuidString)", isDirectory: true)
        let rootB = fm.temporaryDirectory.appendingPathComponent("yuanftp_ls_b_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: rootA)
            try? fm.removeItem(at: rootB)
        }
        try fm.createDirectory(at: rootA, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootB, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: rootA.appendingPathComponent("实验报告_alpha.txt"))
        try Data("b".utf8).write(to: rootB.appendingPathComponent("实验报告_beta.txt"))
        try Data("z".utf8).write(to: rootB.appendingPathComponent("alpha_exact.txt"))

        let store = LocalSearchIndexStore()
        store.buildWholeMacIndex(
            priorityRoot: rootA.path,
            showHidden: false,
            customRoots: [rootB.path],
            isCancelled: { false },
            onProgress: { _ in }
        )
        #expect(store.isCompleted)
        #expect(store.entryCount >= 5)

        // Pinyin initials search finds files across BOTH roots and ranks priority root first.
        let hits = store.search(query: "sybg", preferredRoot: rootA.path, showHidden: false, includeSpotlight: false)
        #expect(hits.count == 2)
        #expect(hits[0].inPreferredRoot == true)
        #expect(hits[0].name == "实验报告_alpha.txt")
        #expect(hits[1].inPreferredRoot == false)
        #expect(hits[1].name == "实验报告_beta.txt")
    }

    @Test func localSearchIndexExceeds60kAndSupportsPauseResumeAndSymlinkRoot() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_60k_\(UUID().uuidString)", isDirectory: true)
        let realTarget = base.appendingPathComponent("real_target", isDirectory: true)
        let symlinkRoot = base.appendingPathComponent("sym_root", isDirectory: true)
        let secondRoot = base.appendingPathComponent("second_root", isDirectory: true)
        defer { try? fm.removeItem(at: base) }

        try fm.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try fm.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        try Data("sym".utf8).write(to: realTarget.appendingPathComponent("symlinked_doc.txt"))
        try Data("sec".utf8).write(to: secondRoot.appendingPathComponent("after_resume.txt"))
        try fm.createSymbolicLink(atPath: symlinkRoot.path, withDestinationPath: realTarget.path)

        let store = LocalSearchIndexStore()
        // 1. Verify interned store exceeds the old 60,000 cap cleanly.
        let names = (0..<65_000).map { "item_\($0).dat" }
        store.ingestSyntheticEntries(parentPath: "/synthetic/bulk", names: names)
        #expect(store.entryCount == 65_000)

        let bulkHit = store.search(query: "item_64999.dat", preferredRoot: nil, showHidden: false, includeSpotlight: false)
        #expect(bulkHit.first?.name == "item_64999.dat")

        // 2. Verify FTS_COMFOLLOW traverses symlinked root and pause/resume completes cleanly without duplicates.
        let flag = CancelFlag()
        store.buildWholeMacIndex(
            priorityRoot: symlinkRoot.path,
            showHidden: false,
            customRoots: [secondRoot.path],
            resume: true,
            isCancelled: { flag.isCancelled },
            onProgress: { prog in
                if prog.phase == 1 && prog.progress >= 0.25 {
                    flag.cancel()
                }
            }
        )
        #expect(!store.isCompleted)

        // Resume to completion.
        store.buildWholeMacIndex(
            priorityRoot: symlinkRoot.path,
            showHidden: false,
            customRoots: [secondRoot.path],
            resume: true,
            isCancelled: { false },
            onProgress: { _ in }
        )
        #expect(store.isCompleted)

        let symHits = store.search(query: "symlinked_doc.txt", preferredRoot: symlinkRoot.path, showHidden: false, includeSpotlight: false)
        #expect(symHits.count == 1)
        #expect(symHits[0].inPreferredRoot == true)

        let resumedHits = store.search(query: "after_resume.txt", preferredRoot: symlinkRoot.path, showHidden: false, includeSpotlight: false)
        #expect(resumedHits.count == 1)

        // 3. Verify remote protocol diagnostics default to collapsed and persist preference.
        let suiteName = "com.yuanftp.diag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let s1 = AppSettings(defaults: defaults)
        #expect(s1.showRemoteDiagnosticsDetail == false)
        s1.showRemoteDiagnosticsDetail = true
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.showRemoteDiagnosticsDetail == true)
    }

    @Test func subfolderScanDepthDefaultsTo4AndClampsBetween1And10() {
        let suiteName = "com.yuanftp.depth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = AppSettings(defaults: defaults)
        #expect(s1.subfolderScanDepth == 4)

        s1.subfolderScanDepth = 99
        #expect(s1.subfolderScanDepth == 10)
        s1.subfolderScanDepth = 0
        #expect(s1.subfolderScanDepth == 1)
        s1.subfolderScanDepth = 8
        #expect(s1.subfolderScanDepth == 8)

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.subfolderScanDepth == 8)
    }

    @Test func localSearchIndexUpsertPathAndDirPinyinMatching() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_dirpy_\(UUID().uuidString)", isDirectory: true)
        let chineseDir = base.appendingPathComponent("网络安全", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: chineseDir, withIntermediateDirectories: true)

        let file = chineseDir.appendingPathComponent("report1.txt")
        try Data("ok".utf8).write(to: file)

        let store = LocalSearchIndexStore()
        store.upsertPath(file.path, isDirectory: false)
        // Inserting same path again must not duplicate.
        store.upsertPath(file.path, isDirectory: false)
        #expect(store.entryCount == 1)

        let hits = store.search(query: "wlaq report1", preferredRoot: base.path, showHidden: false, includeSpotlight: false)
        #expect(hits.count == 1)
        #expect(hits[0].name == "report1.txt")
        #expect(hits[0].inPreferredRoot == true)
    }

    @Test func remoteSearchIndexCompactPinyinCodableRoundTrip() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_compactpy_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let key = "ftp://demo@compact.example.com:21"
        store.updateDirectory(serverKey: key, dirPath: "/", items: [
            RemoteItem(name: "readme.txt", path: "/readme.txt", isDirectory: false, size: 100),
            RemoteItem(name: "安全手册.pdf", path: "/安全手册.pdf", isDirectory: false, size: 2048)
        ], persist: true)

        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        let asciiHits = reloaded.search(serverKey: key, query: "readme")
        #expect(asciiHits.count == 1 && asciiHits[0].pinyinFull.isEmpty)
        let cnHits = reloaded.search(serverKey: key, query: "aqsc")
        #expect(cnHits.count == 1 && cnHits[0].name == "安全手册.pdf")
    }

    @Test func localFolderSizeStoreFlushAsyncPersistsDirtyEntries() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_lfsize_async_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("sizes.json")
        let store = LocalFolderSizeStore(storageURL: fileURL)
        let now = Date()
        store.store(size: 98765, forPath: "/tmp/async-dir-test", dirMtime: now, persist: false)
        store.flushAsync()
        // Drain async writer deterministically.
        store.flush()

        let reloaded = LocalFolderSizeStore(storageURL: fileURL)
        let hit = reloaded.lookup(path: "/tmp/async-dir-test", currentMtime: now)
        #expect(hit?.size == 98765)
        #expect(hit?.isFresh == true)
    }

    @Test func localSearchIndexBinaryPersistenceAndLiveFilesystemChanges() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_binidx_\(UUID().uuidString)", isDirectory: true)
        let indexFile = base.appendingPathComponent("local_index_v2.bin")
        let docsDir = base.appendingPathComponent("资料目录", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let f1 = docsDir.appendingPathComponent("project_alpha.txt")
        let f2 = docsDir.appendingPathComponent("方案初稿.md")
        try Data("alpha".utf8).write(to: f1)
        try Data("draft".utf8).write(to: f2)

        let store = LocalSearchIndexStore(storageURL: indexFile)
        store.buildWholeMacIndex(
            priorityRoot: docsDir.path,
            showHidden: false,
            customRoots: [],
            resume: false,
            isCancelled: { false },
            onProgress: { _ in }
        )
        #expect(store.isCompleted)
        store.saveToDiskNow()
        #expect(fm.fileExists(atPath: indexFile.path))

        // Reload from compact binary file and verify search parity.
        let reloaded = LocalSearchIndexStore(storageURL: indexFile)
        #expect(reloaded.loadFromDiskIfNeeded())
        #expect(reloaded.isCompleted)
        #expect(reloaded.entryCount == store.entryCount)
        let pyHits = reloaded.search(query: "facg", preferredRoot: docsDir.path, showHidden: false, includeSpotlight: false)
        #expect(pyHits.contains { $0.name == "方案初稿.md" && $0.inPreferredRoot })

        // Real-time incremental add via applyFilesystemChanges.
        let f3 = docsDir.appendingPathComponent("live_added.log")
        try Data("live".utf8).write(to: f3)
        let added = reloaded.applyFilesystemChanges(paths: [f3.path], showHidden: false)
        #expect(added)
        let addHits = reloaded.search(query: "live_added.log", preferredRoot: docsDir.path, showHidden: false, includeSpotlight: false)
        #expect(addHits.count == 1)

        // Real-time incremental delete removes entry immediately.
        try fm.removeItem(at: f3)
        let removed = reloaded.applyFilesystemChanges(paths: [f3.path], showHidden: false)
        #expect(removed)
        let afterDelete = reloaded.search(query: "live_added.log", preferredRoot: docsDir.path, showHidden: false, includeSpotlight: false)
        #expect(afterDelete.isEmpty)
    }

    @Test func remoteSearchIndexUpsertAndRenameEntryRewritesSubtree() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_rrename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RemoteSearchIndexStore(directoryURL: dir)
        let key = "ftp://ops@rename.example.com:21"
        let folder = RemoteItem(name: "old_dir", path: "/old_dir", isDirectory: true)
        store.updateDirectory(serverKey: key, dirPath: "/", items: [folder], persist: false)
        store.upsertItem(serverKey: key, item: RemoteItem(name: "spec.pdf", path: "/old_dir/spec.pdf", isDirectory: false, size: 4096), persist: false)
        #expect(store.folderSize(serverKey: key, path: "/old_dir") == 4096)

        store.renameEntry(serverKey: key, oldItem: folder, newPath: "/new_dir", newName: "new_dir", persist: true)
        #expect(store.folderSize(serverKey: key, path: "/old_dir") == nil)
        #expect(store.folderSize(serverKey: key, path: "/new_dir") == 4096)
        let hits = store.search(serverKey: key, query: "spec.pdf")
        #expect(hits.count == 1 && hits[0].path == "/new_dir/spec.pdf")
    }

    @Test func localSearchIndexYFL3NoOverlapDuplicationAndReconcileDirectory() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_yfl3_\(UUID().uuidString)", isDirectory: true)
        let idxURL = base.appendingPathComponent("local_index_v3.bin")
        let sub = base.appendingPathComponent("docs", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let aFile = sub.appendingPathComponent("alpha_REPORT.txt")
        let bFile = sub.appendingPathComponent("中文方案.md")
        try Data("a".utf8).write(to: aFile)
        try Data("b".utf8).write(to: bFile)

        // Passing overlapping priorityRoot and customRoots must NOT duplicate entries.
        let store = LocalSearchIndexStore(storageURL: idxURL)
        store.buildWholeMacIndex(
            priorityRoot: sub.path,
            showHidden: false,
            customRoots: [base.path],
            resume: false,
            isCancelled: { false },
            onProgress: { _ in }
        )
        #expect(store.isCompleted)
        store.saveToDiskNow()

        let reloaded = LocalSearchIndexStore(storageURL: idxURL)
        #expect(reloaded.loadFromDiskIfNeeded())
        // Zero duplicates for alpha_REPORT.txt; ASCII case-insensitive UTF-8 match works cleanly.
        let alphaHits = reloaded.search(query: "alpha_report", preferredRoot: sub.path, showHidden: false, includeSpotlight: false)
        #expect(alphaHits.count == 1)
        #expect(alphaHits[0].name == "alpha_REPORT.txt")
        // Lazy Pinyin initials match still works after disk reload.
        let cnHits = reloaded.search(query: "zwfa", preferredRoot: sub.path, showHidden: false, includeSpotlight: false)
        #expect(cnHits.count == 1 && cnHits[0].name == "中文方案.md")

        // Real-time directory reconciliation detects created & deleted files immediately.
        let cFile = sub.appendingPathComponent("reconciled_live.bin")
        try Data("c".utf8).write(to: cFile)
        #expect(reloaded.reconcileDirectory(sub.path, showHidden: false))
        #expect(reloaded.search(query: "reconciled_live", preferredRoot: sub.path, showHidden: false, includeSpotlight: false).count == 1)

        try fm.removeItem(at: cFile)
        #expect(reloaded.reconcileDirectory(sub.path, showHidden: false))
        #expect(reloaded.search(query: "reconciled_live", preferredRoot: sub.path, showHidden: false, includeSpotlight: false).isEmpty)
    }

    @Test func folderSubscriptionStorePersistsAcrossReload() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_substore_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("subscriptions.json")
        let store = FolderSubscriptionStore(storageURL: fileURL)

        let added = store.subscribe(
            serverKey: "ftp://u@example.com:21",
            serverDisplayName: "Example FTP",
            path: "/docs/reports/",
            folderName: "reports"
        )
        #expect(added.path == "/docs/reports")
        #expect(store.isSubscribed(serverKey: "ftp://u@example.com:21", path: "/docs/reports"))

        store.updateCheckMetadata(
            serverKey: "ftp://u@example.com:21",
            path: "/docs/reports",
            checkedAt: Date(timeIntervalSince1970: 1_700_000_000),
            changeCount: 3,
            persist: true
        )
        store.flush()

        let reloaded = FolderSubscriptionStore(storageURL: fileURL)
        #expect(reloaded.isSubscribed(serverKey: "ftp://u@example.com:21", path: "/docs/reports/"))
        let list = reloaded.subscriptions(for: "ftp://u@example.com:21")
        #expect(list.count == 1)
        #expect(list[0].lastChangeCount == 3)

        let toggled = reloaded.toggleSubscription(
            serverKey: "ftp://u@example.com:21",
            serverDisplayName: "Example FTP",
            path: "/docs/reports"
        )
        #expect(toggled == false)
        #expect(!reloaded.isSubscribed(serverKey: "ftp://u@example.com:21", path: "/docs/reports"))
    }

    @Test func inspectSubscribedDiffPreservesUnreadAcrossRestartsAndNewSubfolders() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_subdiff_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("snapshots.json")
        let serverKey = "ftp://demo@127.0.0.1:21"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let store1 = DirectorySnapshotStore(storageURL: fileURL)
        #expect(!store1.hasBaseline(serverKey: serverKey, path: "/course"))

        let v1 = [
            RemoteItem(name: "readme.txt", path: "/course/readme.txt", isDirectory: false, size: 100, modifiedAt: baseDate)
        ]
        let firstDiff = store1.inspectSubscribedDiff(serverKey: serverKey, path: "/course", items: v1, now: baseDate)
        #expect(firstDiff.isFirstVisit)
        #expect(store1.hasBaseline(serverKey: serverKey, path: "/course"))

        // Simulate app restart #1: remote now has a modified file + a brand new subfolder with a file inside.
        let store2 = DirectorySnapshotStore(storageURL: fileURL)
        let v2 = [
            RemoteItem(name: "readme.txt", path: "/course/readme.txt", isDirectory: false, size: 250, modifiedAt: baseDate.addingTimeInterval(3600)),
            RemoteItem(name: "week2", path: "/course/week2", isDirectory: true, size: 0, modifiedAt: baseDate.addingTimeInterval(3600))
        ]
        let push1 = store2.inspectSubscribedDiff(serverKey: serverKey, path: "/course", items: v2, now: baseDate.addingTimeInterval(3600))
        #expect(push1.hasChanges)
        #expect(push1.addedItems.count == 1 && push1.addedItems[0].name == "week2")
        #expect(push1.modifiedItems.count == 1 && push1.modifiedItems[0].name == "readme.txt")

        let week2Files = [
            RemoteItem(name: "slides.pdf", path: "/course/week2/slides.pdf", isDirectory: false, size: 4096, modifiedAt: baseDate.addingTimeInterval(3600))
        ]
        let newSubDiff = store2.inspectSubscribedDiff(
            serverKey: serverKey,
            path: "/course/week2",
            items: week2Files,
            parentWasNewlyAdded: true,
            now: baseDate.addingTimeInterval(3600)
        )
        #expect(!newSubDiff.isFirstVisit)
        #expect(newSubDiff.addedItems.count == 1 && newSubDiff.addedItems[0].name == "slides.pdf")

        // Simulate app restart #2 WITHOUT acknowledging or entering `/course`: changes MUST still be pushed!
        let store3 = DirectorySnapshotStore(storageURL: fileURL)
        let push2 = store3.inspectSubscribedDiff(serverKey: serverKey, path: "/course", items: v2, now: baseDate.addingTimeInterval(7200))
        #expect(push2.hasChanges)
        #expect(push2.totalChangeCount == 2)

        // Once explicitly acknowledged, subsequent check reports no changes.
        _ = store3.acknowledge(serverKey: serverKey, path: "/course", currentItems: v2)
        let store4 = DirectorySnapshotStore(storageURL: fileURL)
        let afterAck = store4.inspectSubscribedDiff(serverKey: serverKey, path: "/course", items: v2, now: baseDate.addingTimeInterval(10_800))
        #expect(!afterAck.hasChanges)
    }

    @Test func remoteSearchIndexDeepFolderSizesAndPreparedSearch() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_deepsize_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = RemoteSearchIndexStore(directoryURL: tmpDir)
        let serverKey = "ftp://deep@127.0.0.1:21"
        store.updateDirectory(serverKey: serverKey, dirPath: "/", items: [
            RemoteItem(name: "a", path: "/a", isDirectory: true, size: 0),
            RemoteItem(name: "empty", path: "/empty", isDirectory: true, size: 0),
            RemoteItem(name: "unknown", path: "/unknown", isDirectory: true, size: 0)
        ], persist: false)
        store.updateDirectory(serverKey: serverKey, dirPath: "/a", items: [
            RemoteItem(name: "b", path: "/a/b", isDirectory: true, size: 0)
        ], persist: false)
        store.updateDirectory(serverKey: serverKey, dirPath: "/a/b", items: [
            RemoteItem(name: "c", path: "/a/b/c", isDirectory: true, size: 0)
        ], persist: false)
        store.updateDirectory(serverKey: serverKey, dirPath: "/a/b/c", items: [
            RemoteItem(name: "deep_report.bin", path: "/a/b/c/deep_report.bin", isDirectory: false, size: 1234)
        ], persist: false)
        store.updateDirectory(serverKey: serverKey, dirPath: "/empty", items: [], persist: false)
        // `/unknown` intentionally NOT crawled.

        let sizes = store.folderSizes(for: serverKey)
        #expect(sizes["/a/b/c"] == 1234)
        #expect(sizes["/a/b"] == 1234)
        #expect(sizes["/a"] == 1234)
        #expect(sizes["/"] == 1234)
        #expect(sizes["/empty"] == 0)
        #expect(sizes["/unknown"] == nil)

        let hits = store.searchItems(serverKey: serverKey, query: "drpt")
        #expect(hits.count == 1 && hits[0].name == "deep_report.bin")
    }

    @Test func remoteIndexConcurrencyModeMutuallyExclusivePersistenceAndClamping() {
        let suiteName = "com.yuanftp.tests.concurrency.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = AppSettings(defaults: defaults)
        #expect(s1.remoteIndexConcurrencyMode == .autoMaximize)
        #expect(s1.remoteIndexManualConcurrency == 4)
        #expect(s1.targetRemoteIndexWorkers == AppSettings.autoMaximizeWorkerCeiling)

        s1.remoteIndexConcurrencyMode = .manual
        s1.remoteIndexManualConcurrency = 0
        #expect(s1.remoteIndexManualConcurrency == 1)
        #expect(s1.targetRemoteIndexWorkers == 1)

        s1.remoteIndexManualConcurrency = 99
        #expect(s1.remoteIndexManualConcurrency == AppSettings.maxManualIndexConcurrency)
        #expect(s1.targetRemoteIndexWorkers == AppSettings.maxManualIndexConcurrency)

        s1.remoteIndexManualConcurrency = 6
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.remoteIndexConcurrencyMode == .manual)
        #expect(s2.remoteIndexManualConcurrency == 6)
        #expect(s2.targetRemoteIndexWorkers == 6)

        s2.remoteIndexConcurrencyMode = .autoMaximize
        #expect(s2.targetRemoteIndexWorkers == AppSettings.autoMaximizeWorkerCeiling)
        let s3 = AppSettings(defaults: defaults)
        #expect(s3.remoteIndexConcurrencyMode == .autoMaximize)
    }

    @Test func mixedEncodingDuplicateDisplayNameAcknowledgeRefreshesBaseline() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_mixed_enc_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("snapshots.json")
        let serverKey = "ftp://demo_user@127.0.0.1:21"
        let folderPath = "/(2026-Q4)-PRJ01 网络攻防与渗透测试"
        let docName = "项目技术文档模板.doc"
        let utf8Bytes = Data(docName.utf8)
        let cfEnc = CFStringEncodings.GB_18030_2000
        let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue)))
        let gbkBytes = try #require(docName.data(using: nsEnc))
        #expect(gbkBytes != utf8Bytes)

        let t1 = Date(timeIntervalSince1970: 1_798_526_327) // 2026-12-29T06:38:47Z
        let t2 = t1.addingTimeInterval(6_300)              // 2026-12-29T08:23:47Z (105 min apart)

        let currentItems = [
            RemoteItem(name: "归档资料", path: "\(folderPath)/归档资料", isDirectory: true, size: 0, modifiedAt: t1),
            RemoteItem(name: docName, rawNameBytes: gbkBytes, path: "\(folderPath)/\(docName)", isDirectory: false, size: 44_544, modifiedAt: t2),
            RemoteItem(name: docName, rawNameBytes: utf8Bytes, path: "\(folderPath)/\(docName)", isDirectory: false, size: 44_544, modifiedAt: t1),
            RemoteItem(name: "项目技术文档模板2.doc", path: "\(folderPath)/项目技术文档模板2.doc", isDirectory: false, size: 44_544, modifiedAt: t2.addingTimeInterval(1000))
        ]
        #expect(currentItems[1].id != currentItems[2].id)

        // Seed a legacy v1.2.3 snapshot with a single name-keyed entry (missing rawNameBytes).
        let legacyKey = DirectorySnapshotStore.makeKey(serverKey: serverKey, path: folderPath)
        let legacyMap: [String: DirectorySnapshot] = [
            legacyKey: DirectorySnapshot(
                directoryKey: legacyKey,
                serverKey: serverKey,
                path: folderPath,
                lastVisitedAt: t1,
                entries: [
                    "归档资料": SnapshotEntry(name: "归档资料", path: "\(folderPath)/归档资料", isDirectory: true, size: 0, modifiedAt: t1),
                    docName: SnapshotEntry(name: docName, path: "\(folderPath)/\(docName)", isDirectory: false, size: 44_544, modifiedAt: t1),
                    "项目技术文档模板2.doc": SnapshotEntry(name: "项目技术文档模板2.doc", path: "\(folderPath)/项目技术文档模板2.doc", isDirectory: false, size: 44_544, modifiedAt: t2.addingTimeInterval(1000))
                ]
            )
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(legacyMap).write(to: fileURL, options: .atomic)

        // Acknowledge refreshes baseline cleanly with both mixed-encoding entries preserved separately.
        let store1 = DirectorySnapshotStore(storageURL: fileURL)
        let ackDiff = store1.acknowledge(serverKey: serverKey, path: folderPath, currentItems: currentItems)
        #expect(!ackDiff.hasChanges)
        #expect(ackDiff.annotatedItems.count == 4)

        // Reconnect / reload from disk: BOTH inspectSubscribedDiff and recordAndDiff must show 0 changes!
        let store2 = DirectorySnapshotStore(storageURL: fileURL)
        let subDiff = store2.inspectSubscribedDiff(serverKey: serverKey, path: folderPath, items: currentItems)
        #expect(!subDiff.hasChanges)
        #expect(subDiff.addedItems.isEmpty && subDiff.modifiedItems.isEmpty && subDiff.removedEntries.isEmpty)

        let dirDiff = store2.recordAndDiff(serverKey: serverKey, path: folderPath, items: currentItems)
        #expect(!dirDiff.hasChanges)
        #expect(dirDiff.addedItems.isEmpty && dirDiff.modifiedItems.isEmpty && dirDiff.removedEntries.isEmpty)

        // Modifying ONLY the GBK entry reports exactly 1 modified item matching the GBK rawNameBytes.
        var mutatedItems = currentItems
        mutatedItems[1].size = 51_200
        let store3 = DirectorySnapshotStore(storageURL: fileURL)
        let modDiff = store3.inspectSubscribedDiff(serverKey: serverKey, path: folderPath, items: mutatedItems)
        #expect(modDiff.hasChanges)
        #expect(modDiff.modifiedItems.count == 1)
        #expect(modDiff.modifiedItems[0].rawNameBytes == gbkBytes)
        #expect(modDiff.annotatedItems[2].changeStatus == .none)

        // Verify RemoteSearchIndexStore.removeEntry deletes only the targeted mixed-encoding sibling.
        let indexDir = tmpDir.appendingPathComponent("index", isDirectory: true)
        let indexStore = RemoteSearchIndexStore(directoryURL: indexDir)
        indexStore.updateDirectory(serverKey: serverKey, dirPath: folderPath, items: currentItems, persist: true)
        indexStore.removeEntry(serverKey: serverKey, item: currentItems[1], persist: true)
        let remaining = indexStore.cachedItems(serverKey: serverKey, dirPath: folderPath) ?? []
        #expect(remaining.count == 3)
        #expect(remaining.contains(where: { $0.rawNameBytes == utf8Bytes }))
        #expect(!remaining.contains(where: { $0.rawNameBytes == gbkBytes }))
    }

    @Test func concurrentAsyncFlushNeverOverwritesAcknowledgedBaseline() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_flush_race_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let snapURL = tmpDir.appendingPathComponent("snapshots.json")
        let subURL = tmpDir.appendingPathComponent("subscriptions.json")
        let serverKey = "ftp://race@127.0.0.1:21"
        let folder = "/docs"
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let snapStore = DirectorySnapshotStore(storageURL: snapURL)
        let subStore = FolderSubscriptionStore(storageURL: subURL)
        subStore.subscribe(serverKey: serverKey, serverDisplayName: "Race", path: folder, folderName: "docs", now: t0)

        let v1 = [RemoteItem(name: "a.txt", path: "\(folder)/a.txt", isDirectory: false, size: 10, modifiedAt: t0)]
        let v2 = [RemoteItem(name: "a.txt", path: "\(folder)/a.txt", isDirectory: false, size: 20, modifiedAt: t0.addingTimeInterval(600))]

        _ = snapStore.recordAndDiff(serverKey: serverKey, path: folder, items: v1, now: t0, persist: false)
        snapStore.flushAsync()
        subStore.updateCheckMetadata(serverKey: serverKey, path: folder, checkedAt: t0, changeCount: 1, persist: false)
        subStore.flushAsync()

        _ = snapStore.acknowledge(serverKey: serverKey, path: folder, currentItems: v2)
        snapStore.flushAsync()
        subStore.updateCheckMetadata(serverKey: serverKey, path: folder, checkedAt: t0.addingTimeInterval(10), changeCount: 0, persist: true)
        subStore.flushAsync()

        // Wait for any queued async flushes to drain.
        snapStore.flush()
        subStore.flush()

        let reloadedSnap = DirectorySnapshotStore(storageURL: snapURL)
        let diff = reloadedSnap.inspectSubscribedDiff(serverKey: serverKey, path: folder, items: v2)
        #expect(!diff.hasChanges)

        let reloadedSub = FolderSubscriptionStore(storageURL: subURL)
        let subs = reloadedSub.subscriptions(for: serverKey)
        #expect(subs.count == 1)
        #expect(subs[0].lastChangeCount == 0)
    }

    @Test func appUpdateCheckerSemanticVersionComparison() {
        #expect(AppUpdateChecker.normalizeVersion(" v1.2.5+build125 ") == "1.2.5")
        #expect(AppUpdateChecker.isVersion("v1.2.5", newerThan: "1.2.4"))
        #expect(AppUpdateChecker.isVersion("1.2.10", newerThan: "1.2.9"))
        #expect(AppUpdateChecker.isVersion("1.3.0", newerThan: "1.2.9"))
        #expect(AppUpdateChecker.isVersion("2.0", newerThan: "1.9.9"))
        #expect(AppUpdateChecker.isVersion("1.2.5", newerThan: "1.2.5-beta.1"))
        #expect(!AppUpdateChecker.isVersion("v1.2.5", newerThan: "1.2.5"))
        #expect(!AppUpdateChecker.isVersion("1.2.4", newerThan: "1.2.5"))
        #expect(!AppUpdateChecker.isVersion("1.2.5-beta.1", newerThan: "1.2.5"))
    }

    @MainActor
    @Test func appUpdateCheckerParsesGitHubReleaseAndCachesRequests() async throws {
        let singleJSON = """
        {
          "tag_name": "v1.2.6",
          "name": "YuanFTP v1.2.6",
          "body": "Bug fixes and improvements",
          "html_url": "https://github.com/qianyu0620/yuanftp/releases/tag/v1.2.6",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-12-30T12:00:00Z",
          "assets": [
            {
              "name": "YuanFTP-1.2.6-arm64.dmg",
              "browser_download_url": "https://github.com/qianyu0620/yuanftp/releases/download/v1.2.6/YuanFTP-1.2.6-arm64.dmg"
            },
            {
              "name": "YuanFTP-1.2.6-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/qianyu0620/yuanftp/releases/download/v1.2.6/YuanFTP-1.2.6-arm64.dmg.sha256"
            }
          ]
        }
        """.data(using: .utf8)!

        let parsedSingle = try #require(AppUpdateChecker.parseReleaseJSON(singleJSON))
        #expect(parsedSingle.version == "1.2.6")
        #expect(parsedSingle.tagName == "v1.2.6")
        #expect(parsedSingle.dmgDownloadURL?.lastPathComponent == "YuanFTP-1.2.6-arm64.dmg")

        let listWithDraftJSON = """
        [
          {
            "tag_name": "v9.9.9",
            "html_url": "https://github.com/qianyu0620/yuanftp/releases/tag/v9.9.9",
            "draft": true
          },
          {
            "tag_name": "v1.2.6",
            "name": "YuanFTP v1.2.6",
            "html_url": "https://github.com/qianyu0620/yuanftp/releases/tag/v1.2.6",
            "draft": false,
            "assets": []
          }
        ]
        """.data(using: .utf8)!

        let parsedList = try #require(AppUpdateChecker.parseReleaseJSON(listWithDraftJSON))
        #expect(parsedList.version == "1.2.6")

        // Verify caching + force refresh + upToDate vs updateAvailable using a mock URLProtocol.
        MockUpdateURLProtocol.reset(payload: singleJSON)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        let session = URLSession(configuration: config)

        let suiteName = "com.yuanftp.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checker = AppUpdateChecker(
            defaults: defaults,
            latestAPIURL: URL(string: "https://mock.yuanftp.local/releases/latest")!,
            fallbackListAPIURL: URL(string: "https://mock.yuanftp.local/releases?per_page=1")!,
            urlSession: session,
            cacheTTL: 3600
        )

        await checker.checkIfNeeded(currentVersion: "1.2.5", force: false)
        if case .updateAvailable(let cur, let release, _) = checker.status {
            #expect(cur == "1.2.5")
            #expect(release.version == "1.2.6")
            #expect(release.dmgDownloadURL?.lastPathComponent == "YuanFTP-1.2.6-arm64.dmg")
        } else {
            Issue.record("Expected updateAvailable status, got \(checker.status)")
        }
        #expect(MockUpdateURLProtocol.requestCount == 1)

        // Second non-forced check must hit cache without making a network request.
        await checker.checkIfNeeded(currentVersion: "1.2.5", force: false)
        #expect(MockUpdateURLProtocol.requestCount == 1)

        // Forced check refreshes from endpoint; matching version reports upToDate.
        await checker.checkIfNeeded(currentVersion: "1.2.6", force: true)
        if case .upToDate(let cur, let latest, _) = checker.status {
            #expect(cur == "1.2.6")
            #expect(latest == "1.2.6")
        } else {
            Issue.record("Expected upToDate status, got \(checker.status)")
        }
        #expect(MockUpdateURLProtocol.requestCount == 2)
    }

    @Test func autoBuildLocalSearchIndexSettingPersistsAndDecouplesFromRemote() {
        let suiteName = "com.yuanftp.tests.localidx.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = AppSettings(defaults: defaults)
        #expect(!s1.autoBuildLocalSearchIndex)
        #expect(!s1.autoBuildSearchIndexOnConnect)

        // Enabling local background indexing must NOT toggle remote auto-index on connect.
        s1.autoBuildLocalSearchIndex = true
        #expect(s1.autoBuildLocalSearchIndex)
        #expect(!s1.autoBuildSearchIndexOnConnect)

        // Reloading from UserDefaults preserves both independently.
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.autoBuildLocalSearchIndex)
        #expect(!s2.autoBuildSearchIndexOnConnect)

        s2.autoBuildSearchIndexOnConnect = true
        s2.autoBuildLocalSearchIndex = false
        let s3 = AppSettings(defaults: defaults)
        #expect(!s3.autoBuildLocalSearchIndex)
        #expect(s3.autoBuildSearchIndexOnConnect)
    }

    @Test func localSearchIndexYFL4MmapRoundTripDeltaOverlayAndPerformance() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuanftp_yfl4_\(UUID().uuidString)", isDirectory: true)
        let idxFile = base.appendingPathComponent("local_index_v4.bin")
        let treeRoot = base.appendingPathComponent("workspace", isDirectory: true)
        let bundleDir = treeRoot.appendingPathComponent("DemoApp.app", isDirectory: true)
        let bundleInner = bundleDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        defer { try? fm.removeItem(at: base) }

        try fm.createDirectory(at: bundleInner, withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: bundleInner.appendingPathComponent("should_not_descend_binary"))
        try Data("secret".utf8).write(to: treeRoot.appendingPathComponent(".hidden_secret.txt"))

        // Create 50 folders x 40 files = 2,000 files including CJK entries.
        for d in 0..<50 {
            let dir = treeRoot.appendingPathComponent("folder_\(d)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for f in 0..<40 {
                let name = (d == 12 && f == 7) ? "架构设计文档_最终版.md" : "item_\(d)_\(f).txt"
                try Data().write(to: dir.appendingPathComponent(name))
            }
        }

        let store = LocalSearchIndexStore(storageURL: idxFile)
        let crawlStart = CFAbsoluteTimeGetCurrent()
        store.buildWholeMacIndex(
            priorityRoot: treeRoot.appendingPathComponent("folder_12").path,
            showHidden: false,
            customRoots: [treeRoot.path],
            resume: false,
            isCancelled: { false },
            onProgress: { _ in }
        )
        let crawlMs = (CFAbsoluteTimeGetCurrent() - crawlStart) * 1000.0
        #expect(store.isCompleted)
        // Bundle itself must be indexed, but NOT its interior binary.
        #expect(store.search(query: "DemoApp.app", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).count == 1)
        #expect(store.search(query: "should_not_descend_binary", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).isEmpty)
        // Hidden file excluded when showHidden == false.
        #expect(store.search(query: "hidden_secret", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).isEmpty)
        // Zero duplicate for overlapping priorityRoot (folder_12) + customRoot (treeRoot).
        let cnHits = store.search(query: "jgsjwd", preferredRoot: treeRoot.appendingPathComponent("folder_12").path, showHidden: false, includeSpotlight: false)
        #expect(cnHits.count == 1 && cnHits[0].name == "架构设计文档_最终版.md" && cnHits[0].inPreferredRoot)

        store.saveToDiskNow()
        #expect(store.cacheFileSizeBytes > 0)

        // Zero-copy mmap reload timing & search parity.
        let reloaded = LocalSearchIndexStore(storageURL: idxFile)
        let loadStart = CFAbsoluteTimeGetCurrent()
        #expect(reloaded.loadFromDiskIfNeeded())
        let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
        #expect(loadMs < 20.0)
        #expect(reloaded.entryCount == store.entryCount)

        // 100k-entry mmap & search benchmark.
        let bigFile = base.appendingPathComponent("local_index_v4_100k.bin")
        let bigStore = LocalSearchIndexStore(storageURL: bigFile)
        let bulkNames = (0..<100_000).map { "benchmark_file_\($0).dat" }
        bigStore.ingestSyntheticEntries(parentPath: treeRoot.path, names: bulkNames)
        #expect(bigStore.entryCount == 100_000)
        bigStore.saveToDiskNow()

        let bigReloaded = LocalSearchIndexStore(storageURL: bigFile)
        let bigLoadStart = CFAbsoluteTimeGetCurrent()
        #expect(bigReloaded.loadFromDiskIfNeeded())
        let bigLoadMs = (CFAbsoluteTimeGetCurrent() - bigLoadStart) * 1000.0
        #expect(bigLoadMs < 20.0)

        let searchStore = LocalSearchIndexStore(storageURL: nil)
        searchStore.ingestSyntheticEntries(parentPath: "/bench/100k", names: bulkNames)
        let searchStart = CFAbsoluteTimeGetCurrent()
        let bulkHits = searchStore.search(query: "benchmark_file_98765", preferredRoot: "/bench", showHidden: false, includeSpotlight: false)
        let searchMs = (CFAbsoluteTimeGetCurrent() - searchStart) * 1000.0
        #expect(bulkHits.count == 1 && bulkHits[0].name == "benchmark_file_98765.dat")
        #expect(searchMs < 50.0)

        // O(1) delta overlay add/remove/reconcile survival across compaction & reload.
        let liveFile = treeRoot.appendingPathComponent("delta_created_live.txt")
        try Data("delta".utf8).write(to: liveFile)
        let upsertStart = CFAbsoluteTimeGetCurrent()
        reloaded.upsertPath(liveFile.path, isDirectory: false)
        let upsertMs = (CFAbsoluteTimeGetCurrent() - upsertStart) * 1000.0
        #expect(upsertMs < 20.0)
        #expect(reloaded.search(query: "delta_created_live", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).count == 1)

        let removeTarget = treeRoot.appendingPathComponent("folder_0/item_0_0.txt")
        try fm.removeItem(at: removeTarget)
        #expect(reloaded.reconcileDirectory(treeRoot.appendingPathComponent("folder_0").path, showHidden: false))
        #expect(!reloaded.search(query: "item_0_0.txt", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).contains { $0.name == "item_0_0.txt" })

        reloaded.saveToDiskNow()
        let afterCompact = LocalSearchIndexStore(storageURL: idxFile)
        #expect(afterCompact.loadFromDiskIfNeeded())
        #expect(afterCompact.search(query: "delta_created_live", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).count == 1)
        #expect(!afterCompact.search(query: "item_0_0.txt", preferredRoot: treeRoot.path, showHidden: false, includeSpotlight: false).contains { $0.name == "item_0_0.txt" })

        // clear(removeDiskCache: true) deletes on-disk file cleanly.
        afterCompact.clear(removeDiskCache: true)
        #expect(afterCompact.cacheFileSizeBytes == 0)
        #expect(afterCompact.entryCount == 0)
        #expect(!fm.fileExists(atPath: idxFile.path))

        print(String(
            format: "[YFL4-BENCH] crawl_2000=%.2fms mmap_load_2k=%.3fms mmap_load_100k=%.3fms search_100k=%.2fms upsert=%.3fms cache_100k_bytes=%lld",
            crawlMs, loadMs, bigLoadMs, searchMs, upsertMs, bigStore.cacheFileSizeBytes
        ))
    }

    @Test func autoCheckSubscriptionsOnLaunchSettingDefaultsTrueAndPersists() {
        let suiteName = "com.yuanftp.tests.launchsub.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = AppSettings(defaults: defaults)
        #expect(s1.autoCheckSubscriptionsOnLaunch)
        #expect(s1.autoCheckSubscriptionsOnConnect)

        s1.autoCheckSubscriptionsOnLaunch = false
        let s2 = AppSettings(defaults: defaults)
        #expect(!s2.autoCheckSubscriptionsOnLaunch)
        #expect(s2.autoCheckSubscriptionsOnConnect)
    }

    @Test func subscribedParentDetectsDeepChildFolderUpdatesWithoutOpeningChild() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanftp_deepsub_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let snapURL = tmpDir.appendingPathComponent("snapshots.json")
        let serverKey = "ftp://user@deep.example.com:21"
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let store = DirectorySnapshotStore(storageURL: snapURL)
        // Simulate visiting /Parent BEFORE subscribing (so /Parent has a baseline, children do not yet).
        let parentItems = [
            RemoteItem(name: "Child", path: "/Parent/Child", isDirectory: true, size: 0, modifiedAt: t0)
        ]
        _ = store.recordAndDiff(serverKey: serverKey, path: "/Parent", items: parentItems, now: t0)
        #expect(store.hasBaseline(serverKey: serverKey, path: "/Parent"))
        #expect(!store.hasBaseline(serverKey: serverKey, path: "/Parent/Child/Deep"))

        // Subscribing recursively captures baselines for descendants even though /Parent already had one.
        let childItems = [
            RemoteItem(name: "Deep", path: "/Parent/Child/Deep", isDirectory: true, size: 0, modifiedAt: t0)
        ]
        let deepV1 = [
            RemoteItem(name: "notes.pdf", path: "/Parent/Child/Deep/notes.pdf", isDirectory: false, size: 1024, modifiedAt: t0)
        ]
        _ = store.inspectSubscribedDiff(serverKey: serverKey, path: "/Parent/Child", items: childItems, now: t0)
        _ = store.inspectSubscribedDiff(serverKey: serverKey, path: "/Parent/Child/Deep", items: deepV1, now: t0)
        #expect(store.hasBaseline(serverKey: serverKey, path: "/Parent/Child/Deep"))

        // Restart and add/update a file strictly inside /Parent/Child/Deep.
        let reloaded = DirectorySnapshotStore(storageURL: snapURL)
        let deepV2 = [
            RemoteItem(name: "notes.pdf", path: "/Parent/Child/Deep/notes.pdf", isDirectory: false, size: 2048, modifiedAt: t0.addingTimeInterval(3600)),
            RemoteItem(name: "new_hw.docx", path: "/Parent/Child/Deep/new_hw.docx", isDirectory: false, size: 512, modifiedAt: t0.addingTimeInterval(3600))
        ]
        let parentCheck = reloaded.inspectSubscribedDiff(serverKey: serverKey, path: "/Parent", items: parentItems, now: t0.addingTimeInterval(3600))
        let deepCheck = reloaded.inspectSubscribedDiff(serverKey: serverKey, path: "/Parent/Child/Deep", items: deepV2, now: t0.addingTimeInterval(3600))
        #expect(!parentCheck.hasChanges)
        #expect(deepCheck.hasChanges)
        #expect(deepCheck.totalChangeCount == 2)
    }

    @Test func inspectSubscribedDiffSameSessionRecheckNeverSwallowsUpdates() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_subbug_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DirectorySnapshotStore(storageURL: dir.appendingPathComponent("snapshots.json"))
        let serverKey = "ftp://demo@127.0.0.1:21"
        let path = "/projects/nested"
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let initial = [
            RemoteItem(name: "v1.pdf", path: "\(path)/v1.pdf", isDirectory: false, size: 100, modifiedAt: baseDate)
        ]

        // 1. First baseline capture in this session.
        let first = store.inspectSubscribedDiff(serverKey: serverKey, path: path, items: initial, now: baseDate)
        #expect(first.isFirstVisit)
        #expect(!first.hasChanges)

        // 2. Server adds a new file & modifies existing file in the SAME session (regression for `.some(nil)` bug).
        let updated = [
            RemoteItem(name: "v1.pdf", path: "\(path)/v1.pdf", isDirectory: false, size: 250, modifiedAt: baseDate.addingTimeInterval(60)),
            RemoteItem(name: "v2.pdf", path: "\(path)/v2.pdf", isDirectory: false, size: 512, modifiedAt: baseDate.addingTimeInterval(120))
        ]
        let second = store.inspectSubscribedDiff(serverKey: serverKey, path: path, items: updated, now: baseDate.addingTimeInterval(120))
        #expect(!second.isFirstVisit)
        #expect(second.addedItems.map(\.name) == ["v2.pdf"])
        #expect(second.modifiedItems.map(\.name) == ["v1.pdf"])

        // 3. Re-checking again without acknowledging still reports the exact same unread changes.
        let third = store.inspectSubscribedDiff(serverKey: serverKey, path: path, items: updated, now: baseDate.addingTimeInterval(180))
        #expect(!third.isFirstVisit)
        #expect(third.totalChangeCount == 2)

        // 4. Explicit acknowledge advances baseline; subsequent check reports 0 changes.
        let acked = store.acknowledge(serverKey: serverKey, path: path, currentItems: updated)
        #expect(!acked.hasChanges)
        let fourth = store.inspectSubscribedDiff(serverKey: serverKey, path: path, items: updated, now: baseDate.addingTimeInterval(240))
        #expect(!fourth.isFirstVisit)
        #expect(!fourth.hasChanges)

        // 5. Folder first visited via `recordAndDiff` (leaving session baseline `.some(nil)` previously)
        // must still detect subsequent updates via `inspectSubscribedDiff`.
        let otherPath = "/projects/visited_first"
        let visitedFirst = store.recordAndDiff(serverKey: serverKey, path: otherPath, items: [
            RemoteItem(name: "seed.txt", path: "\(otherPath)/seed.txt", isDirectory: false, size: 10, modifiedAt: baseDate)
        ], now: baseDate)
        #expect(visitedFirst.isFirstVisit)
        let afterSubUpdate = store.inspectSubscribedDiff(serverKey: serverKey, path: otherPath, items: [
            RemoteItem(name: "seed.txt", path: "\(otherPath)/seed.txt", isDirectory: false, size: 10, modifiedAt: baseDate),
            RemoteItem(name: "new.txt", path: "\(otherPath)/new.txt", isDirectory: false, size: 99, modifiedAt: baseDate.addingTimeInterval(30))
        ], now: baseDate.addingTimeInterval(30))
        #expect(!afterSubUpdate.isFirstVisit)
        #expect(afterSubUpdate.addedItems.map(\.name) == ["new.txt"])
    }

    @Test func remoteSearchIndexPeekCachedSizesAndFlushAllPendingSavesNeverBlocks() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_rpeek_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverKey = "ftp://demo@127.0.0.1:21/peek"
        let store = RemoteSearchIndexStore(directoryURL: dir)
        #expect(!store.isLoadedInMemory(serverKey: serverKey))
        #expect(store.peekCachedFolderSizes(for: serverKey) == nil)

        store.updateDirectory(serverKey: serverKey, dirPath: "/", items: [
            RemoteItem(name: "docs", path: "/docs", isDirectory: true)
        ], persist: false)
        store.updateDirectory(serverKey: serverKey, dirPath: "/docs", items: [
            RemoteItem(name: "a.bin", path: "/docs/a.bin", isDirectory: false, size: 1234)
        ], persist: false)

        #expect(store.isLoadedInMemory(serverKey: serverKey))
        // Dirty snapshot keeps `peekCachedFolderSizes` returning nil instead of triggering synchronous O(N) recompute.
        #expect(store.peekCachedFolderSizes(for: serverKey) == nil)

        store.flushAsync(serverKey: serverKey, debounceSeconds: 30.0)
        store.flushAllPendingSaves()

        // After flushAllPendingSaves, folder sizes are computed and persisted cleanly.
        #expect(store.peekCachedFolderSizes(for: serverKey)?["/docs"] == 1234)
        let reloaded = RemoteSearchIndexStore(directoryURL: dir)
        #expect(reloaded.folderSize(serverKey: serverKey, path: "/docs") == 1234)
    }

    @Test func browsingSubscribedFolderWithInspectDiffPreservesUnreadBaselineUntilAcknowledge() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanftp_browse_sub_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapURL = dir.appendingPathComponent("snapshots.json")
        let serverKey = "ftp://demo@127.0.0.1:21"
        let path = "/subscribed_big"
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Seed baseline on disk.
        let store1 = DirectorySnapshotStore(storageURL: snapURL)
        let v1 = [RemoteItem(name: "lec1.pdf", path: "\(path)/lec1.pdf", isDirectory: false, size: 100, modifiedAt: t0)]
        _ = store1.inspectSubscribedDiff(serverKey: serverKey, path: path, items: v1, now: t0)

        // Remote adds a file; user opens the folder to browse/download using `inspectSubscribedDiff`.
        let v2 = [
            RemoteItem(name: "lec1.pdf", path: "\(path)/lec1.pdf", isDirectory: false, size: 100, modifiedAt: t0),
            RemoteItem(name: "lec2.pdf", path: "\(path)/lec2.pdf", isDirectory: false, size: 256, modifiedAt: t0.addingTimeInterval(300))
        ]
        let browse1 = store1.inspectSubscribedDiff(serverKey: serverKey, path: path, items: v2, now: t0.addingTimeInterval(300), persistFirstBaseline: false)
        store1.flush()
        #expect(browse1.hasChanges)
        #expect(browse1.addedItems.map(\.name) == ["lec2.pdf"])

        // Reloading from disk after browsing WITHOUT clicking `已知晓` must still show the unread update.
        let store2 = DirectorySnapshotStore(storageURL: snapURL)
        let browse2 = store2.inspectSubscribedDiff(serverKey: serverKey, path: path, items: v2, now: t0.addingTimeInterval(600), persistFirstBaseline: false)
        #expect(browse2.hasChanges)
        #expect(browse2.addedItems.map(\.name) == ["lec2.pdf"])

        // Only explicit `acknowledge` advances the persisted baseline.
        _ = store2.acknowledge(serverKey: serverKey, path: path, currentItems: v2)
        let store3 = DirectorySnapshotStore(storageURL: snapURL)
        let afterAck = store3.inspectSubscribedDiff(serverKey: serverKey, path: path, items: v2, now: t0.addingTimeInterval(900), persistFirstBaseline: false)
        #expect(!afterAck.hasChanges)
    }
}

private final class MockUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var _payload = Data()
    private static var _requestCount = 0

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    static func reset(payload: Data) {
        lock.lock()
        _payload = payload
        _requestCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data: Data
        Self.lock.lock()
        Self._requestCount += 1
        data = Self._payload
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
