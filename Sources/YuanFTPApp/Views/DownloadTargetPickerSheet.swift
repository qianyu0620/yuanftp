import SwiftUI
import YuanFTPCore

struct DownloadTargetPickerSheet: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    let prompt: PendingDownloadPrompt
    @Environment(\.dismiss) private var dismiss

    @State private var rememberChoice = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(settings.t("picker.title"))
                        .font(.headline)
                    Text(settings.tf("picker.subtitle", prompt.items.count, previewNames))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Divider()

            VStack(spacing: 8) {
                ForEach(Array(vm.localPanes.enumerated()), id: \.element.id) { index, pane in
                    Button {
                        if rememberChoice {
                            settings.multiPaneDownloadTarget = index
                        }
                        vm.enqueueDownloads(items: prompt.items, destinationDir: pane.directoryURL, openWhenDone: prompt.openWhenDone, useMultiEndpoint: prompt.useMultiEndpoint, sourceRemotePaneID: prompt.sourceRemotePaneID)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Text(WorkspaceViewModel.paneBadge(index))
                                .font(.title3.weight(.bold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pane.directoryURL.lastPathComponent.isEmpty ? "/" : pane.directoryURL.lastPathComponent)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(pane.directoryURL.path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(10)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Toggle(settings.t("picker.remember"), isOn: $rememberChoice)
                .font(.caption)

            Divider()

            HStack {
                Button(settings.t("local.chooseOtherFolder")) {
                    let items = prompt.items
                    let openDone = prompt.openWhenDone
                    let multi = prompt.useMultiEndpoint
                    let sourcePaneID = prompt.sourceRemotePaneID
                    dismiss()
                    vm.runAfterSheetDismiss {
                        vm.chooseCustomDownloadFolderAndEnqueue(items: items, openWhenDone: openDone, useMultiEndpoint: multi, sourceRemotePaneID: sourcePaneID)
                    }
                }
                Spacer()
                Button(settings.t("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 460)
    }

    private var previewNames: String {
        prompt.items.prefix(3).map(\.name).joined(separator: ", ") + (prompt.items.count > 3 ? "..." : "")
    }
}
