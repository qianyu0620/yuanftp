import SwiftUI
import YuanFTPCore

struct MainWindowView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            VStack(spacing: 0) {
                Divider()
                ResizableSplitView(
                    axis: .vertical,
                    initialRatio: 0.74,
                    minLeading: 240,
                    minTrailing: vm.showBottomDrawer ? 130 : 26,
                    fixedTrailingSize: vm.showBottomDrawer ? nil : 26
                ) {
                    workspacePanesArea
                } trailing: {
                    if vm.showBottomDrawer {
                        TransferConsoleDrawer(vm: vm, settings: settings)
                    } else {
                        CollapsedTransferStatusStrip(vm: vm, settings: settings)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let toast = vm.toastMessage {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1.25))
                        .padding(.bottom, vm.showBottomDrawer ? 198 : 38)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: vm.toastMessage)
        }
        .navigationTitle(vm.isConnected ? (vm.activeProfile?.displayTitle ?? "YuanFTP") : "YuanFTP")
        .navigationSubtitle(vm.isConnected ? "\(vm.activeProfile?.protocolType.shortName ?? "") · \(vm.remotePath)" : "")
        .toolbar { toolbarContent }
        .background(
            ToolbarTooltipSyncView(trigger: "\(settings.appLanguage.rawValue)-\(vm.isConnected)-\(vm.hasAnyConnectedRemotePane)-\(vm.isConnecting)-\(vm.localPanes.count)-\(vm.remotePanes.count)-\(settings.showDualPane)-\(vm.showBottomDrawer)-\(vm.selectedRemoteIDs.count)-\(vm.activeRemotePane.remoteItems.count)")
                .frame(width: 0, height: 0)
        )
        .sheet(isPresented: $vm.showConnectionSheet) {
            ConnectionSheetView(vm: vm, settings: settings, profile: vm.editingProfile, initialSecret: vm.editingProfileSecret)
                .id(vm.editingProfile.id)
        }
        .sheet(isPresented: $vm.showSubfolderSheet) {
            SubfolderUpdateSheet(vm: vm, settings: settings)
        }
        .sheet(isPresented: $vm.showSubscriptionSheet) {
            SubscribedFoldersSheet(vm: vm, settings: settings)
        }
        .sheet(item: $vm.activeUserGuideTab) { tab in
            UserGuideSheet(settings: settings, initialTab: tab)
        }
        .sheet(item: $vm.previewContext) { ctx in
            PreviewEditSheet(vm: vm, settings: settings, context: ctx)
                .id(ctx.id)
        }
        .sheet(isPresented: $vm.showSettingsSheet) {
            SettingsView(settings: settings, isSheet: true)
                .frame(minWidth: 480, idealWidth: 520, maxWidth: 560, minHeight: 460, idealHeight: 600, maxHeight: 680)
        }
        .sheet(item: $vm.pendingDownloadPrompt) { prompt in
            DownloadTargetPickerSheet(vm: vm, settings: settings, prompt: prompt)
        }
        .alert(settings.t("alert.newFolder.title"), isPresented: $vm.showNewFolderAlert) {
            TextField(settings.t("alert.newFolder.placeholder"), text: $vm.newFolderName)
            Button(settings.t("common.cancel"), role: .cancel) { vm.newFolderName = "" }
            Button(settings.t("common.create")) { Task { await vm.createRemoteFolder() } }
        }
        .alert(settings.t("alert.newLocalFolder.title"), isPresented: $vm.showNewLocalFolderAlert) {
            TextField(settings.t("alert.newFolder.placeholder"), text: $vm.newLocalFolderName)
            Button(settings.t("common.cancel"), role: .cancel) { vm.newLocalFolderName = "" }
            Button(settings.t("common.create")) { vm.createLocalFolder() }
        }
        .alert(settings.t("alert.rename.title"), isPresented: $vm.showRenameAlert) {
            TextField(settings.t("alert.rename.placeholder"), text: $vm.renameText)
            Button(settings.t("common.cancel"), role: .cancel) { vm.renameItemTarget = nil }
            Button(settings.t("common.ok")) { Task { await vm.performRename() } }
        }
        .alert(settings.t("alert.delete.title"), isPresented: $vm.showDeleteConfirmAlert) {
            Button(settings.t("common.cancel"), role: .cancel) { vm.pendingDeleteItems = [] }
            Button(settings.t("common.delete"), role: .destructive) {
                Task { await vm.confirmDeletePendingRemoteItems() }
            }
        } message: {
            if vm.pendingDeleteItems.count == 1, let single = vm.pendingDeleteItems.first {
                Text(settings.tf("alert.delete.messageSingle", single.name))
            } else {
                Text(settings.tf("alert.delete.messageMulti", vm.pendingDeleteItems.count))
            }
        }
    }

    // MARK: - Workspace Split Area

    @ViewBuilder
    private var workspacePanesArea: some View {
        if settings.showDualPane {
            let localGridWide = vm.localPanes.count >= 3 && settings.localPaneLayoutMode == "grid"
            let remoteGridWide = vm.remotePanes.count >= 2 && settings.remotePaneLayoutMode == "grid"
            let initRatio: CGFloat = remoteGridWide ? (localGridWide ? 0.42 : 0.34) : (localGridWide ? 0.48 : 0.40)
            ResizableSplitView(
                axis: .horizontal,
                initialRatio: initRatio,
                minLeading: localGridWide ? 380 : 210,
                minTrailing: remoteGridWide ? 520 : 380
            ) {
                LocalPaneView(vm: vm, settings: settings)
            } trailing: {
                RemotePaneView(vm: vm, settings: settings)
            }
        } else {
            RemotePaneView(vm: vm, settings: settings)
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $vm.selectedProfileID) {
                Section(settings.t("sidebar.quickActions")) {
                    Button {
                        vm.presentNewConnection(defaultProtocol: .ftp)
                    } label: {
                        Label(settings.t("menu.newConnection"), systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }

                if vm.groupedProfiles.isEmpty {
                    Section(settings.t("sidebar.savedBookmarks")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(settings.t("sidebar.noBookmarks"))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(settings.t("sidebar.noBookmarksHint"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    ForEach(vm.groupedProfiles, id: \.group) { group, items in
                        Section(group) {
                            ForEach(items) { profile in
                                SidebarBookmarkRow(profile: profile, isActive: vm.isProfileConnected(profile.id))
                                    .tag(profile.id)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, let profile = vm.profiles.first(where: { $0.id == id }) {
                    Button(settings.t("sidebar.connectInCurrentPane")) { Task { await vm.connect(to: profile) } }
                    Button(settings.t("sidebar.openInNewPane")) {
                        vm.addRemotePane(connectProfile: profile)
                    }
                    Button(settings.t("sidebar.openInNewWindow")) {
                        openWindow(id: "workspace", value: WorkspaceLaunchRequest(connectProfileID: profile.id))
                    }
                    Divider()
                    Button(settings.t("common.editEllipsis")) { vm.presentEditProfile(profile) }
                    Button(settings.t("common.duplicate")) { vm.duplicateProfile(profile) }
                    Divider()
                    Button(settings.t("common.delete"), role: .destructive) { vm.deleteProfile(profile) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let profile = vm.profiles.first(where: { $0.id == id }) {
                    Task { await vm.connectSmart(to: profile) }
                }
            }

            Divider()
            HStack(spacing: 8) {
                Button {
                    if let id = vm.selectedProfileID, let p = vm.profiles.first(where: { $0.id == id }) {
                        Task { await vm.connectSmart(to: p) }
                    } else {
                        vm.presentNewConnection()
                    }
                } label: {
                    Label(settings.t("common.connect"), systemImage: "bolt.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(vm.isConnecting)
                .persistentTooltip(settings.t("common.connect"))

                Button {
                    if let id = vm.selectedProfileID, let p = vm.profiles.first(where: { $0.id == id }) {
                        vm.presentEditProfile(p)
                    }
                } label: {
                    Image(systemName: "pencil")
                }
                .controlSize(.small)
                .disabled(vm.selectedProfileID == nil)
                .persistentTooltip(settings.t("sidebar.editBookmark"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                vm.presentNewConnection()
            } label: {
                Label(settings.t("toolbar.newConnection"), systemImage: "plus.circle")
            }
        }

        if vm.isConnected {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await vm.disconnect() }
                } label: {
                    Label(settings.t("common.disconnect"), systemImage: "eject")
                }
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                vm.chooseLocalFilesToUpload()
            } label: {
                Label(settings.t("common.upload"), systemImage: "arrow.up.doc")
            }
            .disabled(!vm.hasAnyConnectedRemotePane)
        }

        ToolbarItem(placement: .primaryAction) {
            let hasSelectedDisplayed = vm.displayedRemoteItems.contains { vm.selectedRemoteIDs.contains($0.id) }
            if vm.localPanes.count <= 1 {
                Button {
                    let current = vm.displayedRemoteItems.filter { vm.selectedRemoteIDs.contains($0.id) }
                    if !current.isEmpty { vm.requestDownloads(items: current) }
                } label: {
                    Label(settings.t("common.download"), systemImage: "arrow.down.doc")
                }
                .disabled(!vm.isConnected || !hasSelectedDisplayed)
            } else {
                Menu {
                    ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, pane in
                        Button(settings.tf("remote.downloadTo", vm.paneDisplayLabel(at: index))) {
                            let current = vm.displayedRemoteItems.filter { vm.selectedRemoteIDs.contains($0.id) }
                            if !current.isEmpty {
                                vm.requestDownloads(items: current, explicitDestination: pane.directoryURL)
                            }
                        }
                    }
                    Divider()
                    Button(settings.t("local.chooseOtherFolder")) {
                        let current = vm.displayedRemoteItems.filter { vm.selectedRemoteIDs.contains($0.id) }
                        if !current.isEmpty {
                            vm.chooseCustomDownloadFolderAndEnqueue(items: current)
                        }
                    }
                } label: {
                    Label(settings.t("common.download"), systemImage: "arrow.down.doc")
                } primaryAction: {
                    let current = vm.displayedRemoteItems.filter { vm.selectedRemoteIDs.contains($0.id) }
                    if !current.isEmpty { vm.requestDownloads(items: current) }
                }
                .disabled(!vm.isConnected || !hasSelectedDisplayed)
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    if vm.showLocalGlobalSearch {
                        vm.showLocalGlobalSearch = false
                    } else {
                        vm.openLocalGlobalSearch()
                    }
                } label: {
                    Label(settings.t("search.localInlineTitle"), systemImage: vm.showLocalGlobalSearch ? "checkmark" : "internaldrive")
                }
                Button {
                    if vm.showRemoteGlobalSearch {
                        vm.showRemoteGlobalSearch = false
                    } else {
                        vm.openRemoteGlobalSearch()
                    }
                } label: {
                    Label(settings.t("search.remoteInlineTitle"), systemImage: vm.showRemoteGlobalSearch ? "checkmark" : "externaldrive")
                }
                .disabled(!vm.showRemoteGlobalSearch && (!vm.isConnected || !vm.canListDirectory))
            } label: {
                Label(settings.t("search.openWindow"), systemImage: "magnifyingglass.circle")
            } primaryAction: {
                if (!settings.showDualPane || vm.focusedSide == .remote) && vm.isConnected && vm.canListDirectory {
                    if vm.showRemoteGlobalSearch {
                        vm.showRemoteGlobalSearch = false
                    } else {
                        vm.openRemoteGlobalSearch()
                    }
                } else {
                    if vm.showLocalGlobalSearch {
                        vm.showLocalGlobalSearch = false
                    } else {
                        vm.openLocalGlobalSearch()
                    }
                }
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                Task { await vm.refreshRemote() }
            } label: {
                Label(settings.t("common.refresh"), systemImage: "arrow.clockwise")
            }
            .disabled(!vm.isConnected || !vm.canListDirectory)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                settings.showDualPane.toggle()
            } label: {
                Label(settings.t("toolbar.dualPane"), systemImage: settings.showDualPane ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
            }
        }

        ToolbarItem(placement: .primaryAction) {
            let hasAlerts = vm.hasAnyUnreadSubscriptionAlerts
            Button {
                vm.openSubscriptionSheet()
            } label: {
                Label {
                    Text(settings.t("toolbar.subscribedFolders"))
                } icon: {
                    if hasAlerts {
                        Image(systemName: "bell.badge.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color.orange, Color.primary)
                    } else {
                        Image(systemName: "bell")
                    }
                }
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    Task { await vm.scanSubfolderUpdates() }
                } label: {
                    Label(settings.t("toolbar.scanUpdates"), systemImage: "sparkle.magnifyingglass")
                }
                .disabled(!vm.isConnected || !vm.canListDirectory || vm.isScanningSubfolders)

                Button {
                    vm.openSubscriptionSheet()
                } label: {
                    Label(settings.t("sub.manageMenu"), systemImage: "bell.badge")
                }

                Button {
                    openWindow(id: "workspace", value: WorkspaceLaunchRequest())
                } label: {
                    Label(settings.t("window.newWindow"), systemImage: "macwindow.badge.plus")
                }

                Divider()

                Button {
                    vm.activeUserGuideTab = .quickStart
                } label: {
                    Label(settings.t("guide.menuItem"), systemImage: "book.pages")
                }

                Button {
                    vm.showBottomDrawer.toggle()
                } label: {
                    Label(
                        settings.t("toolbar.drawer"),
                        systemImage: vm.showBottomDrawer ? "dock.arrow.down.rectangle" : "dock.arrow.up.rectangle"
                    )
                }
            } label: {
                Label(settings.t("common.moreActions"), systemImage: "ellipsis.circle")
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                vm.showSettingsSheet = true
            } label: {
                Label(settings.t("common.settings"), systemImage: "gearshape")
            }
        }
    }
}

private struct SidebarBookmarkRow: View {
    let profile: ConnectionProfile
    let isActive: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: profile.protocolType.iconName)
                .font(.system(size: 13))
                .foregroundStyle(isActive ? Color.green : Color.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.displayTitle)
                    .font(.callout.weight(isActive ? .semibold : .regular))
                    .lineLimit(1)
                Text("\(profile.protocolType.shortName) · \(profile.endpointHost)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isActive {
                Circle().fill(.green).frame(width: 6, height: 6)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Ensures every NSToolbarItem (including Menu and disabled items) always exposes its concise label as a native tooltip.
private struct ToolbarTooltipSyncView: NSViewRepresentable {
    let trigger: String

    func makeNSView(context: Context) -> TooltipObserverNSView {
        TooltipObserverNSView()
    }

    func updateNSView(_ nsView: TooltipObserverNSView, context: Context) {
        nsView.syncIfNeeded(trigger: trigger)
    }
}

private final class TooltipObserverNSView: NSView {
    private var lastTrigger: String?
    private var didConfigureChrome = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window = self.window else { return }
        PersistentTooltipController.shared.registerWindow(window)
        configureWindowChrome(window)
        stripNativeToolbarTooltips(in: window)
    }

    func syncIfNeeded(trigger: String) {
        guard lastTrigger != trigger else { return }
        lastTrigger = trigger
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            PersistentTooltipController.shared.registerWindow(window)
            if !self.didConfigureChrome {
                self.configureWindowChrome(window)
                self.didConfigureChrome = true
            }
            self.stripNativeToolbarTooltips(in: window)
        }
    }

    private func configureWindowChrome(_ window: NSWindow) {
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if let rootVC = window.contentViewController {
            disableSplitTitlebarSeparators(in: rootVC)
        }
    }

    private func disableSplitTitlebarSeparators(in vc: NSViewController) {
        if let splitVC = vc as? NSSplitViewController {
            for item in splitVC.splitViewItems {
                if item.titlebarSeparatorStyle != .none {
                    item.titlebarSeparatorStyle = .none
                }
            }
        }
        for child in vc.children {
            disableSplitTitlebarSeparators(in: child)
        }
    }

    private func stripNativeToolbarTooltips(in window: NSWindow) {
        guard let toolbar = window.toolbar else { return }
        for item in toolbar.items {
            clearItemTooltip(item)
        }
    }

    private func clearItemTooltip(_ item: NSToolbarItem) {
        if item.toolTip != nil {
            item.toolTip = nil
        }
        if let v = item.view {
            clearViewTooltips(v)
        }
        if let group = item as? NSToolbarItemGroup {
            for sub in group.subitems {
                clearItemTooltip(sub)
            }
        }
    }

    private func clearViewTooltips(_ view: NSView) {
        if view.toolTip != nil {
            view.toolTip = nil
        }
        for sub in view.subviews {
            clearViewTooltips(sub)
        }
    }
}
