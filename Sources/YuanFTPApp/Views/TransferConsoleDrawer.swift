import SwiftUI
import YuanFTPCore

struct TransferConsoleDrawer: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                GlassSegmentedControl(
                    items: [
                        (0, settings.tf("drawer.transfers", vm.transfers.count)),
                        (1, settings.tf("drawer.logs", vm.logs.count))
                    ],
                    selection: $vm.activeDrawerTab
                )

                Button {
                    settings.multiEndpointEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: settings.multiEndpointEnabled ? "bolt.fill" : "arrow.left.arrow.right")
                            .font(.caption2)
                        Text(settings.multiEndpointEnabled
                             ? settings.tf("drawer.modeMulti", settings.multiEndpointCount)
                             : settings.t("drawer.modeStandard"))
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .foregroundStyle(settings.multiEndpointEnabled ? Color.white : Color.primary)
                    .glassPill(isActive: settings.multiEndpointEnabled, cornerRadius: 12)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .persistentTooltip(settings.multiEndpointEnabled ? settings.t("drawer.modeMulti.help") : settings.t("drawer.modeStandard.help"))

                Spacer()

                if vm.activeDrawerTab == 0 {
                    Button {
                        vm.clearCompletedTransfers()
                    } label: {
                        Text(settings.t("drawer.clearCompleted"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .glassPill(isDisabled: vm.transfers.isEmpty, cornerRadius: 7)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.transfers.isEmpty)

                    Button {
                        vm.clearAllTransfers()
                    } label: {
                        Text(settings.t("drawer.clearAll"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .glassPill(isDisabled: vm.transfers.isEmpty, cornerRadius: 7)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.transfers.isEmpty)
                } else {
                    Button {
                        vm.clearLogs()
                    } label: {
                        Text(settings.t("drawer.clearLogs"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .glassPill(isDisabled: vm.logs.isEmpty, cornerRadius: 7)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.logs.isEmpty)
                }

                FinderNavIconButton(
                    systemImage: "chevron.down",
                    helpText: settings.t("drawer.collapse")
                ) {
                    vm.showBottomDrawer = false
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(.bar)

            Divider()

            if vm.activeDrawerTab == 0 {
                transferQueueList
            } else {
                consoleView
            }
        }
    }

    private var transferQueueList: some View {
        Group {
            if vm.transfers.isEmpty {
                HStack {
                    Spacer()
                    Text(settings.t("drawer.emptyTransfers"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(vm.transfers) { task in
                            HStack(spacing: 10) {
                                Image(systemName: task.direction.iconName)
                                    .foregroundStyle(task.direction == .download ? Color.blue : Color.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(task.fileName)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        if task.endpointCount > 1 {
                                            Text("\(task.endpointCount)x")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor, in: Capsule())
                                        }
                                        if task.isVerifiedUpload {
                                            Image(systemName: "checkmark.seal.fill")
                                                .foregroundStyle(.green)
                                                .font(.caption2)
                                        }
                                        if let note = task.note, !note.isEmpty {
                                            Text(note)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    if task.status == .failed, let err = task.errorMessage {
                                        Text(err)
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                            .lineLimit(1)
                                    } else {
                                        ProgressView(value: task.progress)
                                            .progressViewStyle(.linear)
                                            .frame(maxWidth: 320)
                                    }
                                }

                                Spacer()

                                Text(task.status == .running ? task.formattedSpeed : task.status.displayName)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(statusColor(task.status))

                                Text("\(ByteSizeFormatter.format(task.transferredBytes)) / \(ByteSizeFormatter.format(max(task.totalBytes, task.transferredBytes)))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 135, alignment: .trailing)

                                if task.status == .queued || task.status == .running {
                                    Button {
                                        vm.cancelTransfer(task.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .persistentTooltip(settings.t("drawer.cancelTask"))
                                } else if task.status == .failed || task.status == .cancelled {
                                    Button(settings.t("common.retry")) { vm.retryTransfer(task) }
                                        .controlSize(.mini)
                                } else if task.direction == .download && task.status == .completed {
                                    Button(settings.t("common.open")) {
                                        NSWorkspace.shared.open(task.localURL)
                                    }
                                    .controlSize(.mini)
                                    Button(settings.t("common.reveal")) {
                                        NSWorkspace.shared.activateFileViewerSelecting([task.localURL])
                                    }
                                    .controlSize(.mini)
                                }

                                if task.status != .queued && task.status != .running {
                                    Button {
                                        vm.deleteTransfer(task.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .persistentTooltip(settings.t("common.delete"))
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .contextMenu {
                                if task.status == .failed || task.status == .cancelled {
                                    Button(settings.t("common.retry")) { vm.retryTransfer(task) }
                                }
                                if task.direction == .download && task.status == .completed {
                                    Button(settings.t("common.open")) {
                                        NSWorkspace.shared.open(task.localURL)
                                    }
                                    Button(settings.t("common.reveal")) {
                                        NSWorkspace.shared.activateFileViewerSelecting([task.localURL])
                                    }
                                }
                                Button(settings.t("common.delete"), role: .destructive) {
                                    vm.deleteTransfer(task.id)
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var consoleView: some View {
        let visibleLogs = vm.logs.count > 400 ? Array(vm.logs.suffix(400)) : vm.logs
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visibleLogs) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(Self.logTimeFormatter.string(from: entry.timestamp))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 54, alignment: .leading)
                                Text(prefix(for: entry.direction))
                                    .font(.system(size: 11, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(color(for: entry.direction))
                                    .frame(width: 24, alignment: .leading)
                                Text(entry.message)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(entry.direction == .error ? Color.red : Color.primary)
                                    .lineLimit(3)
                                Spacer(minLength: 4)
                                Button {
                                    vm.deleteLog(entry.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.borderless)
                                .persistentTooltip(settings.t("common.delete"))
                            }
                            .contextMenu {
                                Button(settings.t("common.copy")) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(entry.message, forType: .string)
                                }
                                Button(settings.t("common.delete"), role: .destructive) {
                                    vm.deleteLog(entry.id)
                                }
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .onChange(of: vm.logs.last?.id) { _, _ in
                    if let last = vm.logs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            if vm.activeProfile?.protocolType.isFTPFamily == true && vm.isConnected {
                Divider()
                HStack(spacing: 6) {
                    Text(settings.t("drawer.rawCmd"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    GlassTextField(
                        placeholder: settings.t("drawer.rawCmdPlaceholder"),
                        text: $vm.rawCommandText,
                        font: .system(size: 12, design: .monospaced),
                        compact: true
                    ) {
                        Task { await vm.sendRawCommand() }
                    }
                    Button(settings.t("common.send")) {
                        Task { await vm.sendRawCommand() }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                .background(.bar)
            }
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func statusColor(_ status: TransferStatus) -> Color {
        switch status {
        case .completed: return .green
        case .failed: return .red
        case .running: return .blue
        default: return .secondary
        }
    }

    private func prefix(for dir: LogDirection) -> String {
        switch dir {
        case .sent: return ">>>"
        case .received: return "<<<"
        case .info: return "***"
        case .error: return "ERR"
        }
    }

    private func color(for dir: LogDirection) -> Color {
        switch dir {
        case .sent: return .blue
        case .received: return .green
        case .info: return .secondary
        case .error: return .red
        }
    }
}

/// Slim 26pt folded status strip displayed along the bottom edge when the transfer drawer is collapsed.
struct CollapsedTransferStatusStrip: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        HStack(spacing: 10) {
            Button {
                vm.activeDrawerTab = 0
                vm.showBottomDrawer = true
            } label: {
                HStack(spacing: 4) {
                    if vm.activeTransferCount > 0 {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 10))
                    }
                    Text(settings.tf("drawer.transfers", vm.transfers.count))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundStyle(vm.activeTransferCount > 0 ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)

            Text("·")
                .font(.caption2)
                .foregroundStyle(.tertiary)

            Button {
                vm.activeDrawerTab = 1
                vm.showBottomDrawer = true
            } label: {
                Text(settings.tf("drawer.logs", vm.logs.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                settings.multiEndpointEnabled.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: settings.multiEndpointEnabled ? "bolt.fill" : "arrow.left.arrow.right")
                        .font(.system(size: 9))
                    Text(settings.multiEndpointEnabled
                         ? settings.tf("drawer.modeMulti", settings.multiEndpointCount)
                         : settings.t("drawer.modeStandard"))
                        .font(.caption2)
                }
                .foregroundStyle(settings.multiEndpointEnabled ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .persistentTooltip(settings.multiEndpointEnabled ? settings.t("drawer.modeMulti.help") : settings.t("drawer.modeStandard.help"))

            FinderNavIconButton(
                systemImage: "chevron.up",
                helpText: settings.t("toolbar.drawer")
            ) {
                vm.showBottomDrawer = true
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(.bar)
    }
}
