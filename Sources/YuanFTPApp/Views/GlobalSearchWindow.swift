import SwiftUI
import AppKit
import YuanFTPCore

// MARK: - Inline Remote Global Search Sub-Pane (Inside Right Column)

struct InlineRemoteGlobalSearchPane: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var session: RemotePaneSession
    @ObservedObject var settings: AppSettings

    @State private var selectedRemoteIDs: Set<String> = []
    @State private var showCompletedIndexBar: Bool = false
    @State private var topBarTier: PaneWidthTier = .wide

    private var isRemoteIndexFinishedAndIdle: Bool {
        session.isConnected && session.canListDirectory && !session.isBuildingRemoteIndex && !session.remoteIndexHasResumeCheckpoint && session.remoteIndexCompleted
    }

    private var shouldShowProgressBar: Bool {
        !isRemoteIndexFinishedAndIdle || showCompletedIndexBar
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if shouldShowProgressBar {
                progressBar
                Divider()
            }
            resultsTable
        }
        .onChange(of: session.isBuildingRemoteIndex) { _, building in
            if building {
                showCompletedIndexBar = false
            }
        }
        .onChange(of: session.remoteIndexCompleted) { _, completed in
            if completed {
                showCompletedIndexBar = false
            }
        }
        .onChange(of: session.id) { _, _ in
            showCompletedIndexBar = false
            selectedRemoteIDs.removeAll()
        }
        .onChange(of: session.globalRemoteSearchQuery) { _, _ in
            selectedRemoteIDs.removeAll()
        }
    }

    private var topBar: some View {
        HStack(spacing: topBarTier == .narrow ? 6 : 8) {
            Image(systemName: "magnifyingglass.circle.fill")
                .foregroundStyle(Color.accentColor)
            if topBarTier != .narrow {
                Text(settings.t("search.remoteInlineTitle"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()

                if vm.remotePanes.count > 1 {
                    Picker("", selection: remotePanePickerBinding) {
                        ForEach(Array(vm.remotePanes.enumerated()), id: \.element.id) { index, pane in
                            Text(vm.remotePaneDisplayLabel(at: index)).tag(pane.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                }
            }

            GlassSearchField(
                placeholder: settings.t("search.placeholderGlobal"),
                text: $session.globalRemoteSearchQuery,
                compact: true
            )
            .frame(minWidth: 80, maxWidth: .infinity)
            .onChange(of: session.globalRemoteSearchQuery) { _, _ in
                session.onGlobalRemoteSearchQueryChanged()
            }

            if isRemoteIndexFinishedAndIdle {
                remoteIndexReadyPill
            }

            remoteCloseButton
        }
        .padding(.horizontal, topBarTier == .narrow ? 10 : 14)
        .frame(height: 32)
        .background(.bar)
        .background(PaneWidthTierReader(narrowThreshold: 330, wideThreshold: 440, tier: $topBarTier))
    }

    private var remoteIndexReadyPill: some View {
        Button {
            showCompletedIndexBar.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
                Text(settings.t("search.indexReadyShort"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: showCompletedIndexBar ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .glassPill(cornerRadius: 6)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .persistentTooltip(settings.tf("search.indexComplete", session.remoteIndexDirectoryCount, session.remoteIndexItemCount))
    }

    private var remoteCloseButton: some View {
        Button {
            vm.showRemoteGlobalSearch = false
        } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(4)
        }
        .buttonStyle(.borderless)
        .persistentTooltip(settings.t("search.closePane"))
    }

    private var remotePanePickerBinding: Binding<UUID> {
        Binding(
            get: { vm.globalRemoteTargetPaneID ?? vm.activeRemotePaneID },
            set: { newID in
                vm.globalRemoteTargetPaneID = newID
                vm.selectRemotePane(newID)
                vm.remotePane(id: newID)?.onGlobalRemoteSearchQueryChanged()
            }
        )
    }

    private var progressBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                if !session.isConnected || !session.canListDirectory {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(settings.t("vm.connectFirst"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if session.isBuildingRemoteIndex {
                    ProgressView()
                        .controlSize(.mini)
                    Text(session.remoteIndexPhase == 2
                         ? settings.tf("search.indexingPhase2", session.remoteIndexPhaseDoneDirs, max(1, session.remoteIndexPhaseTotalDirs), session.remoteIndexItemCount)
                         : settings.tf("search.indexingPhase1", session.remoteIndexPhaseDoneDirs, max(1, session.remoteIndexPhaseTotalDirs), session.remoteIndexItemCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    if !session.remoteIndexCurrentPath.isEmpty {
                        Text(session.remoteIndexCurrentPath)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    remoteWorkerBadge
                    Text("\(Int((session.remoteIndexProgress * 100).rounded()))%")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .monospacedDigit()
                    Button {
                        session.stopRemoteIndexing()
                    } label: {
                        Text(settings.t("search.stopIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                } else if session.remoteIndexHasResumeCheckpoint {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(settings.tf("search.indexPaused", session.remoteIndexDirectoryCount, session.remoteIndexItemCount, session.remoteIndexPendingDirs))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button {
                        session.buildRemoteSearchIndex(resumeIfAvailable: true, forceRestart: false)
                    } label: {
                        Text(settings.t("search.resumeIndex"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 2)
                            .glassPill(isActive: true, cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    Button {
                        session.buildRemoteSearchIndex(priorityRoot: session.remotePath, includeGlobalRest: true, resumeIfAvailable: false, forceRestart: true)
                    } label: {
                        Text(settings.t("search.rebuildIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                } else if session.remoteIndexCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text(settings.tf("search.indexComplete", session.remoteIndexDirectoryCount, session.remoteIndexItemCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button {
                        showCompletedIndexBar = false
                        session.buildRemoteSearchIndex(priorityRoot: session.remotePath, includeGlobalRest: true, resumeIfAvailable: false, forceRestart: true)
                    } label: {
                        Text(settings.t("search.rebuildIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    Button {
                        showCompletedIndexBar = false
                    } label: {
                        Text(settings.t("search.collapseIndexBar"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(settings.tf("search.indexStats", session.remoteIndexDirectoryCount, session.remoteIndexItemCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button {
                        session.buildRemoteSearchIndex(priorityRoot: session.remotePath, includeGlobalRest: true, resumeIfAvailable: false, forceRestart: true)
                    } label: {
                        Text(session.remoteIndexDirectoryCount > 1 ? settings.t("search.rebuildIndex") : settings.t("search.buildIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    HoverHelpQuestionBadge(helpText: settings.t("settings.autoIndexOnConnect.hoverHelp"))
                }
            }

            if session.isBuildingRemoteIndex {
                ProgressView(value: session.remoteIndexProgress, total: 1.0)
                    .progressViewStyle(.linear)
            } else if session.remoteIndexHasResumeCheckpoint {
                ProgressView(value: session.remoteIndexProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.orange)
            } else if session.remoteIndexCompleted {
                ProgressView(value: 1.0, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.green)
            }

            if !session.remoteIndexServerLimitNote.isEmpty && (session.isBuildingRemoteIndex || session.remoteIndexHasResumeCheckpoint || showCompletedIndexBar) {
                HStack(spacing: 5) {
                    Image(systemName: session.remoteIndexActiveWorkers <= 2 ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(session.remoteIndexActiveWorkers <= 2 ? Color.orange : Color.secondary)
                    Text(session.remoteIndexServerLimitNote)
                        .font(.caption2)
                        .foregroundStyle(session.remoteIndexActiveWorkers <= 2 ? Color.orange : Color.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.04))
    }

    @ViewBuilder
    private var remoteWorkerBadge: some View {
        if session.remoteIndexIsS3BulkMode {
            Text(settings.t("search.workerBadgeS3Bulk"))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        } else if session.remoteIndexServerLimited {
            HStack(spacing: 2.5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5))
                Text(settings.tf("search.workerBadgeLimited", max(1, session.remoteIndexActiveWorkers)))
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(session.remoteIndexActiveWorkers <= 2 ? Color.orange : Color.accentColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background((session.remoteIndexActiveWorkers <= 2 ? Color.orange : Color.accentColor).opacity(0.14), in: Capsule())
            .persistentTooltip(session.remoteIndexServerLimitNote)
        } else if session.remoteIndexActiveWorkers > 0 {
            let label = (session.remoteIndexConcurrencyModeActive == .manual)
                ? settings.tf("search.workerBadgeManual", session.remoteIndexActiveWorkers)
                : settings.tf("search.workerBadgeAuto", session.remoteIndexActiveWorkers)
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        }
    }

    private var resultsTable: some View {
        let queryEmpty = session.globalRemoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hits = session.globalRemoteSearchResults
        let normRoot = ListingParser.normalizeRemotePath(session.remotePath)

        return ZStack {
            Table(of: RemoteItem.self, selection: $selectedRemoteIDs) {
                TableColumn(settings.t("common.col.name")) { item in
                    let inCurrent = (normRoot != "/") && (item.path == normRoot || item.path.hasPrefix(normRoot + "/"))
                    let rowContent = HStack(spacing: 6) {
                        Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                            .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                if inCurrent {
                                    Text(settings.t("search.inCurrentBadge"))
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                                }
                                Text(ListingParser.parentRemotePath(of: item.path))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())

                    if item.isDirectory && !item.isSymlink {
                        RemoteFolderDropRowView(targetRemoteDir: item.path, session: session, vm: vm) {
                            rowContent
                        }
                    } else {
                        rowContent
                    }
                }
                .width(min: 110, ideal: 320)

                TableColumn(settings.t("common.col.size")) { item in
                    Text(item.formattedSize)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 65, ideal: 80, max: 105)

                TableColumn(settings.t("common.col.modifiedLocal")) { item in
                    Text(TimeCalibrator.formatLocal(item.modifiedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 110, ideal: 130, max: 160)
            } rows: {
                ForEach(session.isConnected && session.canListDirectory ? hits : []) { item in
                    TableRow(item)
                        .itemProvider {
                            let dragged = selectedRemoteIDs.contains(item.id)
                                ? hits.filter { selectedRemoteIDs.contains($0.id) }
                                : [item]
                            return DragPayloadHelper.makeRemoteItemProvider(
                                windowID: vm.windowID,
                                remotePaneID: session.id,
                                primaryItem: item,
                                allItems: dragged
                            )
                        }
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: RemoteItem.ID.self) { ids in
                let targets = hits.filter { ids.contains($0.id) }
                if targets.count == 1, let item = targets.first {
                    if item.isDirectory {
                        Button(settings.t("local.openFolder")) {
                            Task { await session.loadRemoteDirectory(path: item.path) }
                        }
                        Button(settings.t("remote.downloadFolder")) {
                            session.requestDownloads(items: [item])
                        }
                        let subscribed = session.isFolderSubscribed(item.path)
                        Button {
                            session.toggleFolderSubscription(item: item)
                        } label: {
                            Label(
                                subscribed ? settings.t("sub.unsubscribeFolder") : settings.t("sub.subscribeFolder"),
                                systemImage: subscribed ? "bell.slash" : "bell.badge"
                            )
                        }
                    } else {
                        Button(settings.t("remote.downloadHere")) {
                            session.requestDownloads(items: [item])
                        }
                        if session.activeProfile?.protocolType != .tftp && item.size >= 512 * 1024 {
                            Button(settings.tf("remote.fastDownload", settings.multiEndpointCount)) {
                                session.requestDownloads(items: [item], useMultiEndpoint: true)
                            }
                        }
                        if item.size < 1_048_576 {
                            Button(settings.t("remote.previewEdit")) {
                                Task { await session.openPreviewOrEdit(item: item) }
                            }
                        }
                    }
                    Button(settings.t("search.jumpToParent")) {
                        Task { await session.jumpToRemoteParent(of: item) }
                    }
                    Button(settings.t("remote.copyPath")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.path, forType: .string)
                        vm.showToast(item.path)
                    }
                } else if targets.count > 1 {
                    Button(settings.tf("remote.downloadSelected", targets.count)) {
                        session.requestDownloads(items: targets)
                    }
                }
            } primaryAction: { ids in
                guard session.isConnected && session.canListDirectory else {
                    vm.showToast(settings.t("vm.connectFirst"))
                    return
                }
                let targets = hits.filter { ids.contains($0.id) }
                if targets.count > 1 {
                    session.requestDownloads(items: targets.filter { !$0.isDirectory || !$0.isSymlink })
                } else if let single = targets.first {
                    if single.isDirectory {
                        Task { await session.loadRemoteDirectory(path: single.path) }
                    } else {
                        session.requestDownloads(items: [single])
                    }
                }
            }

            if !session.isConnected || !session.canListDirectory {
                Text(settings.t("vm.connectFirst"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if queryEmpty {
                Text(settings.t("search.promptEmpty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if hits.isEmpty && !session.isBuildingRemoteIndex {
                Text(settings.t("remote.emptyFiltered"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .background(TableScrollerStabilizer())
    }
}

// MARK: - Inline Local Global Search Sub-Pane (Inside Left Column)

struct InlineLocalGlobalSearchPane: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    @State private var selectedLocalIDs: Set<String> = []
    @State private var showCompletedIndexBar: Bool = false
    @State private var topBarTier: PaneWidthTier = .wide

    private var isLocalIndexFinishedAndIdle: Bool {
        !vm.isBuildingLocalIndex && !vm.localIndexPaused && vm.globalLocalSearchCompleted
    }

    private var shouldShowProgressBar: Bool {
        !isLocalIndexFinishedAndIdle || showCompletedIndexBar
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if shouldShowProgressBar {
                progressBar
                Divider()
            }
            resultsTable
        }
        .onChange(of: vm.isBuildingLocalIndex) { _, building in
            if building {
                showCompletedIndexBar = false
            }
        }
        .onChange(of: vm.globalLocalSearchCompleted) { _, completed in
            if completed {
                showCompletedIndexBar = false
            }
        }
        .onChange(of: vm.globalLocalTargetPaneID) { _, _ in
            selectedLocalIDs.removeAll()
        }
        .onChange(of: vm.globalLocalSearchQuery) { _, _ in
            selectedLocalIDs.removeAll()
        }
    }

    private var topBar: some View {
        HStack(spacing: topBarTier == .narrow ? 6 : 8) {
            Image(systemName: "magnifyingglass.circle.fill")
                .foregroundStyle(Color.accentColor)
            if topBarTier != .narrow {
                Text(settings.t("search.localInlineTitle"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()

                if vm.localPanes.count > 1 {
                    Picker("", selection: localPanePickerBinding) {
                        ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, pane in
                            Text(vm.paneDisplayLabel(at: index)).tag(pane.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 140)
                }
            }

            GlassSearchField(
                placeholder: settings.t("search.placeholderGlobal"),
                text: $vm.globalLocalSearchQuery,
                compact: true
            )
            .frame(minWidth: 80, maxWidth: .infinity)
            .onChange(of: vm.globalLocalSearchQuery) { _, _ in
                vm.triggerGlobalLocalSearch()
            }

            if isLocalIndexFinishedAndIdle {
                localIndexReadyPill
            }

            localCloseButton
        }
        .padding(.horizontal, topBarTier == .narrow ? 10 : 14)
        .frame(height: 32)
        .background(.bar)
        .background(PaneWidthTierReader(narrowThreshold: 330, wideThreshold: 440, tier: $topBarTier))
    }

    private var localIndexReadyPill: some View {
        Button {
            showCompletedIndexBar.toggle()
        } label: {
            HStack(spacing: 4) {
                if vm.isSearchingGlobalLocal {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                Text(settings.t("search.indexReadyShort"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: showCompletedIndexBar ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .glassPill(cornerRadius: 6)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .persistentTooltip(settings.tf("search.localIndexComplete", vm.globalLocalSearchScannedCount))
    }

    private var localCloseButton: some View {
        Button {
            vm.showLocalGlobalSearch = false
        } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(4)
        }
        .buttonStyle(.borderless)
        .persistentTooltip(settings.t("search.closePane"))
    }

    private var localPanePickerBinding: Binding<UUID> {
        Binding(
            get: { vm.globalLocalTargetPaneID ?? vm.activeLocalPaneID },
            set: { newID in
                vm.globalLocalTargetPaneID = newID
                vm.triggerGlobalLocalSearch()
            }
        )
    }

    private var progressBar: some View {
        let targetURL = vm.targetLocalPaneForGlobalSearch()?.directoryURL ?? vm.primaryLocalDirectoryURL
        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                if vm.isBuildingLocalIndex {
                    ProgressView()
                        .controlSize(.mini)
                    Text(vm.localIndexPhase == 1
                         ? settings.tf("search.localIndexingPhase1", vm.globalLocalSearchScannedCount)
                         : settings.tf("search.localIndexingPhase2", vm.globalLocalSearchScannedCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    if !vm.localIndexCurrentPath.isEmpty {
                        Text(vm.localIndexCurrentPath)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text("\(Int((vm.globalLocalSearchProgress * 100).rounded()))%")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .monospacedDigit()
                    Button {
                        vm.stopLocalIndexing()
                    } label: {
                        Text(settings.t("search.stopIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                } else if vm.localIndexPaused {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(settings.tf("search.localIndexPaused", vm.globalLocalSearchScannedCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button {
                        vm.resumeLocalSearchIndex()
                    } label: {
                        Text(settings.t("search.resumeIndex"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 2)
                            .glassPill(isActive: true, cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    Button {
                        vm.rebuildLocalSearchIndex()
                    } label: {
                        Text(settings.t("search.rebuildLocalIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    HoverHelpQuestionBadge(helpText: settings.t("settings.autoBuildLocalIndex.hoverHelp"))
                } else if vm.globalLocalSearchCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text(settings.tf("search.localIndexComplete", vm.globalLocalSearchScannedCount))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button {
                        showCompletedIndexBar = false
                        vm.rebuildLocalSearchIndex()
                    } label: {
                        Text(settings.t("search.rebuildLocalIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    Button {
                        showCompletedIndexBar = false
                    } label: {
                        Text(settings.t("search.collapseIndexBar"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                } else {
                    if vm.isSearchingGlobalLocal {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "internaldrive")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(targetURL.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        vm.rebuildLocalSearchIndex()
                    } label: {
                        Text(settings.t("search.rebuildLocalIndex"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .glassPill(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    HoverHelpQuestionBadge(helpText: settings.t("settings.autoBuildLocalIndex.hoverHelp"))
                }
            }

            if vm.isBuildingLocalIndex {
                ProgressView(value: vm.globalLocalSearchProgress, total: 1.0)
                    .progressViewStyle(.linear)
            } else if vm.localIndexPaused {
                ProgressView(value: vm.globalLocalSearchProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.orange)
            } else if vm.globalLocalSearchCompleted {
                ProgressView(value: 1.0, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.green)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.04))
    }

    private var resultsTable: some View {
        let queryEmpty = vm.globalLocalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hits = vm.globalLocalSearchResults

        return ZStack {
            Table(of: LocalFileItem.self, selection: $selectedLocalIDs) {
                TableColumn(settings.t("common.col.name")) { item in
                    let rowContent = HStack(spacing: 6) {
                        Image(nsImage: LocalFileIconCache.icon(for: item.url, isDirectory: item.isDirectory))
                            .resizable()
                            .frame(width: 16, height: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                if item.isInCurrentFolder {
                                    Text(settings.t("search.inCurrentBadge"))
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                                }
                                if let rel = item.relativePath, !rel.isEmpty {
                                    Text(rel)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())

                    if item.isDirectory {
                        LocalFolderDropRowView(folderURL: item.url, vm: vm) {
                            rowContent
                        }
                    } else {
                        rowContent
                    }
                }
                .width(min: 110, ideal: 280)

                TableColumn(settings.t("common.col.size")) { item in
                    Text(item.formattedSize)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 60, ideal: 78, max: 100)

                TableColumn(settings.t("common.col.modified")) { item in
                    Text(TimeCalibrator.formatLocal(item.modifiedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 105, ideal: 125, max: 155)
            } rows: {
                ForEach(hits) { item in
                    TableRow(item)
                        .itemProvider {
                            let dragged = selectedLocalIDs.contains(item.id)
                                ? hits.filter { selectedLocalIDs.contains($0.id) }
                                : [item]
                            return DragPayloadHelper.makeLocalItemProvider(
                                primaryURL: item.url,
                                allURLs: dragged.map(\.url)
                            )
                        }
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: LocalFileItem.ID.self) { ids in
                let targets = hits.filter { ids.contains($0.id) }
                if !targets.isEmpty {
                    let connectedPanes = vm.connectedRemotePanes
                    if connectedPanes.count == 1, let singleRemote = connectedPanes.first {
                        Button(targets.count == 1 ? settings.t("local.uploadToRight") : settings.tf("local.uploadMultiToRight", targets.count)) {
                            vm.enqueueUploads(urls: targets.map(\.url), targetPaneID: singleRemote.id)
                        }
                    } else if connectedPanes.count > 1 {
                        Menu(targets.count == 1 ? settings.t("local.uploadToRight") : settings.tf("local.uploadMultiToRight", targets.count)) {
                            ForEach(Array(vm.remotePanes.enumerated()), id: \.element.id) { index, rPane in
                                if rPane.isConnected {
                                    Button(settings.tf("remote.toPane", vm.remotePaneDisplayLabel(at: index))) {
                                        vm.enqueueUploads(urls: targets.map(\.url), targetPaneID: rPane.id)
                                    }
                                }
                            }
                        }
                    }
                    if targets.count == 1, let single = targets.first {
                        Button(single.isDirectory ? settings.t("local.openFolder") : settings.t("local.openFile")) {
                            if single.isDirectory {
                                let targetPaneID = vm.targetLocalPaneForGlobalSearch()?.id ?? vm.activeLocalPaneID
                                vm.navigateLocalPane(id: targetPaneID, to: single.url)
                            } else {
                                NSWorkspace.shared.open(single.url)
                            }
                        }
                        Button(settings.t("search.jumpToParent")) {
                            let targetPaneID = vm.targetLocalPaneForGlobalSearch()?.id ?? vm.activeLocalPaneID
                            vm.navigateLocalPane(id: targetPaneID, to: single.url.deletingLastPathComponent(), selectFileURL: single.url)
                        }
                    }
                    Button(settings.t("local.revealInFinder")) {
                        NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url))
                    }
                }
            } primaryAction: { ids in
                let targets = hits.filter { ids.contains($0.id) }
                if targets.count > 1 {
                    for t in targets where !t.isDirectory {
                        NSWorkspace.shared.open(t.url)
                    }
                } else if let single = targets.first {
                    if single.isDirectory {
                        let targetPaneID = vm.targetLocalPaneForGlobalSearch()?.id ?? vm.activeLocalPaneID
                        vm.navigateLocalPane(id: targetPaneID, to: single.url)
                    } else {
                        NSWorkspace.shared.open(single.url)
                    }
                }
            }

            if queryEmpty {
                Text(settings.t("search.promptEmpty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if hits.isEmpty && !vm.isSearchingGlobalLocal {
                Text(settings.t("remote.emptyFiltered"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .background(TableScrollerStabilizer())
    }
}
