import SwiftUI
import AppKit
import YuanFTPCore

struct LocalPaneView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        Group {
            if vm.showLocalGlobalSearch {
                ResizableSplitView(axis: .vertical, initialRatio: 0.56, minLeading: 200, minTrailing: 170) {
                    multiPaneContainer
                } trailing: {
                    InlineLocalGlobalSearchPane(vm: vm, settings: settings)
                }
            } else {
                multiPaneContainer
            }
        }
    }

    // MARK: - Adaptive 1–4 Pane Layout

    @ViewBuilder
    private var multiPaneContainer: some View {
        let panes = vm.localPanes
        let isGrid = (settings.localPaneLayoutMode == "grid")

        if panes.count == 1 {
            SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: false)
        } else if panes.count == 2 {
            ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 140, minTrailing: 140) {
                SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: false)
            } trailing: {
                SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 1, pane: panes[1], isCompact: false)
            }
        } else if panes.count == 3 {
            if isGrid {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 140, minTrailing: 140) {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 190, minTrailing: 190) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: true)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 1, pane: panes[1], isCompact: true)
                    }
                } trailing: {
                    SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 2, pane: panes[2], isCompact: false)
                }
            } else {
                ResizableSplitView(axis: .vertical, initialRatio: 1.0 / 3.0, minLeading: 110, minTrailing: 220) {
                    SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: false)
                } trailing: {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 110, minTrailing: 110) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 1, pane: panes[1], isCompact: false)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 2, pane: panes[2], isCompact: false)
                    }
                }
            }
        } else {
            if isGrid {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 140, minTrailing: 140) {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 190, minTrailing: 190) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: true)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 1, pane: panes[1], isCompact: true)
                    }
                } trailing: {
                    ResizableSplitView(axis: .horizontal, initialRatio: 0.5, minLeading: 190, minTrailing: 190) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 2, pane: panes[2], isCompact: true)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 3, pane: panes[3], isCompact: true)
                    }
                }
            } else {
                ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 200, minTrailing: 200) {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 100, minTrailing: 100) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 0, pane: panes[0], isCompact: false)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 1, pane: panes[1], isCompact: false)
                    }
                } trailing: {
                    ResizableSplitView(axis: .vertical, initialRatio: 0.5, minLeading: 100, minTrailing: 100) {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 2, pane: panes[2], isCompact: false)
                    } trailing: {
                        SingleLocalPaneCard(vm: vm, settings: settings, paneIndex: 3, pane: panes[3], isCompact: false)
                    }
                }
            }
        }
    }
}

private struct SingleLocalPaneCard: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    let paneIndex: Int
    let pane: LocalPaneState
    let isCompact: Bool

    @State private var isRemoteDropTargeted = false
    @State private var cardWidthTier: PaneWidthTier = .wide
    @State private var isEditingPath = false
    @State private var showInlineFilter = false
    @FocusState private var isPathFieldFocused: Bool
    @FocusState private var isFilterFieldFocused: Bool

    private var isMultiPane: Bool { vm.localPanes.count > 1 }
    private var isPaneFocused: Bool { vm.focusedSide == .local && vm.activeLocalPaneID == pane.id }

    private var pathInputBinding: Binding<String> {
        Binding(
            get: { vm.localPanes.first(where: { $0.id == pane.id })?.pathInput ?? pane.directoryURL.path },
            set: { newVal in
                if let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) {
                    vm.localPanes[idx].pathInput = newVal
                }
            }
        )
    }

    private var searchQueryBinding: Binding<String> {
        Binding(
            get: { vm.localPanes.first(where: { $0.id == pane.id })?.searchQuery ?? "" },
            set: { newVal in
                if let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) {
                    vm.localPanes[idx].searchQuery = newVal
                }
            }
        )
    }

    private var selectionBinding: Binding<Set<String>> {
        Binding(
            get: { vm.localPanes.first(where: { $0.id == pane.id })?.selectedIDs ?? [] },
            set: { newVal in
                if let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) {
                    vm.localPanes[idx].selectedIDs = newVal
                    vm.focusLocalPane(pane.id)
                }
            }
        )
    }

    private var sortOrderBinding: Binding<[KeyPathComparator<LocalFileItem>]> {
        Binding(
            get: {
                guard let current = vm.localPanes.first(where: { $0.id == pane.id }) else { return [] }
                let order: SortOrder = current.sortAscending ? .forward : .reverse
                switch current.sortField {
                case .defaultOrder: return []
                case .name: return [KeyPathComparator(\.name, order: order)]
                case .size: return [KeyPathComparator(\.sortableSize, order: order)]
                case .modified: return [KeyPathComparator(\.sortableModifiedTime, order: order)]
                }
            },
            set: { newOrder in
                guard let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) else { return }
                guard let first = newOrder.first else {
                    vm.localPanes[idx].sortField = .defaultOrder
                    vm.localPanes[idx].sortAscending = true
                    return
                }
                vm.localPanes[idx].sortAscending = (first.order == .forward)
                if first.keyPath == \LocalFileItem.name {
                    vm.localPanes[idx].sortField = .name
                } else if first.keyPath == \LocalFileItem.sortableSize {
                    vm.localPanes[idx].sortField = .size
                } else if first.keyPath == \LocalFileItem.sortableModifiedTime {
                    vm.localPanes[idx].sortField = .modified
                } else {
                    vm.localPanes[idx].sortField = .defaultOrder
                }
            }
        )
    }

    private var folderTitle: String {
        let name = pane.directoryURL.lastPathComponent
        return name.isEmpty ? "/" : name
    }

    var body: some View {
        VStack(spacing: 0) {
            finderHeaderBar
            fileTable
            Divider()
            paneFooter
        }
        .onDrop(of: [DragPayloadHelper.remoteDragUTI], isTargeted: $isRemoteDropTargeted) { providers in
            DragPayloadHelper.loadRemoteDrop(from: providers) { sourceWindowID, sourceRemotePaneID, items in
                vm.handleRemoteDrop(sourceWindowID: sourceWindowID, sourceRemotePaneID: sourceRemotePaneID, items: items, destination: pane.directoryURL)
            }
            return true
        }
        .onChange(of: pane.directoryURL) { _, _ in
            isEditingPath = false
            showInlineFilter = false
        }
        .overlay {
            if isRemoteDropTargeted {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08))
                    .overlay(
                        Label(settings.tf("local.dropDownloadHint", folderTitle), systemImage: "arrow.down.circle.fill")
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
        .background(PaneWidthTierReader(narrowThreshold: 275, wideThreshold: 375, tier: $cardWidthTier))
        .simultaneousGesture(
            TapGesture().onEnded {
                vm.focusLocalPane(pane.id)
            }
        )
    }

    private var finderHeaderBar: some View {
        let isNarrow = (cardWidthTier == .narrow)
        let filteringActive = (showInlineFilter || !pane.searchQuery.isEmpty)
        return HStack(spacing: isNarrow ? 2 : 4) {
            HStack(spacing: 1) {
                FinderNavIconButton(
                    systemImage: "chevron.left",
                    isDisabled: !pane.canGoBack,
                    compact: isNarrow,
                    helpText: settings.t("common.back")
                ) {
                    vm.navigateLocalPaneBack(id: pane.id)
                }
                FinderNavIconButton(
                    systemImage: "chevron.right",
                    isDisabled: !pane.canGoForward,
                    compact: isNarrow,
                    helpText: settings.t("common.forward")
                ) {
                    vm.navigateLocalPaneForward(id: pane.id)
                }
            }

            folderMenu

            if isMultiPane && settings.multiPaneDownloadTarget == paneIndex {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.accentColor)
                    .persistentTooltip(settings.t("local.defaultDownloadBadge"))
            }

            if isEditingPath {
                HStack(spacing: 4) {
                    TextField(settings.t("local.pathPlaceholder"), text: pathInputBinding)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .focused($isPathFieldFocused)
                        .onSubmit {
                            vm.submitLocalPathInput(id: pane.id)
                            isEditingPath = false
                        }
                        .onExitCommand {
                            pathInputBinding.wrappedValue = pane.directoryURL.path
                            isEditingPath = false
                        }
                        .onChange(of: isPathFieldFocused) { oldFocused, newFocused in
                            if oldFocused && !newFocused && isEditingPath {
                                pathInputBinding.wrappedValue = pane.directoryURL.path
                                isEditingPath = false
                            }
                        }
                    Button {
                        pathInputBinding.wrappedValue = pane.directoryURL.path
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
                inlineFilterControl
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                inlineBreadcrumbView
            }

            if !(isNarrow && filteringActive) {
                if filteringActive {
                    inlineFilterControl
                } else {
                    FinderNavIconButton(
                        systemImage: "magnifyingglass",
                        isActive: filteringActive,
                        compact: isNarrow,
                        helpText: settings.t("search.currentFolderHelp")
                    ) {
                        vm.focusLocalPane(pane.id)
                        isEditingPath = false
                        showInlineFilter = true
                        DispatchQueue.main.async { isFilterFieldFocused = true }
                    }
                }
                FinderGlobalSearchButton(
                    compact: isNarrow,
                    isActive: vm.showLocalGlobalSearch && (vm.globalLocalTargetPaneID ?? vm.activeLocalPaneID) == pane.id,
                    helpText: settings.t("search.localGlobalBtnHelp")
                ) {
                    let isTargetOpen = vm.showLocalGlobalSearch && (vm.globalLocalTargetPaneID ?? vm.activeLocalPaneID) == pane.id
                    let q = pane.searchQuery
                    if isTargetOpen && q.isEmpty {
                        vm.showLocalGlobalSearch = false
                    } else {
                        if !q.isEmpty, let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) {
                            vm.localPanes[idx].searchQuery = ""
                        }
                        showInlineFilter = false
                        vm.focusLocalPane(pane.id)
                        vm.openLocalGlobalSearch(initialQuery: q, paneID: pane.id)
                    }
                }
            }

            newPaneIconMenu
            moreActionsMenu

            if isMultiPane {
                FinderNavIconButton(
                    systemImage: "xmark",
                    compact: isNarrow,
                    helpText: settings.t("local.closePane")
                ) {
                    vm.closeLocalPane(id: pane.id)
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

    private var inlineBreadcrumbView: some View {
        let parts = pane.directoryURL.path.split(separator: "/").map(String.init)
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        HStack(spacing: 3) {
                            Button {
                                vm.navigateLocalPane(id: pane.id, to: URL(fileURLWithPath: "/"))
                            } label: {
                                Text(parts.isEmpty ? "/" : "Macintosh HD")
                                    .font(.caption.weight(parts.isEmpty ? .semibold : .regular))
                                    .foregroundStyle(parts.isEmpty ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)

                            ForEach(Array(parts.enumerated()), id: \.offset) { index, seg in
                                Image(systemName: "arrowtriangle.right.fill")
                                    .font(.system(size: 6))
                                    .foregroundStyle(.tertiary)
                                let fullPath = "/" + parts.prefix(index + 1).joined(separator: "/")
                                let segURL = URL(fileURLWithPath: fullPath)
                                Button {
                                    vm.navigateLocalPane(id: pane.id, to: segURL)
                                } label: {
                                    Text(seg)
                                        .font(.caption.weight(index == parts.count - 1 ? .semibold : .regular))
                                        .foregroundStyle(index == parts.count - 1 ? Color.primary : Color.secondary)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                .onDrop(of: [DragPayloadHelper.remoteDragUTI], isTargeted: nil) { providers in
                                    DragPayloadHelper.loadRemoteDrop(from: providers) { sourceWindowID, sourceRemotePaneID, items in
                                        vm.handleRemoteDrop(sourceWindowID: sourceWindowID, sourceRemotePaneID: sourceRemotePaneID, items: items, destination: segURL)
                                    }
                                    return true
                                }
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 8)

                        Color.clear
                            .frame(width: 1, height: 1)
                            .id("__LOCAL_BC_END__")
                    }
                    .frame(minWidth: max(0, geo.size.width), minHeight: geo.size.height, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        vm.focusLocalPane(pane.id)
                        pathInputBinding.wrappedValue = pane.directoryURL.path
                        isEditingPath = true
                        DispatchQueue.main.async { isPathFieldFocused = true }
                    }
                }
                .scrollIndicators(.never)
                .onAppear {
                    proxy.scrollTo("__LOCAL_BC_END__", anchor: .trailing)
                }
                .onChange(of: pane.directoryURL.path) { _, _ in
                    proxy.scrollTo("__LOCAL_BC_END__", anchor: .trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var inlineFilterControl: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(settings.t("search.currentFolderPlaceholder"), text: searchQueryBinding)
                .textFieldStyle(.plain)
                .font(.caption)
                .focused($isFilterFieldFocused)
                .frame(minWidth: cardWidthTier == .narrow ? 44 : 104, maxWidth: cardWidthTier == .narrow ? .infinity : 148)
                .onExitCommand {
                    searchQueryBinding.wrappedValue = ""
                    showInlineFilter = false
                }
            Button {
                searchQueryBinding.wrappedValue = ""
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

    private var newPaneIconMenu: some View {
        Menu {
            Button {
                vm.addLocalPaneWithPicker()
            } label: {
                Label(settings.t("local.chooseOtherFolder"), systemImage: "folder.badge.plus")
            }

            Divider()

            Section(settings.t("local.section.common")) {
                if let u = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.downloads")) { vm.addLocalPane(url: u) }
                }
                if let u = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.desktop")) { vm.addLocalPane(url: u) }
                }
                if let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.documents")) { vm.addLocalPane(url: u) }
                }
                Button(settings.t("local.home")) {
                    vm.addLocalPane(url: FileManager.default.homeDirectoryForCurrentUser)
                }
                Button(settings.t("local.applications")) {
                    vm.addLocalPane(url: URL(fileURLWithPath: "/Applications"))
                }
                Button(settings.t("local.tmp")) {
                    vm.addLocalPane(url: URL(fileURLWithPath: "/tmp"))
                }
            }

            let volumes = localMountedVolumes()
            let subfolders = pane.items.filter(\.isDirectory).prefix(12)
            if !volumes.isEmpty || !subfolders.isEmpty || !settings.recentLocalDirectories.isEmpty {
                Divider()
            }

            if !volumes.isEmpty {
                Menu(settings.t("local.volumes")) {
                    ForEach(volumes, id: \.path) { vol in
                        Button(vol.lastPathComponent) {
                            vm.addLocalPane(url: vol)
                        }
                    }
                }
            }

            if !subfolders.isEmpty {
                Menu(settings.t("local.subfolders")) {
                    ForEach(Array(subfolders)) { sub in
                        Button(sub.name) {
                            vm.addLocalPane(url: sub.url)
                        }
                    }
                }
            }

            if !settings.recentLocalDirectories.isEmpty {
                Menu(settings.t("local.recent")) {
                    ForEach(settings.recentLocalDirectories, id: \.self) { recent in
                        Button(recent) {
                            vm.addLocalPane(url: URL(fileURLWithPath: recent))
                        }
                    }
                    Divider()
                    Button(settings.t("local.clearRecent")) {
                        settings.clearRecentLocalDirectories()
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
        .persistentTooltip(settings.t("local.newPane.help"))
    }

    private var moreActionsMenu: some View {
        let currentField = vm.localPanes.first(where: { $0.id == pane.id })?.sortField ?? .defaultOrder
        let currentAsc = vm.localPanes.first(where: { $0.id == pane.id })?.sortAscending ?? true
        return Menu {
            menuCheckItem(
                settings.t("search.openWindow"),
                isOn: vm.showLocalGlobalSearch && (vm.globalLocalTargetPaneID ?? vm.activeLocalPaneID) == pane.id
            ) {
                if vm.showLocalGlobalSearch && (vm.globalLocalTargetPaneID ?? vm.activeLocalPaneID) == pane.id {
                    vm.showLocalGlobalSearch = false
                } else {
                    vm.openLocalGlobalSearch(paneID: pane.id)
                }
            }
            Button {
                pathInputBinding.wrappedValue = pane.directoryURL.path
                isEditingPath = true
                DispatchQueue.main.async { isPathFieldFocused = true }
            } label: {
                Label(settings.t("common.editPath"), systemImage: "text.cursor")
            }
            Button {
                vm.presentNewLocalFolder(paneID: pane.id)
            } label: {
                Label(settings.t("local.newFolder"), systemImage: "folder.badge.plus")
            }
            Button {
                vm.navigateLocalPaneUp(id: pane.id)
            } label: {
                Label(settings.t("common.parentDir"), systemImage: "chevron.up")
            }
            .disabled(pane.directoryURL.path == "/")
            Button {
                vm.refreshLocalPane(id: pane.id)
            } label: {
                Label(settings.t("common.refresh"), systemImage: "arrow.clockwise")
            }

            Divider()

            Toggle(
                isOn: Binding(
                    get: { settings.showHiddenLocalFiles },
                    set: { newValue in
                        settings.showHiddenLocalFiles = newValue
                        vm.refreshAllLocalPanes()
                    }
                )
            ) {
                Label(
                    settings.t("local.hidden"),
                    systemImage: settings.showHiddenLocalFiles ? "eye" : "eye.slash"
                )
            }

            Menu(settings.t("sort.menu")) {
                menuCheckItem(settings.t("sort.default"), isOn: currentField == .defaultOrder) {
                    setSort(field: .defaultOrder, ascending: true)
                }
                Divider()
                menuCheckItem("\(settings.t("sort.byName")) (\(settings.t("sort.asc")))", isOn: currentField == .name && currentAsc) {
                    setSort(field: .name, ascending: true)
                }
                menuCheckItem("\(settings.t("sort.byName")) (\(settings.t("sort.desc")))", isOn: currentField == .name && !currentAsc) {
                    setSort(field: .name, ascending: false)
                }
                menuCheckItem("\(settings.t("sort.bySize")) (\(settings.t("sort.asc")))", isOn: currentField == .size && currentAsc) {
                    setSort(field: .size, ascending: true)
                }
                menuCheckItem("\(settings.t("sort.bySize")) (\(settings.t("sort.desc")))", isOn: currentField == .size && !currentAsc) {
                    setSort(field: .size, ascending: false)
                }
                menuCheckItem("\(settings.t("sort.byModified")) (\(settings.t("sort.asc")))", isOn: currentField == .modified && currentAsc) {
                    setSort(field: .modified, ascending: true)
                }
                menuCheckItem("\(settings.t("sort.byModified")) (\(settings.t("sort.desc")))", isOn: currentField == .modified && !currentAsc) {
                    setSort(field: .modified, ascending: false)
                }
            }

            Button {
                vm.calculateLocalFolderSizes(paneID: pane.id)
            } label: {
                Label(settings.t("common.calcAllFolderSizes"), systemImage: "internaldrive")
            }

            Divider()

            if isMultiPane {
                Button(settings.multiPaneDownloadTarget == paneIndex ? settings.t("local.unsetDefault") : settings.t("local.setDefault")) {
                    settings.multiPaneDownloadTarget = (settings.multiPaneDownloadTarget == paneIndex) ? -1 : paneIndex
                }
            }
            if vm.localPanes.count >= 3 {
                Button(settings.t("local.toggleLayout")) {
                    settings.localPaneLayoutMode = (settings.localPaneLayoutMode == "grid") ? "stack" : "grid"
                }
            }
            Button(settings.t("local.openInFinder")) {
                NSWorkspace.shared.open(pane.directoryURL)
            }
            if isMultiPane {
                Divider()
                Button(settings.t("local.closePane"), role: .destructive) {
                    vm.closeLocalPane(id: pane.id)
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

    private func menuCheckItem(_ title: String, isOn: Bool, systemImage: String? = nil, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
    }

    private func setSort(field: FileSortField, ascending: Bool) {
        if let idx = vm.localPanes.firstIndex(where: { $0.id == pane.id }) {
            vm.localPanes[idx].sortField = field
            vm.localPanes[idx].sortAscending = ascending
        }
    }

    private var folderMenu: some View {
        Menu {
            Button {
                vm.chooseFolderForLocalPane(id: pane.id)
            } label: {
                Label(settings.t("local.chooseOtherFolder"), systemImage: "folder.badge.plus")
            }

            Divider()

            Section(settings.t("local.section.common")) {
                if let u = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.downloads")) { vm.navigateLocalPane(id: pane.id, to: u) }
                }
                if let u = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.desktop")) { vm.navigateLocalPane(id: pane.id, to: u) }
                }
                if let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    Button(settings.t("local.documents")) { vm.navigateLocalPane(id: pane.id, to: u) }
                }
                Button(settings.t("local.home")) {
                    vm.navigateLocalPane(id: pane.id, to: FileManager.default.homeDirectoryForCurrentUser)
                }
                Button(settings.t("local.applications")) {
                    vm.navigateLocalPane(id: pane.id, to: URL(fileURLWithPath: "/Applications"))
                }
                Button(settings.t("local.tmp")) {
                    vm.navigateLocalPane(id: pane.id, to: URL(fileURLWithPath: "/tmp"))
                }
            }

            let volumes = localMountedVolumes()
            if !volumes.isEmpty {
                Menu(settings.t("local.volumes")) {
                    ForEach(volumes, id: \.path) { vol in
                        Button(vol.lastPathComponent) {
                            vm.navigateLocalPane(id: pane.id, to: vol)
                        }
                    }
                }
            }

            let subfolders = pane.items.filter(\.isDirectory).prefix(12)
            if !subfolders.isEmpty {
                Menu(settings.t("local.subfolders")) {
                    ForEach(Array(subfolders)) { sub in
                        Button(sub.name) {
                            vm.navigateLocalPane(id: pane.id, to: sub.url)
                        }
                    }
                }
            }

            if !settings.recentLocalDirectories.isEmpty {
                Menu(settings.t("local.recent")) {
                    ForEach(settings.recentLocalDirectories, id: \.self) { recent in
                        Button(recent) {
                            vm.navigateLocalPane(id: pane.id, to: URL(fileURLWithPath: recent))
                        }
                    }
                    Divider()
                    Button(settings.t("local.clearRecent")) {
                        settings.clearRecentLocalDirectories()
                    }
                }
            }

            Divider()

            if isMultiPane {
                Button(settings.multiPaneDownloadTarget == paneIndex ? settings.t("local.unsetDefault") : settings.t("local.setDefault")) {
                    if settings.multiPaneDownloadTarget == paneIndex {
                        settings.multiPaneDownloadTarget = -1
                    } else {
                        settings.multiPaneDownloadTarget = paneIndex
                    }
                }
            }

            Button(settings.t("local.openInFinder")) {
                NSWorkspace.shared.open(pane.directoryURL)
            }
        } label: {
            Image(systemName: "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .persistentTooltip(settings.t("local.switchFolder"))
    }

    @ViewBuilder
    private var fileTable: some View {
        let isFiltering = !pane.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let useCompactColumns = isCompact || cardWidthTier != .wide
        ZStack {
            if useCompactColumns {
                Table(of: LocalFileItem.self, selection: selectionBinding, sortOrder: sortOrderBinding) {
                    TableColumn(settings.t("common.col.name"), value: \.name) { item in
                        localItemRow(item)
                    }
                    .width(min: 76, ideal: 155)

                    TableColumn(settings.t("common.col.size"), value: \.sortableSize) { item in
                        localSizeCell(item)
                    }
                    .width(min: 46, ideal: 64, max: 86)
                } rows: {
                    ForEach(pane.displayedItems) { item in
                        TableRow(item)
                            .itemProvider { draggedLocalProvider(for: item) }
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: LocalFileItem.ID.self) { ids in
                    localContextMenu(ids: ids)
                } primaryAction: { ids in
                    handlePrimaryAction(ids: ids)
                }
            } else {
                Table(of: LocalFileItem.self, selection: selectionBinding, sortOrder: sortOrderBinding) {
                    TableColumn(settings.t("common.col.name"), value: \.name) { item in
                        localItemRow(item)
                    }
                    .width(min: 95, ideal: 200)

                    TableColumn(settings.t("common.col.size"), value: \.sortableSize) { item in
                        localSizeCell(item)
                    }
                    .width(min: 50, ideal: 66, max: 88)

                    TableColumn(settings.t("common.col.modified"), value: \.sortableModifiedTime) { item in
                        Text(TimeCalibrator.formatLocal(item.modifiedAt))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .width(min: 92, ideal: 110, max: 128)
                } rows: {
                    ForEach(pane.displayedItems) { item in
                        TableRow(item)
                            .itemProvider { draggedLocalProvider(for: item) }
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: LocalFileItem.ID.self) { ids in
                    localContextMenu(ids: ids)
                } primaryAction: { ids in
                    handlePrimaryAction(ids: ids)
                }
            }

            if isFiltering && pane.displayedItems.isEmpty {
                Text(settings.t("remote.emptyFiltered"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .background(TableScrollerStabilizer())
    }

    private func draggedLocalProvider(for item: LocalFileItem) -> NSItemProvider {
        let targets: [LocalFileItem]
        if pane.selectedIDs.contains(item.id) {
            targets = pane.displayedItems.filter { pane.selectedIDs.contains($0.id) }
        } else {
            targets = [item]
        }
        return DragPayloadHelper.makeLocalItemProvider(primaryURL: item.url, allURLs: targets.map(\.url))
    }

    @ViewBuilder
    private func localItemRow(_ item: LocalFileItem) -> some View {
        let content = HStack(spacing: 4) {
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 9)
            } else {
                Spacer().frame(width: 9)
            }
            Image(nsImage: LocalFileIconCache.icon(for: item.url, isDirectory: item.isDirectory))
                .resizable()
                .frame(width: 15, height: 15)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .lineLimit(1)
                if let rel = item.relativePath, !rel.isEmpty {
                    Text(rel)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())

        if item.isDirectory {
            LocalFolderDropRowView(folderURL: item.url, vm: vm) {
                content
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func localSizeCell(_ item: LocalFileItem) -> some View {
        if item.isDirectory && item.isCalculatingSize && item.calculatedSize == nil {
            ProgressView()
                .controlSize(.mini)
        } else {
            Text(item.formattedSize)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private func localContextMenu(ids: Set<LocalFileItem.ID>) -> some View {
        let targets = pane.displayedItems.filter { ids.contains($0.id) }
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
            let selectedDirs = targets.filter(\.isDirectory)
            if !selectedDirs.isEmpty {
                Button(settings.t("common.calcFolderSize")) {
                    vm.calculateLocalFolderSizes(paneID: pane.id, urls: selectedDirs.map(\.url))
                }
            }
            if targets.count == 1, let single = targets.first {
                Button(single.isDirectory ? settings.t("local.openFolder") : settings.t("local.openFile")) {
                    if single.isDirectory {
                        vm.navigateLocalPane(id: pane.id, to: single.url)
                    } else {
                        NSWorkspace.shared.open(single.url)
                    }
                }
                if single.relativePath != nil {
                    Button(settings.t("search.jumpToParent")) {
                        vm.navigateLocalPane(id: pane.id, to: single.url.deletingLastPathComponent(), selectFileURL: single.url)
                    }
                }
                if single.isDirectory {
                    Button(settings.t("local.openInNewPane")) {
                        vm.addLocalPane(url: single.url)
                    }
                }
            }
            Button(settings.t("local.revealInFinder")) {
                NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url))
            }
            Divider()
        }
        Button(settings.t("local.newFolder")) {
            vm.presentNewLocalFolder(paneID: pane.id)
        }
        Button(settings.t("common.calcAllFolderSizes")) {
            vm.calculateLocalFolderSizes(paneID: pane.id)
        }
    }

    private func handlePrimaryAction(ids: Set<LocalFileItem.ID>) {
        let targets = pane.displayedItems.filter { ids.contains($0.id) }
        if targets.count == 1, let single = targets.first {
            if single.isDirectory {
                vm.navigateLocalPane(id: pane.id, to: single.url)
            } else {
                NSWorkspace.shared.open(single.url)
            }
        } else {
            for file in targets where !file.isDirectory {
                NSWorkspace.shared.open(file.url)
            }
        }
    }

    private var paneFooter: some View {
        let isFiltering = !pane.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            Text(isFiltering
                 ? "\(pane.displayedItems.count) / \(pane.items.count)"
                 : settings.tf("common.itemsCount", pane.items.count))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            let selectedURLs = pane.displayedItems.filter { pane.selectedIDs.contains($0.id) }.map(\.url)
            if !selectedURLs.isEmpty && vm.hasAnyConnectedRemotePane {
                let connected = vm.connectedRemotePanes
                if connected.count == 1, let singleRemote = connected.first {
                    Button {
                        vm.enqueueUploads(urls: selectedURLs, targetPaneID: singleRemote.id)
                    } label: {
                        Label(settings.t("common.upload"), systemImage: "arrow.up.circle.fill")
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                } else {
                    Menu {
                        ForEach(Array(vm.remotePanes.enumerated()), id: \.element.id) { index, rPane in
                            if rPane.isConnected {
                                Button(settings.tf("remote.toPane", vm.remotePaneDisplayLabel(at: index))) {
                                    vm.enqueueUploads(urls: selectedURLs, targetPaneID: rPane.id)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.circle.fill")
                            Text(settings.t("common.upload"))
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .glassPill(isActive: true, cornerRadius: 6)
                    } primaryAction: {
                        vm.enqueueUploads(urls: selectedURLs)
                    }
                    .controlSize(.mini)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, isCompact ? 10 : 12)
        .frame(height: 22)
        .background(.bar)
    }
}

private func localMountedVolumes() -> [URL] {
    let fm = FileManager.default
    guard let urls = try? fm.contentsOfDirectory(
        at: URL(fileURLWithPath: "/Volumes"),
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else { return [] }
    return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

struct LocalFolderDropRowView<Content: View>: View {
    let folderURL: URL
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
            .onDrop(of: [DragPayloadHelper.remoteDragUTI], isTargeted: $isTargeted) { providers in
                DragPayloadHelper.loadRemoteDrop(from: providers) { sourceWindowID, sourceRemotePaneID, items in
                    vm.handleRemoteDrop(sourceWindowID: sourceWindowID, sourceRemotePaneID: sourceRemotePaneID, items: items, destination: folderURL)
                }
                return true
            }
    }
}
