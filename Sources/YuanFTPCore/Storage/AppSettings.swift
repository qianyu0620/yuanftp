import Foundation

public enum UploadFilter {
    private static let exactJunkNames: Set<String> = [
        ".DS_Store",
        ".__DS_Store",
        "__MACOSX",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd"
    ]

    /// Returns true if the file/folder should be skipped during upload.
    /// When `filterEnabled` is false, nothing is filtered.
    public static func shouldSkip(fileName: String, filterEnabled: Bool) -> Bool {
        guard filterEnabled else { return false }
        if exactJunkNames.contains(fileName) { return true }
        if fileName.hasPrefix("._") { return true }
        return false
    }
}

public enum RemoteIndexConcurrencyMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case autoMaximize
    case manual

    public var id: String { rawValue }
}

public enum UploadFilenameEncoding: String, CaseIterable, Codable, Identifiable, Sendable {
    case matchServer
    case utf8Only

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .matchServer: return L10n.t("uploadEnc.matchServer")
        case .utf8Only: return L10n.t("uploadEnc.utf8Only")
        }
    }
}

public final class AppSettings: ObservableObject, @unchecked Sendable {
    public static let shared = AppSettings()
    public static let autoMaximizeWorkerCeiling = 8
    public static let maxManualIndexConcurrency = 12

    private let defaults: UserDefaults
    private let languageLock = NSLock()
    private var _lockedAppLanguage: AppLanguage = .system
    private var _lockedPreserveRemoteTimestamp: Bool = true
    private var _lockedShowHiddenLocalFiles: Bool = false
    private var _lockedUploadFilenameEncoding: UploadFilenameEncoding = .matchServer

    public var threadSafePreserveRemoteTimestamp: Bool {
        languageLock.lock()
        defer { languageLock.unlock() }
        return _lockedPreserveRemoteTimestamp
    }

    public var threadSafeShowHiddenLocalFiles: Bool {
        languageLock.lock()
        defer { languageLock.unlock() }
        return _lockedShowHiddenLocalFiles
    }

    public var threadSafeUploadFilenameEncoding: UploadFilenameEncoding {
        languageLock.lock()
        defer { languageLock.unlock() }
        return _lockedUploadFilenameEncoding
    }

    private enum Keys {
        static let filterMacJunkOnUpload = "filterMacJunkOnUpload"
        static let preserveRemoteTimestamp = "preserveRemoteTimestamp"
        static let defaultConflictPolicy = "defaultConflictPolicy"
        static let showHiddenLocalFiles = "showHiddenLocalFiles"
        static let showDualPane = "showDualPane"
        static let enableDirectorySnapshots = "enableDirectorySnapshots"
        static let autoScanSubfoldersOnConnect = "autoScanSubfoldersOnConnect"
        static let autoCheckSubscriptionsOnConnect = "autoCheckSubscriptionsOnConnect"
        static let autoCheckSubscriptionsOnLaunch = "autoCheckSubscriptionsOnLaunch"
        static let autoBuildSearchIndexOnConnect = "autoBuildSearchIndexOnConnect"
        static let autoBuildLocalSearchIndex = "autoBuildLocalSearchIndex"
        static let remoteIndexConcurrencyMode = "remoteIndexConcurrencyMode"
        static let remoteIndexManualConcurrency = "remoteIndexManualConcurrency"
        static let subfolderScanDepth = "subfolderScanDepth"
        static let defaultDownloadDirectory = "defaultDownloadDirectory"
        static let connectionTimeoutSeconds = "connectionTimeoutSeconds"
        static let savedLocalPanePaths = "savedLocalPanePaths"
        static let recentLocalDirectories = "recentLocalDirectories"
        static let localPaneLayoutMode = "localPaneLayoutMode"
        static let remotePaneLayoutMode = "remotePaneLayoutMode"
        static let multiPaneDownloadTarget = "multiPaneDownloadTarget"
        static let appLanguage = "appLanguage"
        static let uploadFilenameEncoding = "uploadFilenameEncoding"
        static let multiEndpointEnabled = "multiEndpointEnabled"
        static let multiEndpointCount = "multiEndpointCount"
        static let showRemoteDiagnosticsDetail = "showRemoteDiagnosticsDetail"
    }

    /// Explicit user-configurable toggle requested for `.DS_Store`, `._*`, etc.
    @Published public var filterMacJunkOnUpload: Bool {
        didSet { defaults.set(filterMacJunkOnUpload, forKey: Keys.filterMacJunkOnUpload) }
    }

    @Published public var preserveRemoteTimestamp: Bool {
        didSet {
            languageLock.lock()
            _lockedPreserveRemoteTimestamp = preserveRemoteTimestamp
            languageLock.unlock()
            defaults.set(preserveRemoteTimestamp, forKey: Keys.preserveRemoteTimestamp)
        }
    }

    @Published public var defaultConflictPolicy: TransferConflictPolicy {
        didSet { defaults.set(defaultConflictPolicy.rawValue, forKey: Keys.defaultConflictPolicy) }
    }

    @Published public var showHiddenLocalFiles: Bool {
        didSet {
            languageLock.lock()
            _lockedShowHiddenLocalFiles = showHiddenLocalFiles
            languageLock.unlock()
            defaults.set(showHiddenLocalFiles, forKey: Keys.showHiddenLocalFiles)
        }
    }

    @Published public var showDualPane: Bool {
        didSet { defaults.set(showDualPane, forKey: Keys.showDualPane) }
    }

    @Published public var enableDirectorySnapshots: Bool {
        didSet { defaults.set(enableDirectorySnapshots, forKey: Keys.enableDirectorySnapshots) }
    }

    /// Automatically scans child folders in the background after connecting to build baseline snapshots & surface update badges.
    @Published public var autoScanSubfoldersOnConnect: Bool {
        didSet { defaults.set(autoScanSubfoldersOnConnect, forKey: Keys.autoScanSubfoldersOnConnect) }
    }

    /// Automatically checks all user-subscribed folders against their snapshot baselines on connect and pushes updates.
    @Published public var autoCheckSubscriptionsOnConnect: Bool {
        didSet { defaults.set(autoCheckSubscriptionsOnConnect, forKey: Keys.autoCheckSubscriptionsOnConnect) }
    }

    /// Automatically refreshes update status for all subscribed folders across saved servers once when the app launches.
    @Published public var autoCheckSubscriptionsOnLaunch: Bool {
        didSet { defaults.set(autoCheckSubscriptionsOnLaunch, forKey: Keys.autoCheckSubscriptionsOnLaunch) }
    }

    /// Automatically builds or resumes the global search index in the background after connecting.
    @Published public var autoBuildSearchIndexOnConnect: Bool {
        didSet { defaults.set(autoBuildSearchIndexOnConnect, forKey: Keys.autoBuildSearchIndexOnConnect) }
    }

    /// Automatically builds and caches the whole-Mac local file search index in the background using low-priority I/O.
    @Published public var autoBuildLocalSearchIndex: Bool {
        didSet { defaults.set(autoBuildLocalSearchIndex, forKey: Keys.autoBuildLocalSearchIndex) }
    }

    /// Mutually exclusive remote indexing speed mode: auto-maximize vs manual connection count.
    @Published public var remoteIndexConcurrencyMode: RemoteIndexConcurrencyMode {
        didSet { defaults.set(remoteIndexConcurrencyMode.rawValue, forKey: Keys.remoteIndexConcurrencyMode) }
    }

    /// Target remote index worker connections when `remoteIndexConcurrencyMode == .manual` (`1...12`, default `4`).
    @Published public var remoteIndexManualConcurrency: Int {
        didSet {
            let clamped = max(1, min(Self.maxManualIndexConcurrency, remoteIndexManualConcurrency))
            if clamped != remoteIndexManualConcurrency {
                remoteIndexManualConcurrency = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.remoteIndexManualConcurrency)
        }
    }

    /// Effective desired worker count for the active mutually exclusive remote index speed mode.
    public var targetRemoteIndexWorkers: Int {
        switch remoteIndexConcurrencyMode {
        case .autoMaximize:
            return Self.autoMaximizeWorkerCeiling
        case .manual:
            return max(1, min(Self.maxManualIndexConcurrency, remoteIndexManualConcurrency))
        }
    }

    @Published public var subfolderScanDepth: Int {
        didSet {
            let clamped = max(1, min(10, subfolderScanDepth))
            if clamped != subfolderScanDepth {
                subfolderScanDepth = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.subfolderScanDepth)
        }
    }

    @Published public var defaultDownloadDirectory: String {
        didSet { defaults.set(defaultDownloadDirectory, forKey: Keys.defaultDownloadDirectory) }
    }

    @Published public var connectionTimeoutSeconds: Int {
        didSet { defaults.set(connectionTimeoutSeconds, forKey: Keys.connectionTimeoutSeconds) }
    }

    /// Ordered list of 1–4 open local folder paths (restored on next launch).
    @Published public var savedLocalPanePaths: [String] {
        didSet {
            let clamped = Array(savedLocalPanePaths.prefix(4))
            if clamped != savedLocalPanePaths {
                savedLocalPanePaths = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.savedLocalPanePaths)
        }
    }

    /// MRU list of recently opened local folders (max 12 unique paths).
    @Published public var recentLocalDirectories: [String] {
        didSet { defaults.set(recentLocalDirectories, forKey: Keys.recentLocalDirectories) }
    }

    /// `"grid"` (2x2 for 3-4 panes) or `"stack"` (vertical split).
    @Published public var localPaneLayoutMode: String {
        didSet { defaults.set(localPaneLayoutMode, forKey: Keys.localPaneLayoutMode) }
    }

    /// `"grid"` (side-by-side / 2x2) or `"stack"` (vertical split) for remote multi-panes.
    @Published public var remotePaneLayoutMode: String {
        didSet { defaults.set(remotePaneLayoutMode, forKey: Keys.remotePaneLayoutMode) }
    }

    /// `-1` = ask each time when 2+ local panes are open; `0...3` = pin to pane ①..④.
    @Published public var multiPaneDownloadTarget: Int {
        didSet { defaults.set(multiPaneDownloadTarget, forKey: Keys.multiPaneDownloadTarget) }
    }

    @Published public var appLanguage: AppLanguage {
        didSet {
            languageLock.lock()
            _lockedAppLanguage = appLanguage
            languageLock.unlock()
            defaults.set(appLanguage.rawValue, forKey: Keys.appLanguage)
        }
    }

    /// Default `.matchServer` so uploading Chinese filenames to GBK FTP servers avoids mojibake.
    @Published public var uploadFilenameEncoding: UploadFilenameEncoding {
        didSet {
            languageLock.lock()
            _lockedUploadFilenameEncoding = uploadFilenameEncoding
            languageLock.unlock()
            defaults.set(uploadFilenameEncoding.rawValue, forKey: Keys.uploadFilenameEncoding)
        }
    }

    /// Default `false` (standard single-connection transfer). Users enable multi-endpoint mode on demand for faster transfers.
    @Published public var multiEndpointEnabled: Bool {
        didSet { defaults.set(multiEndpointEnabled, forKey: Keys.multiEndpointEnabled) }
    }

    /// Concurrent worker connections / segments when multi-endpoint mode is enabled (`2...8`, default `4`).
    @Published public var multiEndpointCount: Int {
        didSet {
            let clamped = max(2, min(8, multiEndpointCount))
            if clamped != multiEndpointCount {
                multiEndpointCount = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.multiEndpointCount)
        }
    }

    /// Collapsed by default (`false`) so read-only protocol info (`格式/时区/EPSV`) stays tucked away.
    @Published public var showRemoteDiagnosticsDetail: Bool {
        didSet { defaults.set(showRemoteDiagnosticsDetail, forKey: Keys.showRemoteDiagnosticsDetail) }
    }

    public var resolvedLanguage: AppLanguage {
        languageLock.lock()
        let lang = _lockedAppLanguage
        languageLock.unlock()
        return lang == .system ? AppLanguage.resolveSystem() : lang
    }

    public var resolvedLocale: Locale {
        resolvedLanguage.locale
    }

    public func t(_ key: String) -> String {
        L10n.t(key, lang: resolvedLanguage)
    }

    public func tf(_ key: String, _ args: CVarArg...) -> String {
        let format = L10n.t(key, lang: resolvedLanguage)
        return String(format: format, locale: resolvedLocale, arguments: args)
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Keys.filterMacJunkOnUpload) == nil {
            self.filterMacJunkOnUpload = true
        } else {
            self.filterMacJunkOnUpload = defaults.bool(forKey: Keys.filterMacJunkOnUpload)
        }
        if defaults.object(forKey: Keys.preserveRemoteTimestamp) == nil {
            self.preserveRemoteTimestamp = true
            self._lockedPreserveRemoteTimestamp = true
        } else {
            let val = defaults.bool(forKey: Keys.preserveRemoteTimestamp)
            self.preserveRemoteTimestamp = val
            self._lockedPreserveRemoteTimestamp = val
        }
        if let raw = defaults.string(forKey: Keys.defaultConflictPolicy),
           let policy = TransferConflictPolicy(rawValue: raw) {
            self.defaultConflictPolicy = policy
        } else {
            self.defaultConflictPolicy = .overwrite
        }
        let showHidden = defaults.bool(forKey: Keys.showHiddenLocalFiles)
        self.showHiddenLocalFiles = showHidden
        self._lockedShowHiddenLocalFiles = showHidden
        if defaults.object(forKey: Keys.showDualPane) == nil {
            self.showDualPane = true
        } else {
            self.showDualPane = defaults.bool(forKey: Keys.showDualPane)
        }
        if defaults.object(forKey: Keys.enableDirectorySnapshots) == nil {
            self.enableDirectorySnapshots = true
        } else {
            self.enableDirectorySnapshots = defaults.bool(forKey: Keys.enableDirectorySnapshots)
        }
        if defaults.object(forKey: Keys.autoScanSubfoldersOnConnect) == nil {
            self.autoScanSubfoldersOnConnect = true
        } else {
            self.autoScanSubfoldersOnConnect = defaults.bool(forKey: Keys.autoScanSubfoldersOnConnect)
        }
        if defaults.object(forKey: Keys.autoCheckSubscriptionsOnConnect) == nil {
            self.autoCheckSubscriptionsOnConnect = true
        } else {
            self.autoCheckSubscriptionsOnConnect = defaults.bool(forKey: Keys.autoCheckSubscriptionsOnConnect)
        }
        if defaults.object(forKey: Keys.autoCheckSubscriptionsOnLaunch) == nil {
            self.autoCheckSubscriptionsOnLaunch = true
        } else {
            self.autoCheckSubscriptionsOnLaunch = defaults.bool(forKey: Keys.autoCheckSubscriptionsOnLaunch)
        }
        if defaults.object(forKey: Keys.autoBuildSearchIndexOnConnect) == nil {
            self.autoBuildSearchIndexOnConnect = false
        } else {
            self.autoBuildSearchIndexOnConnect = defaults.bool(forKey: Keys.autoBuildSearchIndexOnConnect)
        }
        if defaults.object(forKey: Keys.autoBuildLocalSearchIndex) == nil {
            self.autoBuildLocalSearchIndex = false
        } else {
            self.autoBuildLocalSearchIndex = defaults.bool(forKey: Keys.autoBuildLocalSearchIndex)
        }
        if let modeRaw = defaults.string(forKey: Keys.remoteIndexConcurrencyMode),
           let parsedMode = RemoteIndexConcurrencyMode(rawValue: modeRaw) {
            self.remoteIndexConcurrencyMode = parsedMode
        } else {
            self.remoteIndexConcurrencyMode = .autoMaximize
        }
        let savedManualWorkers = defaults.integer(forKey: Keys.remoteIndexManualConcurrency)
        self.remoteIndexManualConcurrency = savedManualWorkers == 0 ? 4 : max(1, min(Self.maxManualIndexConcurrency, savedManualWorkers))
        let depth = defaults.integer(forKey: Keys.subfolderScanDepth)
        self.subfolderScanDepth = depth == 0 ? 4 : max(1, min(10, depth))
        let downloadsPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory()
        let resolvedDownloadDir = defaults.string(forKey: Keys.defaultDownloadDirectory) ?? downloadsPath
        self.defaultDownloadDirectory = resolvedDownloadDir
        let timeout = defaults.integer(forKey: Keys.connectionTimeoutSeconds)
        self.connectionTimeoutSeconds = timeout == 0 ? 15 : max(5, min(60, timeout))

        let savedPanes = defaults.stringArray(forKey: Keys.savedLocalPanePaths) ?? []
        if savedPanes.isEmpty {
            self.savedLocalPanePaths = [resolvedDownloadDir]
        } else {
            self.savedLocalPanePaths = Array(savedPanes.prefix(4))
        }
        self.recentLocalDirectories = defaults.stringArray(forKey: Keys.recentLocalDirectories) ?? []
        let layout = defaults.string(forKey: Keys.localPaneLayoutMode) ?? "grid"
        self.localPaneLayoutMode = (layout == "stack" || layout == "grid") ? layout : "grid"
        let remoteLayout = defaults.string(forKey: Keys.remotePaneLayoutMode) ?? "grid"
        self.remotePaneLayoutMode = (remoteLayout == "stack" || remoteLayout == "grid") ? remoteLayout : "grid"
        if defaults.object(forKey: Keys.multiPaneDownloadTarget) == nil {
            self.multiPaneDownloadTarget = -1
        } else {
            self.multiPaneDownloadTarget = defaults.integer(forKey: Keys.multiPaneDownloadTarget)
        }
        if let langRaw = defaults.string(forKey: Keys.appLanguage),
           let parsedLang = AppLanguage(rawValue: langRaw) {
            self._lockedAppLanguage = parsedLang
            self.appLanguage = parsedLang
        } else {
            self._lockedAppLanguage = .system
            self.appLanguage = .system
        }
        if let encRaw = defaults.string(forKey: Keys.uploadFilenameEncoding),
           let parsedEnc = UploadFilenameEncoding(rawValue: encRaw) {
            self._lockedUploadFilenameEncoding = parsedEnc
            self.uploadFilenameEncoding = parsedEnc
        } else {
            self._lockedUploadFilenameEncoding = .matchServer
            self.uploadFilenameEncoding = .matchServer
        }
        self.multiEndpointEnabled = defaults.bool(forKey: Keys.multiEndpointEnabled)
        let savedEndpoints = defaults.integer(forKey: Keys.multiEndpointCount)
        self.multiEndpointCount = savedEndpoints == 0 ? 4 : max(2, min(8, savedEndpoints))
        self.showRemoteDiagnosticsDetail = defaults.bool(forKey: Keys.showRemoteDiagnosticsDetail)
    }

    public func recordRecentLocalDirectory(_ path: String) {
        let standardized = (path as NSString).standardizingPath
        guard !standardized.isEmpty else { return }
        var list = recentLocalDirectories.filter { $0 != standardized }
        list.insert(standardized, at: 0)
        if list.count > 12 {
            list = Array(list.prefix(12))
        }
        recentLocalDirectories = list
    }

    public func clearRecentLocalDirectories() {
        recentLocalDirectories = []
    }

    /// Adjusts the pinned multi-pane download target index after a local pane is removed.
    /// Returns `-1` when the target should reset to "ask each time" (e.g. pinned pane removed or only 1 pane remains).
    public static func adjustedDownloadTarget(currentTarget: Int, removedPaneIndex: Int, remainingPaneCount: Int) -> Int {
        guard remainingPaneCount > 1, currentTarget >= 0 else { return -1 }
        if removedPaneIndex == currentTarget { return -1 }
        let shifted = removedPaneIndex < currentTarget ? (currentTarget - 1) : currentTarget
        return (shifted >= 0 && shifted < remainingPaneCount) ? shifted : -1
    }

    public static let knownTextPreviewExtensions: Set<String> = [
        "txt", "md", "log", "conf", "cfg", "ini", "json", "xml", "yaml", "yml",
        "csv", "py", "swift", "c", "h", "cpp", "js", "ts", "html", "css", "sh", "sql", "env"
    ]

    /// Guards preview editing so binary files (`.png`, `.pdf`, `.docx`, `.zip`, NUL-containing data) open in macOS default apps instead of raw text editor.
    public static func isLikelyTextData(_ data: Data, fileExtension: String) -> Bool {
        if data.isEmpty { return true }
        let ext = fileExtension.lowercased()
        let sampleLen = min(data.count, 8192)
        let prefix = data.prefix(sampleLen)
        if prefix.contains(0x00) {
            return false
        }
        if knownTextPreviewExtensions.contains(ext) {
            return true
        }
        guard data.count <= 256 * 1024 else { return false }
        var controlCount = 0
        for b in prefix {
            if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D && b != 0x0C {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(sampleLen) < 0.05
    }

    /// Resolves a user-typed local path (`~/...`, absolute path, or relative to `currentURL`).
    /// If the path points to a directory, returns `(dir, nil)`.
    /// If it points to an existing file, returns `(parentDir, fileURL)`.
    /// Returns `nil` if the path does not exist or is empty.
    public static func resolvePathInput(_ rawInput: String, relativeTo currentURL: URL) -> (directoryURL: URL, selectFileURL: URL?)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let candidateURL: URL
        if expanded.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidateURL = currentURL.appendingPathComponent(expanded).standardizedFileURL
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue {
            return (candidateURL, nil)
        } else {
            return (candidateURL.deletingLastPathComponent(), candidateURL)
        }
    }
}
