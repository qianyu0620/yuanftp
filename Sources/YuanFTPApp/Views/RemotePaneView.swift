import SwiftUI
import AppKit
import UniformTypeIdentifiers
import YuanFTPCore

struct RemotePaneView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        Group {
            if vm.showRemoteGlobalSearch {
                ResizableSplitView(axis: .vertical, initialRatio: 0.56, minLeading: 200, minTrailing: 170) {
                    multiRemotePaneContainer
                } trailing: {
                    InlineRemoteGlobalSearchPane(
                        vm: vm,
                        session: vm.targetRemotePaneForGlobalSearch(),
                        settings: settings
                    )
                }
            } else {
                multiRemotePaneContainer
            }
        }
    }

    // MARK: - Adaptive 1–4 Side-by-Side Remote Panes

    @ViewBuilder
    private var multiRemotePaneContainer: some View {
        let panes = vm.remotePanes
        let isGrid = (settings.remotePaneLayoutMode == "grid")

        if panes.count == 1 {
            SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: false)
        } else if panes.count == 2 {
            if isGrid {
                ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 260, minTrailing: 260) {
                    SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: true)
                } trailing: {
                    SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: true)
                }
            } else {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 160, minTrailing: 160) {
                    SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: false)
                } trailing: {
                    SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: false)
                }
            }
        } else if panes.count == 3 {
            if isGrid {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 160, minTrailing: 160) {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 240, minTrailing: 240) {
                        SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: true)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: true)
                    }
                } trailing: {
                    SingleRemotePaneCard(vm: vm, session: panes[2], settings: settings, paneIndex: 2, isCompact: false)
                }
            } else {
                ResizableSplitView(axis: .vertical, initialRatio: 1.0 / 3.0, minLeading: 130, minTrailing: 260) {
                    SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: false)
                } trailing: {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 130, minTrailing: 130) {
                        SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: false)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[2], settings: settings, paneIndex: 2, isCompact: false)
                    }
                }
            }
        } else {
            if isGrid {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 160, minTrailing: 160) {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 240, minTrailing: 240) {
                        SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: true)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: true)
                    }
                } trailing: {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 240, minTrailing: 240) {
                        SingleRemotePaneCard(vm: vm, session: panes[2], settings: settings, paneIndex: 2, isCompact: true)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[3], settings: settings, paneIndex: 3, isCompact: true)
                    }
                }
            } else {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 220, minTrailing: 220) {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 110, minTrailing: 110) {
                        SingleRemotePaneCard(vm: vm, session: panes[0], settings: settings, paneIndex: 0, isCompact: false)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[1], settings: settings, paneIndex: 1, isCompact: false)
                    }
                } trailing: {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 110, minTrailing: 110) {
                        SingleRemotePaneCard(vm: vm, session: panes[2], settings: settings, paneIndex: 2, isCompact: false)
                    } trailing: {
                        SingleRemotePaneCard(vm: vm, session: panes[3], settings: settings, paneIndex: 3, isCompact: false)
                    }
                }
            }
        }
    }
}

// MARK: - Single Remote Pane Card

private struct SingleRemotePaneCard: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var session: RemotePaneSession
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow
    let paneIndex: Int
    let isCompact: Bool

    @State private var showDiffPopover = false
    @State private var isDropTargeted = false
    @State private var cardWidthTier: PaneWidthTier = .wide
    @State private var isEditingPath = false
    @State private var showInlineFilter = false
    @State private var showLoadingOverlay = false
    @FocusState private var isPathFieldFocused: Bool
    @FocusState private var isFilterFieldFocused: Bool

    private var isMultiPane: Bool { vm.remotePanes.count > 1 }
    private var isPaneFocused: Bool { vm.focusedSide == .remote && vm.activeRemotePaneID == session.id }

    var body: some View {
        VStack(spacing: 0) {
            remoteFinderHeaderBar
            if !session.isConnected {
                disconnectedPlaceholder
            } else if session.activeProfile?.protocolType == .tftp {
                tftpPanel
            } else {
                connectedBrowser
            }
        }
        .contentShape(Rectangle())
        .background(PaneWidthTierReader(narrowThreshold: 290, wideThreshold: 450, tier: $cardWidthTier))
        .simultaneousGesture(TapGesture().onEnded {
            vm.selectRemotePane(session.id)
        })
        .onDrop(of: [DragPayloadHelper.localDragUTI, .fileURL], isTargeted: $isDropTargeted) { providers in
            guard session.isConnected else { return false }
            vm.selectRemotePane(session.id)
            DragPayloadHelper.loadLocalDropURLs(from: providers) { urls in
                if session.activeProfile?.protocolType == .tftp && urls.count == 1 {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: urls[0].path, isDirectory: &isDir), !isDir.boolValue {
                        Task { await session.tftpPush(localURL: urls[0]) }
                        return
                    }
                }
                session.enqueueUploads(urls: urls)
            }
            return true
        }
        .onChange(of: session.remotePath) { _, _ in
            isEditingPath = false
            showInlineFilter = false
            showDiffPopover = false
        }
        .onChange(of: session.isConnected) { _, _ in
            isEditingPath = false
            showInlineFilter = false
            showDiffPopover = false
        }
        .onChange(of: session.activeProfile?.id) { _, _ in
            isEditingPath = false
            showInlineFilter = false
            showDiffPopover = false
        }
        .overlay {
            if isDropTargeted && session.isConnected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08))
                    .overlay(
                        Label(settings.tf("remote.dropHint", session.remotePath), systemImage: "arrow.up.circle.fill")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1.25))
                    )
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    private var remoteFinderHeaderBar: some View {
        let isNarrow = (cardWidthTier == .narrow)
        let filteringActive = session.isConnected && session.canListDirectory && (showInlineFilter || !session.remoteSearchQuery.isEmpty)
        return HStack(spacing: isNarrow ? 2 : 4) {
            HStack(spacing: 1) {
                FinderNavIconButton(
                    systemImage: "chevron.left",
                    isDisabled: !session.isConnected || !session.canGoBack,
                    compact: isNarrow,
                    helpText: settings.t("common.back")
                ) {
                    Task { await session.navigateBackRemote() }
                }
                FinderNavIconButton(
                    systemImage: "chevron.right",
                    isDisabled: !session.isConnected || !session.canGoForward,
                    compact: isNarrow,
                    helpText: settings.t("common.forward")
                ) {
                    Task { await session.navigateForwardRemote() }
                }
            }

            serverQuickMenu

            if !session.isConnected {
                Text(settings.t("remote.disconnected"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else if session.activeProfile?.protocolType == .tftp {
                Text("\(session.activeProfile?.displayTitle ?? "TFTP") · UDP")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else if isEditingPath {
                HStack(spacing: 4) {
                    TextField(settings.t("remote.pathPlaceholder"), text: $session.remotePathInput)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .focused($isPathFieldFocused)
                        .onSubmit {
                            isEditingPath = false
                            Task { await session.loadRemoteDirectory(path: session.remotePathInput) }
                        }
                        .onExitCommand {
                            session.remotePathInput = session.remotePath
                            isEditingPath = false
                        }
                        .onChange(of: isPathFieldFocused) { oldFocused, newFocused in
                            if oldFocused && !newFocused && isEditingPath {
                                session.remotePathInput = session.remotePath
                                isEditingPath = false
                            }
                        }
                    Button {
                        session.remotePathInput = session.remotePath
                        isEditingPath = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if isNarrow && filteringActive {
                remoteInlineFilterControl
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                remoteInlineBreadcrumbView
            }

            if session.isConnected && session.canListDirectory && !(isNarrow && filteringActive) {
                if filteringActive {
                    remoteInlineFilterControl
                } else {
                    FinderNavIconButton(
                        systemImage: "magnifyingglass",
                        isActive: filteringActive,
                        compact: isNarrow,
                        helpText: settings.t("search.currentFolderHelp")
                    ) {
                        vm.selectRemotePane(session.id)
                        isEditingPath = false
                        showInlineFilter = true
                        DispatchQueue.main.async { isFilterFieldFocused = true }
                    }
                }
                FinderGlobalSearchButton(
                    compact: isNarrow,
                    isActive: vm.showRemoteGlobalSearch && (vm.globalRemoteTargetPaneID ?? vm.activeRemotePaneID) == session.id,
                    helpText: settings.t("search.remoteGlobalBtnHelp")
                ) {
                    let isTargetOpen = vm.showRemoteGlobalSearch && (vm.globalRemoteTargetPaneID ?? vm.activeRemotePaneID) == session.id
                    let q = session.remoteSearchQuery
                    if isTargetOpen && q.isEmpty {
                        vm.showRemoteGlobalSearch = false
                    } else {
                        if !q.isEmpty {
                            session.remoteSearchQuery = ""
                        }
                        showInlineFilter = false
                        vm.selectRemotePane(session.id)
                        vm.openRemoteGlobalSearch(initialQuery: q, paneID: session.id)
                    }
                }
            }

            if session.isConnected && session.canListDirectory && (!session.subscribedFoldersForCurrentServer.isEmpty || session.isCheckingSubscriptions) {
                let hasSubAlerts = !session.changedSubscriptionResults.isEmpty
                Button {
                    vm.openSubscriptionSheet(paneID: session.id)
                } label: {
                    Group {
                        if session.isCheckingSubscriptions {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: hasSubAlerts ? "bell.badge.fill" : "bell.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(hasSubAlerts ? Color.orange : Color.secondary)
                        }
                    }
                    .frame(width: isNarrow ? 18 : 20, height: 22)
                }
                .buttonStyle(.plain)
                .persistentTooltip(
                    hasSubAlerts
                        ? settings.tf("sub.bannerSummary", session.changedSubscriptionResults.count, session.totalSubscriptionUpdateCount)
                        : settings.t("sub.manageMenu")
                )
            }

            remoteNewPaneIconMenu
            remoteMoreActionsMenu

            if isMultiPane {
                FinderNavIconButton(
                    systemImage: "xmark",
                    compact: isNarrow,
                    helpText: settings.t("remote.closePane")
                ) {
                    vm.closeRemotePane(id: session.id)
                }
            }
        }
        .padding(.horizontal, isNarrow ? 4 : 6)
        .frame(height: 28)
        .finderNavCapsule(isFocused: isPaneFocused)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.bar)
    }

    private var serverQuickMenu: some View {
        Menu {
            if session.isConnected && session.canListDirectory {
                Button {
                    Task { await session.loadRemoteDirectory(path: "/") }
                } label: {
                    Label(settings.t("remote.root"), systemImage: "externaldrive")
                }
                Divider()
            }
            Button {
                vm.presentNewConnection(defaultProtocol: .ftp, targetPaneID: session.id)
            } label: {
                Label(settings.t("menu.newConnection"), systemImage: "plus.circle")
            }
            if !vm.profiles.isEmpty {
                Divider()
                ForEach(vm.profiles) { profile in
                    Button {
                        vm.selectRemotePane(session.id)
                        Task { await session.connect(to: profile) }
                    } label: {
                        Label(profile.displayTitle, systemImage: profile.protocolType.iconName)
                    }
                }
            }
            if session.isConnected {
                Divider()
                Button(settings.t("common.disconnect")) {
                    Task { await session.disconnect() }
                }
            }
        } label: {
            Image(systemName: session.isConnected ? "externaldrive.fill.badge.checkmark" : "externaldrive.connected.to.line.below")
                .font(.system(size: 12))
                .foregroundStyle(session.isConnected ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .persistentTooltip(settings.t("remote.switchServer"))
    }

    private var remoteInlineBreadcrumbView: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        HStack(spacing: 3) {
                            Button {
                                Task { await session.loadRemoteDirectory(path: "/") }
                            } label: {
                                Text(session.activeProfile?.displayTitle ?? settings.t("remote.root"))
                                    .font(.caption.weight(session.remotePath == "/" ? .semibold : .regular))
                                    .foregroundStyle(session.remotePath == "/" ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)

                            ForEach(breadcrumbSegments, id: \.path) { seg in
                                Image(systemName: "arrowtriangle.right.fill")
                                    .font(.system(size: 6))
                                    .foregroundStyle(.tertiary)
                                Button {
                                    Task { await session.loadRemoteDirectory(path: seg.path) }
                                } label: {
                                    Text(seg.name)
                                        .font(.caption.weight(seg.path == session.remotePath ? .semibold : .regular))
                                        .foregroundStyle(seg.path == session.remotePath ? Color.primary : Color.secondary)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 8)

                        Color.clear
                            .frame(width: 1, height: 1)
                            .id("__REMOTE_BC_END__")
                    }
                    .frame(minWidth: max(0, geo.size.width), minHeight: geo.size.height, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        vm.selectRemotePane(session.id)
                        session.remotePathInput = session.remotePath
                        isEditingPath = true
                        DispatchQueue.main.async { isPathFieldFocused = true }
                    }
                }
                .scrollIndicators(.never)
                .onAppear {
                    proxy.scrollTo("__REMOTE_BC_END__", anchor: .trailing)
                }
                .onChange(of: session.remotePath) { _, _ in
                    proxy.scrollTo("__REMOTE_BC_END__", anchor: .trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var remoteInlineFilterControl: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(settings.t("search.currentFolderPlaceholder"), text: $session.remoteSearchQuery)
                .textFieldStyle(.plain)
                .font(.caption)
                .focused($isFilterFieldFocused)
                .frame(minWidth: cardWidthTier == .narrow ? 44 : 104, maxWidth: cardWidthTier == .narrow ? .infinity : 148)
                .onExitCommand {
                    session.remoteSearchQuery = ""
                    showInlineFilter = false
                }
            Button {
                session.remoteSearchQuery = ""
                showInlineFilter = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6)
        .frame(height: 20)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.9), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
    }

    private var remoteNewPaneIconMenu: some View {
        Menu {
            Button {
                vm.addRemotePane()
            } label: {
                Label(settings.t("remote.newBlankPane"), systemImage: "plus.rectangle")
            }

            if session.isConnected, let prof = session.activeProfile {
                Button {
                    vm.addRemotePane(connectProfile: prof, initialPath: session.remotePath)
                } label: {
                    Label(settings.t("remote.duplicatePane"), systemImage: "plus.square.on.square")
                }
                Button {
                    openWindow(id: "workspace", value: WorkspaceLaunchRequest(connectProfileID: prof.id, initialPath: session.remotePath))
                } label: {
                    Label(settings.t("remote.openInNewWindow"), systemImage: "macwindow.on.rectangle")
                }
            }

            Button {
                openWindow(id: "workspace", value: WorkspaceLaunchRequest())
            } label: {
                Label(settings.t("window.newWindow"), systemImage: "macwindow.badge.plus")
            }

            if !vm.profiles.isEmpty {
                Divider()
                Section(settings.t("remote.openBookmarkInPane")) {
                    ForEach(vm.profiles) { profile in
                        Button {
                            vm.addRemotePane(connectProfile: profile)
                        } label: {
                            Label(profile.displayTitle, systemImage: profile.protocolType.iconName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.82))
                .frame(width: 18, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .persistentTooltip(settings.t("remote.newPane.help"))
    }

    private var remoteMoreActionsMenu: some View {
        Menu {
            if session.isConnected && session.canListDirectory {
                menuCheckItem(
                    settings.t("search.openWindow"),
                    isOn: vm.showRemoteGlobalSearch && (vm.globalRemoteTargetPaneID ?? vm.activeRemotePaneID) == session.id
                ) {
                    if vm.showRemoteGlobalSearch && (vm.globalRemoteTargetPaneID ?? vm.activeRemotePaneID) == session.id {
                        vm.showRemoteGlobalSearch = false
                    } else {
                        vm.openRemoteGlobalSearch(paneID: session.id)
                    }
                }
                Button {
                    session.remotePathInput = session.remotePath
                    isEditingPath = true
                    DispatchQueue.main.async { isPathFieldFocused = true }
                } label: {
                    Label(settings.t("common.editPath"), systemImage: "text.cursor")
                }
                Button {
                    vm.presentNewRemoteFolder(paneID: session.id)
                } label: {
                    Label(settings.t("remote.newFolder"), systemImage: "folder.badge.plus")
                }
                Button {
                    Task { await session.scanSubfolderUpdates() }
                } label: {
                    Label(settings.t("toolbar.scanUpdates"), systemImage: "sparkle.magnifyingglass")
                }
                .disabled(session.isScanningSubfolders)
                Button {
                    vm.openSubscriptionSheet(paneID: session.id)
                } label: {
                    Label(settings.t("sub.manageMenu"), systemImage: "bell.badge")
                }
                Button {
                    Task { await session.navigateUpRemote() }
                } label: {
                    Label(settings.t("common.parentDir"), systemImage: "chevron.up")
                }
                .disabled(session.remotePath == "/")
                Button {
                    Task { await session.refreshRemote() }
                } label: {
                    Label(settings.t("common.refresh"), systemImage: "arrow.clockwise")
                }

                Divider()

                Menu(settings.t("conn.remoteEncoding")) {
                    ForEach(RemoteEncodingOption.allCases) { opt in
                        menuCheckItem(opt.displayName, isOn: session.encodingOverride == opt) {
                            session.setEncodingOverride(opt)
                        }
                    }
                }

                Menu(settings.t("sort.menu")) {
                    menuCheckItem(settings.t("sort.default"), isOn: session.remoteSortField == .defaultOrder) {
                        session.remoteSortField = .defaultOrder
                        session.remoteSortAscending = true
                    }
                    Divider()
                    menuCheckItem("\(settings.t("sort.byName")) (\(settings.t("sort.asc")))", isOn: session.remoteSortField == .name && session.remoteSortAscending) {
                        session.remoteSortField = .name
                        session.remoteSortAscending = true
                    }
                    menuCheckItem("\(settings.t("sort.byName")) (\(settings.t("sort.desc")))", isOn: session.remoteSortField == .name && !session.remoteSortAscending) {
                        session.remoteSortField = .name
                        session.remoteSortAscending = false
                    }
                    menuCheckItem("\(settings.t("sort.bySize")) (\(settings.t("sort.asc")))", isOn: session.remoteSortField == .size && session.remoteSortAscending) {
                        session.remoteSortField = .size
                        session.remoteSortAscending = true
                    }
                    menuCheckItem("\(settings.t("sort.bySize")) (\(settings.t("sort.desc")))", isOn: session.remoteSortField == .size && !session.remoteSortAscending) {
                        session.remoteSortField = .size
                        session.remoteSortAscending = false
                    }
                    menuCheckItem("\(settings.t("sort.byModified")) (\(settings.t("sort.asc")))", isOn: session.remoteSortField == .modified && session.remoteSortAscending) {
                        session.remoteSortField = .modified
                        session.remoteSortAscending = true
                    }
                    menuCheckItem("\(settings.t("sort.byModified")) (\(settings.t("sort.desc")))", isOn: session.remoteSortField == .modified && !session.remoteSortAscending) {
                        session.remoteSortField = .modified
                        session.remoteSortAscending = false
                    }
                }

                Button {
                    session.calculateRemoteFolderSizes()
                } label: {
                    Label(settings.t("common.calcAllFolderSizes"), systemImage: "internaldrive")
                }

                if vm.localPanes.count >= 2 {
                    Menu(settings.t("remote.askTarget")) {
                        menuCheckItem(
                            settings.t("remote.askEachTime"),
                            isOn: settings.multiPaneDownloadTarget < 0 || settings.multiPaneDownloadTarget >= vm.localPanes.count
                        ) {
                            settings.multiPaneDownloadTarget = -1
                        }
                        Divider()
                        ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, _ in
                            menuCheckItem(
                                vm.paneDisplayLabel(at: index),
                                isOn: settings.multiPaneDownloadTarget == index
                            ) {
                                settings.multiPaneDownloadTarget = index
                            }
                        }
                    }
                }

                menuCheckItem(settings.t("remote.diagShort"), isOn: settings.showRemoteDiagnosticsDetail) {
                    settings.showRemoteDiagnosticsDetail.toggle()
                }

                Divider()
            }

            if vm.remotePanes.count >= 2 {
                Button(settings.t("remote.toggleLayout")) {
                    settings.remotePaneLayoutMode = (settings.remotePaneLayoutMode == "grid") ? "stack" : "grid"
                }
            }

            if session.isConnected {
                Button(settings.t("common.disconnect")) {
                    Task { await session.disconnect() }
                }
            } else {
                Button(settings.t("remote.connectServer")) {
                    vm.presentNewConnection(defaultProtocol: .ftp, targetPaneID: session.id)
                }
            }

            if isMultiPane {
                Divider()
                Button(settings.t("remote.closePane"), role: .destructive) {
                    vm.closeRemotePane(id: session.id)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.75))
                .frame(width: 20, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .persistentTooltip(settings.t("common.moreActions"))
    }

    // MARK: - Disconnected State

    private var disconnectedPlaceholder: some View {
        let hasSubs = !vm.subscriptionStore.allSubscriptions().isEmpty
        return VStack(spacing: 0) {
            if hasSubs && (vm.isCheckingAllSubscriptions || vm.showGlobalSubscriptionBanner) {
                disconnectedGlobalSubscriptionBanner
                Divider()
            }
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "externaldrive.badge.wifi")
                    .font(.system(size: isCompact ? 34 : 44))
                    .foregroundStyle(.secondary)
                Text(settings.t("remote.disconnected"))
                    .font(isCompact ? .callout.weight(.semibold) : .title3.weight(.semibold))
                Text(settings.t("remote.disconnectedHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)

                HStack(spacing: 10) {
                    Button {
                        vm.presentNewConnection(defaultProtocol: .ftp, targetPaneID: session.id)
                    } label: {
                        Label(settings.t("remote.connectServer"), systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(isCompact ? .small : .large)
                    .disabled(session.isConnecting)

                    if !isMultiPane {
                        Button {
                            vm.showSettingsSheet = true
                        } label: {
                            Label(settings.t("common.settings"), systemImage: "gearshape")
                        }
                        .controlSize(.large)
                    }
                }

                if !vm.profiles.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(vm.profiles.prefix(4)) { profile in
                            Button {
                                vm.selectRemotePane(session.id)
                                Task { await session.connect(to: profile) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: profile.protocolType.iconName)
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                    Text(profile.displayTitle)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .glassPill(cornerRadius: 7)
                            }
                            .buttonStyle(.plain)
                            .disabled(session.isConnecting)
                        }
                    }
                    .padding(.top, 4)
                }

                if let err = session.connectionError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 18)
                        .multilineTextAlignment(.center)
                }
                if session.isConnecting {
                    ProgressView(settings.t("remote.connecting"))
                        .controlSize(.small)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var disconnectedGlobalSubscriptionBanner: some View {
        let allSubs = vm.subscriptionStore.allSubscriptions()
        let results = allSubs.compactMap { vm.globalSubscriptionResult(serverKey: $0.serverKey, resultID: $0.id) }
        let changedCount = results.filter(\.hasChanges).count
        let incompleteCount = results.filter(\.hasIncompleteWarning).count
        let totalDirs = results.reduce(0) { $0 + $1.scannedDirectoryCount }
        let totalFiles = results.reduce(0) { $0 + $1.scannedFileCount }
        let narrowBanner = isCompact || cardWidthTier == .narrow

        return Group {
            if vm.isCheckingAllSubscriptions {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(vm.globalSubscriptionProgressText.isEmpty ? settings.t("sub.launchCheckingProgress") : vm.globalSubscriptionProgressText)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(settings.t("sub.bannerViewList")) {
                        vm.openSubscriptionSheet(paneID: session.id)
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, narrowBanner ? 10 : 16)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08))
            } else if changedCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "bell.badge.fill")
                        .foregroundStyle(.orange)
                    Text(settings.tf("sub.summaryHasUpdates", changedCount, totalDirs))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button(settings.t("sub.bannerView")) {
                        vm.openSubscriptionSheet(paneID: session.id)
                    }
                    .controlSize(.mini)
                    Button {
                        vm.showGlobalSubscriptionBanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, narrowBanner ? 10 : 16)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.11))
            } else if incompleteCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(settings.tf("sub.summaryIncomplete", incompleteCount))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button(settings.t("sub.recheckBtn")) {
                        Task { await vm.checkAllSubscriptionsAcrossServers(isLaunchAuto: false) }
                    }
                    .controlSize(.mini)
                    Button {
                        vm.showGlobalSubscriptionBanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, narrowBanner ? 10 : 16)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.11))
            } else if !results.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(settings.tf("sub.summaryAllCleanVerified", max(results.count, allSubs.count), totalDirs, totalFiles))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(settings.t("sub.bannerViewList")) {
                        vm.openSubscriptionSheet(paneID: session.id)
                    }
                    .controlSize(.mini)
                    Button(settings.t("sub.recheckBtn")) {
                        Task { await vm.checkAllSubscriptionsAcrossServers(isLaunchAuto: false) }
                    }
                    .controlSize(.mini)
                    Button {
                        vm.showGlobalSubscriptionBanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, narrowBanner ? 10 : 16)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.10))
            }
        }
    }

    // MARK: - Connected Directory Browser

    private var connectedBrowser: some View {
        VStack(spacing: 0) {
            if session.isCheckingSubscriptions && session.isManualSubscriptionCheck {
                subscriptionCheckingBanner
                Divider()
            } else if session.showSubscriptionPushBanner && !session.changedSubscriptionResults.isEmpty {
                subscriptionPushBanner
                Divider()
            } else if session.showSubscriptionCleanBanner && !session.subscriptionResults.isEmpty {
                subscriptionCleanBanner
                Divider()
            }

            if let diff = session.currentDiff, settings.enableDirectorySnapshots, (diff.hasChanges || diff.isFirstVisit) {
                updateBanner(diff: diff)
                Divider()
            }

            ZStack {
                remoteFileTable

                if showLoadingOverlay {
                    ProgressView(settings.t("remote.loading"))
                        .padding(14)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
                } else if !session.isLoadingRemote && session.displayedRemoteItems.isEmpty {
                    let isFiltering = session.showOnlyChanged || !session.remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Text(isFiltering ? settings.t("remote.emptyFiltered") : settings.t("remote.emptyDir"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: session.isLoadingRemote) {
                guard session.isLoadingRemote else {
                    showLoadingOverlay = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled && session.isLoadingRemote {
                    showLoadingOverlay = true
                }
            }
            .background(TableScrollerStabilizer())

            Divider()

            diagnosticsStatusBar
        }
    }

    private var remoteSelectionBinding: Binding<Set<RemoteItem.ID>> {
        Binding(
            get: { session.selectedRemoteIDs },
            set: { newVal in
                session.selectedRemoteIDs = newVal
                vm.selectRemotePane(session.id)
            }
        )
    }

    @ViewBuilder
    private var remoteFileTable: some View {
        let useCompactColumns = isCompact || cardWidthTier != .wide
        if useCompactColumns {
            Table(of: RemoteItem.self, selection: remoteSelectionBinding, sortOrder: remoteSortOrderBinding) {
                TableColumn(settings.t("common.col.name"), value: \.name) { item in
                    remoteNameCell(item)
                }
                .width(min: 85, ideal: 175)

                TableColumn(settings.t("common.col.size"), value: \.sortableSize) { item in
                    remoteSizeCell(item)
                }
                .width(min: 48, ideal: 70, max: 94)
            } rows: {
                ForEach(session.displayedRemoteItems) { item in
                    TableRow(item)
                        .itemProvider { draggedRemoteProvider(for: item) }
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: RemoteItem.ID.self) { ids in
                remoteContextMenu(ids: ids)
            } primaryAction: { ids in
                handleRemotePrimaryAction(ids: ids)
            }
        } else {
            Table(of: RemoteItem.self, selection: remoteSelectionBinding, sortOrder: remoteSortOrderBinding) {
                TableColumn(settings.t("common.col.name"), value: \.name) { item in
                    remoteNameCell(item)
                }
                .width(min: 110, ideal: 280)

                TableColumn(settings.t("common.col.size"), value: \.sortableSize) { item in
                    remoteSizeCell(item)
                }
                .width(min: 52, ideal: 76, max: 102)

                TableColumn(settings.t("common.col.modifiedLocal"), value: \.sortableModifiedTime) { item in
                    Text(TimeCalibrator.formatLocal(item.modifiedAt))
                        .font(.caption)
                        .foregroundStyle(item.changeStatus == .modified ? Color.orange : Color.secondary)
                        .monospacedDigit()
                }
                .width(min: 102, ideal: 130, max: 156)

                TableColumn(settings.t("common.col.perms")) { item in
                    Text(item.permissions ?? "--")
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }
                .width(min: 52, ideal: 74, max: 92)
            } rows: {
                ForEach(session.displayedRemoteItems) { item in
                    TableRow(item)
                        .itemProvider { draggedRemoteProvider(for: item) }
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: RemoteItem.ID.self) { ids in
                remoteContextMenu(ids: ids)
            } primaryAction: { ids in
                handleRemotePrimaryAction(ids: ids)
            }
        }
    }

    @ViewBuilder
    private func remoteSizeCell(_ item: RemoteItem) -> some View {
        if item.isDirectory && item.isCalculatingSize && item.calculatedSize == nil {
            ProgressView()
                .controlSize(.mini)
        } else {
            Text(item.formattedSize)
                .font(.caption)
                .foregroundStyle(item.isDirectory && item.calculatedSize != nil ? Color.secondary.opacity(0.9) : Color.secondary)
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private func remoteNameCell(_ item: RemoteItem) -> some View {
        let _ = vm.subscriptionRevision
        let isSubscribed = item.isDirectory && session.isFolderSubscribed(item.path)
        let content = HStack(spacing: 4) {
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 9)
            } else {
                Spacer().frame(width: 9)
            }
            Image(systemName: iconName(for: item))
                .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                .frame(width: 15)
            Text(item.name)
                .lineLimit(1)

            if isSubscribed {
                Image(systemName: "bell.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .persistentTooltip(settings.t("sub.subscribedBadge"))
            }

            if item.changeStatus == .added {
                Text(settings.t("remote.badge.added"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.green, in: Capsule())
            } else if item.changeStatus == .modified {
                Text(settings.t("remote.badge.modified"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.orange, in: Capsule())
            }
            if item.childUpdateCount > 0 {
                Text(settings.tf("remote.badge.childUpdates", item.childUpdateCount))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.green.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())

        if item.isDirectory && !item.isSymlink {
            RemoteFolderDropRowView(targetRemoteDir: item.path, session: session, vm: vm) {
                content
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func remoteContextMenu(ids: Set<RemoteItem.ID>) -> some View {
        let targets = session.displayedRemoteItems.filter { ids.contains($0.id) }
        if targets.count == 1, let item = targets.first {
            if item.isDirectory {
                Button(settings.t("local.openFolder")) {
                    Task { await session.loadRemoteDirectory(path: item.path) }
                }
                if let prof = session.activeProfile {
                    Button {
                        vm.addRemotePane(connectProfile: prof, initialPath: item.path)
                    } label: {
                        Label(settings.t("remote.openFolderInNewPane"), systemImage: "rectangle.split.2x1")
                    }
                }
                downloadMenuButtons(items: [item], label: settings.t("remote.downloadFolder"))
                Button(settings.t("common.calcFolderSize")) {
                    session.calculateRemoteFolderSizes(items: [item])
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
                if subscribed {
                    Button {
                        session.checkSubscribedFolders(manual: true, autoOpenSheetOnChanges: false)
                    } label: {
                        Label(settings.t("sub.checkNow"), systemImage: "arrow.clockwise")
                    }
                }
            } else {
                downloadMenuButtons(items: [item], label: settings.t("remote.downloadHere"))
                if session.activeProfile?.protocolType != .tftp && item.size >= 512 * 1024 {
                    downloadMenuButtons(
                        items: [item],
                        label: settings.tf("remote.fastDownload", settings.multiEndpointCount),
                        useMultiEndpoint: true
                    )
                }
                Button(settings.t("remote.downloadAndOpen")) {
                    session.requestDownloads(items: [item], openWhenDone: true)
                }
                if item.size < 1_048_576 {
                    Button(settings.t("remote.previewEdit")) {
                        Task { await session.openPreviewOrEdit(item: item) }
                    }
                }
            }
            Button(settings.t("remote.copyPath")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
                vm.showToast(item.path)
            }
            Divider()
            Button(settings.t("common.renameEllipsis")) {
                vm.presentRenameRemoteItem(item, paneID: session.id)
            }
            Button(settings.t("common.delete"), role: .destructive) {
                vm.requestDeleteRemoteItems(ids: [item.id], paneID: session.id)
            }
        } else if targets.count > 1 {
            downloadMenuButtons(items: targets, label: settings.tf("remote.downloadSelected", targets.count))
            let selectedDirs = targets.filter { $0.isDirectory && !$0.isSymlink }
            if !selectedDirs.isEmpty {
                Button(settings.t("common.calcFolderSize")) {
                    session.calculateRemoteFolderSizes(items: selectedDirs)
                }
                let unsubscribedDirs = selectedDirs.filter { !session.isFolderSubscribed($0.path) }
                if !unsubscribedDirs.isEmpty {
                    Button {
                        session.setFoldersSubscribed(unsubscribedDirs, subscribed: true)
                    } label: {
                        Label(settings.tf("sub.subscribeSelected", unsubscribedDirs.count), systemImage: "bell.badge")
                    }
                }
                let subscribedDirs = selectedDirs.filter { session.isFolderSubscribed($0.path) }
                if !subscribedDirs.isEmpty {
                    Button {
                        session.setFoldersSubscribed(subscribedDirs, subscribed: false)
                    } label: {
                        Label(settings.tf("sub.unsubscribeSelected", subscribedDirs.count), systemImage: "bell.slash")
                    }
                }
            }
            if session.activeProfile?.protocolType != .tftp && targets.contains(where: { !$0.isDirectory && $0.size >= 512 * 1024 }) {
                downloadMenuButtons(
                    items: targets,
                    label: settings.tf("remote.fastDownloadSelected", targets.count, settings.multiEndpointCount),
                    useMultiEndpoint: true
                )
            }
            Divider()
            Button(settings.tf("remote.deleteSelected", targets.count), role: .destructive) {
                vm.requestDeleteRemoteItems(ids: Set(targets.map(\.id)), paneID: session.id)
            }
        }
    }

    private func handleRemotePrimaryAction(ids: Set<RemoteItem.ID>) {
        vm.selectRemotePane(session.id)
        let targets = session.displayedRemoteItems.filter { ids.contains($0.id) }
        if targets.count == 1, let single = targets.first, single.isDirectory {
            Task { await session.loadRemoteDirectory(path: single.path) }
        } else if !targets.isEmpty {
            session.activateRemoteFiles(ids: ids)
        }
    }

    private func draggedRemoteProvider(for item: RemoteItem) -> NSItemProvider {
        let targets: [RemoteItem]
        if session.selectedRemoteIDs.contains(item.id) {
            targets = session.displayedRemoteItems.filter { session.selectedRemoteIDs.contains($0.id) }
        } else {
            targets = [item]
        }
        return DragPayloadHelper.makeRemoteItemProvider(
            windowID: vm.windowID,
            remotePaneID: session.id,
            primaryItem: item,
            allItems: targets
        )
    }

    private var remoteSortOrderBinding: Binding<[KeyPathComparator<RemoteItem>]> {
        Binding(
            get: {
                let order: SortOrder = session.remoteSortAscending ? .forward : .reverse
                switch session.remoteSortField {
                case .defaultOrder: return []
                case .name: return [KeyPathComparator(\.name, order: order)]
                case .size: return [KeyPathComparator(\.sortableSize, order: order)]
                case .modified: return [KeyPathComparator(\.sortableModifiedTime, order: order)]
                }
            },
            set: { newOrder in
                guard let first = newOrder.first else {
                    session.remoteSortField = .defaultOrder
                    session.remoteSortAscending = true
                    return
                }
                session.remoteSortAscending = (first.order == .forward)
                if first.keyPath == \RemoteItem.name {
                    session.remoteSortField = .name
                } else if first.keyPath == \RemoteItem.sortableSize {
                    session.remoteSortField = .size
                } else if first.keyPath == \RemoteItem.sortableModifiedTime {
                    session.remoteSortField = .modified
                } else {
                    session.remoteSortField = .defaultOrder
                }
            }
        )
    }

    private func menuCheckItem(_ title: String, isOn: Bool, systemImage: String? = nil, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
    }

    private var defaultDownloadTargetMenu: some View {
        Menu {
            Button {
                settings.multiPaneDownloadTarget = -1
            } label: {
                HStack {
                    Text(settings.t("remote.askEachTime"))
                    if settings.multiPaneDownloadTarget < 0 || settings.multiPaneDownloadTarget >= vm.localPanes.count {
                        Image(systemName: "checkmark")
                    }
                }
            }
            Divider()
            ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, _ in
                Button {
                    settings.multiPaneDownloadTarget = index
                } label: {
                    HStack {
                        Text(vm.paneDisplayLabel(at: index))
                        if settings.multiPaneDownloadTarget == index {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            let idx = settings.multiPaneDownloadTarget
            let labelText = (idx >= 0 && idx < vm.localPanes.count) ? vm.paneDisplayLabel(at: idx) : settings.t("remote.askTarget")
            HStack(spacing: 3) {
                Image(systemName: "arrow.down.to.line")
                Text(settings.tf("remote.defaultPrefix", labelText))
            }
            .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private func downloadMenuButtons(items: [RemoteItem], label: String, useMultiEndpoint: Bool? = nil) -> some View {
        if vm.localPanes.count <= 1 {
            Button(label) {
                session.requestDownloads(items: items, useMultiEndpoint: useMultiEndpoint)
            }
        } else {
            Menu(label) {
                ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, pane in
                    Button(settings.tf("remote.toPane", vm.paneDisplayLabel(at: index))) {
                        session.requestDownloads(items: items, explicitDestination: pane.directoryURL, useMultiEndpoint: useMultiEndpoint)
                    }
                }
                Divider()
                Button(settings.t("local.chooseOtherFolder")) {
                    vm.chooseCustomDownloadFolderAndEnqueue(items: items, useMultiEndpoint: useMultiEndpoint, sourceRemotePaneID: session.id)
                }
            }
        }
    }

    private var breadcrumbSegments: [(name: String, path: String)] {
        let parts = session.remotePath.split(separator: "/").map(String.init)
        var acc = ""
        return parts.map { part in
            acc += "/" + part
            return (name: part, path: acc)
        }
    }

    private var subscriptionCheckingBanner: some View {
        let narrowBanner = isCompact || cardWidthTier == .narrow
        return HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(session.subscriptionScanProgressText.isEmpty ? settings.t("sub.checkingProgress") : session.subscriptionScanProgressText)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(settings.t("sub.bannerViewList")) {
                vm.openSubscriptionSheet(paneID: session.id)
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, narrowBanner ? 10 : 16)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08))
    }

    private var subscriptionCleanBanner: some View {
        let results = session.subscriptionResults
        let totalDirs = results.reduce(0) { $0 + $1.scannedDirectoryCount }
        let totalFiles = results.reduce(0) { $0 + $1.scannedFileCount }
        let narrowBanner = isCompact || cardWidthTier == .narrow
        return HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(settings.tf("sub.summaryAllCleanVerified", results.count, totalDirs, totalFiles))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(settings.t("sub.bannerViewList")) {
                vm.openSubscriptionSheet(paneID: session.id)
            }
            .controlSize(.mini)
            Button(settings.t("sub.recheckBtn")) {
                session.checkSubscribedFolders(manual: true, autoOpenSheetOnChanges: false)
            }
            .controlSize(.mini)
            Button {
                session.showSubscriptionCleanBanner = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, narrowBanner ? 10 : 16)
        .padding(.vertical, 6)
        .background(Color.green.opacity(0.10))
    }

    private var subscriptionPushBanner: some View {
        let alerts = session.changedSubscriptionResults
        let changedCount = alerts.filter(\.hasChanges).count
        let incompleteCount = alerts.filter(\.hasIncompleteWarning).count
        let totalUpdates = session.totalSubscriptionUpdateCount
        let summaryText: String = (changedCount > 0)
            ? settings.tf("sub.bannerSummary", changedCount, totalUpdates)
            : settings.tf("sub.summaryIncomplete", max(1, incompleteCount))
        let files = session.allSubscriptionChangedFiles
        let narrowBanner = isCompact || cardWidthTier == .narrow
        return Group {
            if narrowBanner {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: changedCount > 0 ? "bell.badge.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(summaryText)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button {
                            session.showSubscriptionPushBanner = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 6) {
                        Button(changedCount > 0 ? settings.t("sub.bannerView") : settings.t("sub.recheckBtn")) {
                            if changedCount > 0 {
                                vm.openSubscriptionSheet(paneID: session.id)
                            } else {
                                session.checkSubscribedFolders(manual: true, autoOpenSheetOnChanges: false)
                            }
                        }
                        .controlSize(.mini)
                        if !files.isEmpty {
                            Button(settings.tf("sub.downloadAllBtn", files.count)) {
                                session.requestDownloads(items: files)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.borderedProminent)
                        }
                        if changedCount > 0 {
                            Button(settings.t("sub.ackAllBtn")) {
                                session.acknowledgeAllSubscriptionResults()
                            }
                            .controlSize(.mini)
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: changedCount > 0 ? "bell.badge.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(summaryText)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button(changedCount > 0 ? settings.t("sub.bannerView") : settings.t("sub.recheckBtn")) {
                        if changedCount > 0 {
                            vm.openSubscriptionSheet(paneID: session.id)
                        } else {
                            session.checkSubscribedFolders(manual: true, autoOpenSheetOnChanges: false)
                        }
                    }
                    .controlSize(.mini)
                    if !files.isEmpty {
                        Button(settings.tf("sub.downloadAllBtn", files.count)) {
                            session.requestDownloads(items: files)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.borderedProminent)
                    }
                    if changedCount > 0 {
                        Button(settings.t("sub.ackAllBtn")) {
                            session.acknowledgeAllSubscriptionResults()
                        }
                        .controlSize(.mini)
                    }
                    Button {
                        session.showSubscriptionPushBanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, narrowBanner ? 10 : 16)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.11))
    }

    @ViewBuilder
    private func updateBanner(diff: DirectoryDiffResult) -> some View {
        let narrowBanner = isCompact || cardWidthTier == .narrow
        if diff.hasChanges {
            Group {
                if narrowBanner {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Image(systemName: "bell.badge.fill")
                                .foregroundStyle(.green)
                            Text(diff.summaryText)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 6) {
                            Toggle(settings.t("remote.onlyChanged"), isOn: $session.showOnlyChanged)
                                .toggleStyle(.button)
                                .controlSize(.mini)

                            Button(settings.t("remote.changeDetails")) {
                                showDiffPopover.toggle()
                            }
                            .controlSize(.mini)
                            .popover(isPresented: $showDiffPopover) {
                                diffDetailPopover(diff: diff)
                            }

                            if diff.addedItems.contains(where: { !$0.isDirectory }) || diff.modifiedItems.contains(where: { !$0.isDirectory }) {
                                Button(settings.t("remote.downloadChanged")) {
                                    session.downloadAllChangedInCurrentDir()
                                }
                                .controlSize(.mini)
                                .buttonStyle(.borderedProminent)
                            }

                            Button(settings.t("remote.acknowledge")) {
                                session.acknowledgeCurrentDirectoryUpdates()
                            }
                            .controlSize(.mini)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "bell.badge.fill")
                            .foregroundStyle(.green)
                        Text(diff.summaryText)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Toggle(settings.t("remote.onlyChanged"), isOn: $session.showOnlyChanged)
                            .toggleStyle(.button)
                            .controlSize(.mini)

                        Button(settings.t("remote.changeDetails")) {
                            showDiffPopover.toggle()
                        }
                        .controlSize(.mini)
                        .popover(isPresented: $showDiffPopover) {
                            diffDetailPopover(diff: diff)
                        }

                        if diff.addedItems.contains(where: { !$0.isDirectory }) || diff.modifiedItems.contains(where: { !$0.isDirectory }) {
                            Button(settings.t("remote.downloadChanged")) {
                                session.downloadAllChangedInCurrentDir()
                            }
                            .controlSize(.mini)
                            .buttonStyle(.borderedProminent)
                        }

                        Button(settings.t("remote.acknowledge")) {
                            session.acknowledgeCurrentDirectoryUpdates()
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, narrowBanner ? 10 : 16)
            .padding(.vertical, 6)
            .background(Color.green.opacity(0.11))
        } else if diff.isFirstVisit {
            HStack(spacing: 6) {
                Image(systemName: "camera.metering.spot")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Text(diff.summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, isCompact ? 10 : 16)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.06))
        }
    }

    private func diffDetailPopover(diff: DirectoryDiffResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(settings.t("remote.diffTitle"))
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !diff.addedItems.isEmpty {
                        Text(settings.tf("remote.diffAdded", diff.addedItems.count)).font(.caption.weight(.semibold)).foregroundStyle(.green)
                        ForEach(diff.addedItems) { item in
                            Text("+ \(item.name)\(item.isDirectory ? "/" : " (\(item.formattedSize))")")
                                .font(.caption)
                        }
                    }
                    if !diff.modifiedItems.isEmpty {
                        Text(settings.tf("remote.diffModified", diff.modifiedItems.count)).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        ForEach(diff.modifiedItems) { item in
                            let oldSize = item.previousSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "?"
                            Text("~ \(item.name) (\(oldSize) → \(item.formattedSize))")
                                .font(.caption)
                        }
                    }
                    if !diff.removedEntries.isEmpty {
                        Text(settings.tf("remote.diffRemoved", diff.removedEntries.count)).font(.caption.weight(.semibold)).foregroundStyle(.red)
                        ForEach(diff.removedEntries, id: \.path) { entry in
                            Text("- \(entry.name)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
        }
        .padding(14)
        .frame(width: 340)
    }

    private var diagnosticsStatusBar: some View {
        let isFiltering = !session.remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var summaryParts: [String] = [
            settings.tf("remote.format", session.diagnostics.detectedFormat.localizedName),
            settings.tf("remote.timezone", session.diagnostics.timezoneNote)
        ]
        if !session.diagnostics.activeDataMode.isEmpty {
            summaryParts.append(session.diagnostics.activeDataMode)
        }
        let diagnosticsSummaryText = summaryParts.joined(separator: " · ")

        return HStack(spacing: 8) {
            Text(isFiltering
                 ? "\(session.displayedRemoteItems.count) / \(session.remoteItems.count)"
                 : settings.tf("common.itemsCount", session.displayedRemoteItems.count))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Divider().frame(height: 12)

            Menu {
                ForEach(RemoteEncodingOption.allCases) { opt in
                    Button {
                        session.setEncodingOverride(opt)
                    } label: {
                        HStack {
                            Text(opt.displayName)
                            if session.encodingOverride == opt {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "character.bubble")
                    Text(session.encodingOverride == .auto
                         ? settings.tf("remote.encodingAuto", session.diagnostics.activeEncoding.shortLabel)
                         : settings.tf("remote.encodingFixed", session.encodingOverride.shortLabel))
                        .lineLimit(1)
                }
                .font(.caption2)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)

            Divider().frame(height: 12)

            if settings.showRemoteDiagnosticsDetail {
                Button {
                    settings.showRemoteDiagnosticsDetail = false
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "info.circle.fill")
                        Image(systemName: "chevron.left")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .persistentTooltip(settings.t("remote.diagCollapse"))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text(settings.tf("remote.format", session.diagnostics.detectedFormat.localizedName))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Text(settings.tf("remote.timezone", session.diagnostics.timezoneNote))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        if !session.diagnostics.activeDataMode.isEmpty {
                            Text(session.diagnostics.activeDataMode)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        settings.showRemoteDiagnosticsDetail = false
                    }
                }
                .scrollIndicators(.never)
                .persistentTooltip(settings.t("remote.diagCollapse"))
            } else {
                Button {
                    settings.showRemoteDiagnosticsDetail = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "info.circle")
                        if !isCompact {
                            Text(settings.t("remote.diagShort"))
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .persistentTooltip(diagnosticsSummaryText)

                Spacer(minLength: 4)
            }

            if session.isAutoScanning {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(settings.t("remote.autoScanning"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            if session.isBuildingRemoteIndex {
                let pct = Int((session.remoteIndexProgress * 100).rounded())
                let isLowCap = session.remoteIndexServerLimited && session.remoteIndexActiveWorkers <= 2
                let statusText: String = {
                    if session.remoteIndexServerLimited {
                        return settings.tf("remote.bgIndexingLimited", pct, max(1, session.remoteIndexActiveWorkers))
                    } else if session.remoteIndexActiveWorkers > 0 {
                        return settings.tf("remote.bgIndexingWithWorkers", pct, session.remoteIndexActiveWorkers)
                    } else {
                        return settings.tf("remote.bgIndexing", pct)
                    }
                }()
                Button {
                    vm.openRemoteGlobalSearch(paneID: session.id)
                } label: {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(statusText)
                            .font(.caption2)
                            .foregroundStyle(isLowCap ? Color.orange : Color.accentColor)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .buttonStyle(.plain)
                .persistentTooltip(session.remoteIndexServerLimitNote.isEmpty ? settings.t("search.openWindow.help") : session.remoteIndexServerLimitNote)
            }
        }
        .padding(.horizontal, isCompact ? 10 : 12)
        .frame(height: 22)
        .background(.bar)
    }

    // MARK: - TFTP Dedicated Panel

    private var tftpPanel: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "network")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(settings.tf("remote.tftp.title", session.activeProfile?.host ?? "", session.activeProfile?.port ?? 69))
                        .font(.headline)
                    Text(settings.t("remote.tftp.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox(settings.t("remote.tftp.getGroup")) {
                HStack {
                    GlassTextField(placeholder: settings.t("remote.tftp.getPlaceholder"), text: $session.tftpRemoteGetName)
                    Button(settings.t("remote.tftp.getBtn")) {
                        Task { await session.tftpPull() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(8)
            }

            GroupBox(settings.t("remote.tftp.putGroup")) {
                HStack {
                    GlassTextField(placeholder: settings.t("remote.tftp.putPlaceholder"), text: $session.tftpRemotePutName)
                    Button(settings.t("remote.tftp.putBtn")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            Task { await session.tftpPush(localURL: url) }
                        }
                    }
                }
                .padding(8)
            }

            if vm.localPanes.count >= 2 {
                HStack(spacing: 8) {
                    Text(settings.t("remote.tftp.targetLabel"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    defaultDownloadTargetMenu
                    Spacer()
                }
            } else {
                Text(settings.tf("remote.tftp.savedHint", vm.primaryLocalDirectoryURL.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func iconName(for item: RemoteItem) -> String {
        if item.isDirectory { return "folder.fill" }
        switch item.fileExtension {
        case "pdf": return "doc.richtext.fill"
        case "ppt", "pptx", "key": return "play.rectangle.fill"
        case "doc", "docx", "pages": return "doc.text.fill"
        case "xls", "xlsx", "csv": return "tablecells.fill"
        case "zip", "rar", "7z", "tar", "gz": return "doc.zipper"
        case "png", "jpg", "jpeg", "gif", "webp": return "photo.fill"
        case "mp4", "mov", "mkv": return "film.fill"
        case "txt", "md", "log", "conf", "cfg", "ini": return "doc.plaintext.fill"
        case "py", "swift", "c", "cpp", "js", "ts", "html", "css", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }
}

struct RemoteFolderDropRowView<Content: View>: View {
    let targetRemoteDir: String
    @ObservedObject var session: RemotePaneSession
    @ObservedObject var vm: WorkspaceViewModel
    @ViewBuilder let content: () -> Content
    @State private var isTargeted = false

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 1)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isTargeted ? Color.accentColor.opacity(0.15) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .onDrop(of: [DragPayloadHelper.localDragUTI, .fileURL], isTargeted: $isTargeted) { providers in
                guard session.isConnected else { return false }
                vm.selectRemotePane(session.id)
                DragPayloadHelper.loadLocalDropURLs(from: providers) { urls in
                    session.enqueueUploads(urls: urls, targetRemoteDir: targetRemoteDir)
                }
                return true
            }
    }
}
