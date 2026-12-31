import SwiftUI
import YuanFTPCore

struct SubfolderUpdateSheet: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        SubfolderUpdateSheetContent(vm: vm, targetPane: vm.subfolderSheetRemotePane, settings: settings)
    }
}

private struct SubfolderUpdateSheetContent: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var targetPane: RemotePaneSession
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(settings.t("subfolder.title"))
                        .font(.title3.weight(.semibold))
                    Text(settings.t("subfolder.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if targetPane.isScanningSubfolders {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding()

            Divider()

            let changed = targetPane.subfolderSummaries.filter { !$0.isFirstVisit && $0.changeCount > 0 }
            let firstVisits = targetPane.subfolderSummaries.filter { $0.isFirstVisit }

            if targetPane.subfolderSummaries.isEmpty && !targetPane.isScanningSubfolders {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 36))
                        .foregroundStyle(.green)
                    Text(settings.t("subfolder.none"))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                List {
                    if !changed.isEmpty {
                        Section(settings.tf("subfolder.changedSection", changed.count)) {
                            ForEach(changed) { summary in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Label(summary.folderName, systemImage: "folder.badge.plus")
                                            .font(.callout.weight(.semibold))
                                        Spacer()
                                        Text(settings.tf("subfolder.summary", summary.addedItems.count, summary.modifiedItems.count))
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                        Button(settings.t("subfolder.enter")) {
                                            dismiss()
                                            Task { await targetPane.loadRemoteDirectory(path: summary.folderPath) }
                                        }
                                        .controlSize(.mini)

                                        let files = (summary.addedItems + summary.modifiedItems).filter { !$0.isDirectory }
                                        if !files.isEmpty {
                                            Button(settings.tf("subfolder.downloadAll", files.count)) {
                                                let needsPrompt = vm.localPanes.count > 1 && (settings.multiPaneDownloadTarget < 0 || settings.multiPaneDownloadTarget >= vm.localPanes.count)
                                                if needsPrompt {
                                                    dismiss()
                                                    vm.runAfterSheetDismiss {
                                                        targetPane.requestDownloads(items: files)
                                                    }
                                                } else {
                                                    targetPane.requestDownloads(items: files)
                                                }
                                            }
                                            .controlSize(.mini)
                                            .buttonStyle(.borderedProminent)
                                        }
                                    }
                                    Text(summary.folderPath)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)

                                    ForEach(summary.addedItems.prefix(8)) { item in
                                        Text("  + \(item.name) (\(item.formattedSize))")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                    ForEach(summary.modifiedItems.prefix(8)) { item in
                                        Text("  ~ \(item.name) (\(item.formattedSize))")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }

                    if !firstVisits.isEmpty {
                        Section(settings.tf("subfolder.firstVisitSection", firstVisits.count)) {
                            ForEach(firstVisits) { s in
                                HStack {
                                    Label(s.folderName, systemImage: "folder")
                                    Spacer()
                                    Text(s.folderPath)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button(settings.t("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(minWidth: 500, idealWidth: 620, maxWidth: 760, minHeight: 380, idealHeight: 480, maxHeight: 640)
    }
}
