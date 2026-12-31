import SwiftUI
import YuanFTPCore

struct SubscribedFoldersSheet: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let targetPane = vm.subscriptionSheetRemotePane
        let _ = vm.subscriptionRevision
        let allResults = targetPane.subscriptionResults
        let changedResults = allResults.filter(\.hasNotableAlert)
        let cleanResults = allResults.filter { !$0.hasNotableAlert }
        let serverSubs = targetPane.subscribedFoldersForCurrentServer
        let currentServerKey = targetPane.isConnected ? targetPane.activeProfile?.snapshotServerKey : nil
        let allSubs = vm.subscriptionStore.allSubscriptions()
        let otherServerSubs = allSubs.filter { $0.serverKey != currentServerKey }
        let allChangedFiles = targetPane.allSubscriptionChangedFiles

        VStack(spacing: 0) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bell.badge.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(settings.t("sub.sheetTitle"))
                        .font(.title3.weight(.semibold))
                    Text(settings.t("sub.sheetSubtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            // Live scan banner or explicit completeness / "暂无更新" summary banner
            if targetPane.isCheckingSubscriptions || vm.isCheckingAllSubscriptions {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    let liveText = vm.isCheckingAllSubscriptions
                        ? (vm.globalSubscriptionProgressText.isEmpty ? settings.t("sub.launchCheckingProgress") : vm.globalSubscriptionProgressText)
                        : (targetPane.subscriptionScanProgressText.isEmpty ? settings.t("sub.checkingProgress") : targetPane.subscriptionScanProgressText)
                    Text(liveText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
            } else if !allSubs.isEmpty {
                // Aggregate results across ALL displayed subscriptions (online pane + offline/global store)
                // so the verified "暂无更新" / incomplete summary banner always appears even when disconnected!
                let liveResultsMap: [String: SubscribedFolderCheckResult] = {
                    var map: [String: SubscribedFolderCheckResult] = [:]
                    for r in allResults { map[r.id] = r }
                    for list in vm.globalSubscriptionResultsByServer.values {
                        for r in list where map[r.id] == nil {
                            map[r.id] = r
                        }
                    }
                    return map
                }()
                let aggregateChangedCount = allSubs.reduce(0) { sum, sub in
                    sum + ((liveResultsMap[sub.id]?.hasChanges == true) ? 1 : 0)
                }
                let aggregateIncompleteCount = allSubs.reduce(0) { sum, sub in
                    if let res = liveResultsMap[sub.id] {
                        return sum + (res.hasIncompleteWarning ? 1 : 0)
                    }
                    if sub.lastCheckedAt != nil && !sub.lastCheckWasComplete {
                        return sum + 1
                    }
                    return sum
                }
                let aggregateVerifiedSubs = allSubs.filter { sub in
                    if let res = liveResultsMap[sub.id] { return res.isComplete }
                    return sub.lastCheckedAt != nil && sub.lastCheckWasComplete
                }
                let totalDirs = allSubs.reduce(0) { sum, sub in
                    sum + (liveResultsMap[sub.id]?.scannedDirectoryCount ?? sub.lastScannedDirectoryCount)
                }
                let totalFiles = allSubs.reduce(0) { sum, sub in
                    sum + (liveResultsMap[sub.id]?.scannedFileCount ?? sub.lastScannedFileCount)
                }
                if aggregateChangedCount > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "bell.badge.fill")
                            .foregroundStyle(.orange)
                        Text(settings.tf("sub.summaryHasUpdates", aggregateChangedCount, totalDirs))
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                } else if aggregateIncompleteCount > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(settings.tf("sub.summaryIncomplete", aggregateIncompleteCount))
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                } else if !aggregateVerifiedSubs.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(settings.tf("sub.summaryAllCleanVerified", aggregateVerifiedSubs.count, totalDirs, totalFiles))
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.green.opacity(0.10))
                }
            }

            Divider()

            // Action strip whenever there are any subscribed folders (online or offline)
            if !allSubs.isEmpty {
                HStack(spacing: 8) {
                    if targetPane.isConnected && !serverSubs.isEmpty {
                        Button {
                            targetPane.checkSubscribedFolders(manual: true, autoOpenSheetOnChanges: false)
                        } label: {
                            Label(settings.t("sub.recheckBtn"), systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(targetPane.isCheckingSubscriptions || vm.isCheckingAllSubscriptions)
                    }

                    if !otherServerSubs.isEmpty || !(targetPane.isConnected && !serverSubs.isEmpty) {
                        Button {
                            Task { await vm.checkAllSubscriptionsAcrossServers(isLaunchAuto: false) }
                        } label: {
                            Label(settings.t("sub.recheckAllServersBtn"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        .controlSize(.small)
                        .disabled(vm.isCheckingAllSubscriptions)
                    }

                    if !changedResults.isEmpty || vm.hasAnyGlobalSubscriptionChanges {
                        Button(settings.t("sub.ackAllBtn")) {
                            vm.acknowledgeAllGlobalSubscriptionResults()
                        }
                        .controlSize(.small)
                    }

                    Spacer()

                    if !allChangedFiles.isEmpty {
                        Button {
                            let needsPrompt = vm.localPanes.count > 1 && (settings.multiPaneDownloadTarget < 0 || settings.multiPaneDownloadTarget >= vm.localPanes.count)
                            if needsPrompt {
                                dismiss()
                                vm.runAfterSheetDismiss {
                                    targetPane.requestDownloads(items: allChangedFiles)
                                }
                            } else {
                                targetPane.requestDownloads(items: allChangedFiles)
                            }
                        } label: {
                            Label(settings.tf("sub.downloadAllBtn", allChangedFiles.count), systemImage: "arrow.down.circle.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(.bar)
                Divider()
            }

            // Content
            if targetPane.isConnected && !serverSubs.isEmpty {
                let resultsByID = Dictionary(uniqueKeysWithValues: allResults.map { ($0.id, $0) })
                let pendingOrScanningSubs = serverSubs.filter { sub in
                    if targetPane.isCheckingSubscriptions && targetPane.activeScanningSubscriptionID == sub.id {
                        return true
                    }
                    return resultsByID[sub.id] == nil
                }
                let scanningIDs = Set(pendingOrScanningSubs.map(\.id))
                let visibleChangedResults = changedResults.filter { !scanningIDs.contains($0.id) }
                let visibleCleanResults = cleanResults.filter { !scanningIDs.contains($0.id) }
                List {
                    if !pendingOrScanningSubs.isEmpty {
                        Section(settings.tf("sub.allServersSection", pendingOrScanningSubs.count)) {
                            ForEach(pendingOrScanningSubs) { sub in
                                if targetPane.isCheckingSubscriptions && targetPane.activeScanningSubscriptionID == sub.id {
                                    scanningSubscriptionRow(
                                        sub: sub,
                                        dirCount: targetPane.activeScanningSubDirCount,
                                        currentSubpath: targetPane.activeScanningSubpath,
                                        targetPane: targetPane
                                    )
                                } else {
                                    queuedSubscriptionRow(sub: sub, targetPane: targetPane)
                                }
                            }
                        }
                    }

                    if !visibleChangedResults.isEmpty {
                        Section(settings.tf("sub.changedSection", visibleChangedResults.count)) {
                            ForEach(visibleChangedResults) { result in
                                changedResultRow(result, targetPane: targetPane)
                            }
                        }
                    }

                    if !visibleCleanResults.isEmpty {
                        Section(settings.tf("sub.cleanSection", visibleCleanResults.count)) {
                            ForEach(visibleCleanResults) { result in
                                cleanResultRow(result, targetPane: targetPane)
                            }
                        }
                    }

                    if !otherServerSubs.isEmpty {
                        Section(settings.tf("sub.otherServersSection", otherServerSubs.count)) {
                            ForEach(otherServerSubs) { sub in
                                crossServerSubscriptionRow(sub)
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 0) {
                    if allSubs.isEmpty {
                        Spacer()
                        VStack(spacing: 10) {
                            Image(systemName: "bell.badge")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text(settings.t("sub.emptyTitle"))
                                .font(.headline)
                            Text(settings.t("sub.emptyHint"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }
                        .padding(24)
                        Spacer()
                    } else {
                        List {
                            Section(settings.tf("sub.allServersSection", allSubs.count)) {
                                ForEach(allSubs) { sub in
                                    crossServerSubscriptionRow(sub)
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            HStack {
                if !allSubs.isEmpty {
                    let serverLabel = (targetPane.isConnected && !serverSubs.isEmpty) ? " · \(targetPane.activeProfile?.displayTitle ?? "")" : ""
                    Text("\(allSubs.count)\(serverLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let toast = vm.toastMessage {
                    Text("· \(toast)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 4)
                }
                Spacer()
                Button(settings.t("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 660, maxWidth: 800, minHeight: 400, idealHeight: 520, maxHeight: 680)
    }

    @ViewBuilder
    private func scanningSubscriptionRow(sub: SubscribedFolder, dirCount: Int, currentSubpath: String, targetPane: RemotePaneSession) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(sub.folderName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(settings.tf("sub.rowScanningLive", dirCount, currentSubpath.isEmpty ? sub.path : currentSubpath))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(settings.t("subfolder.enter")) {
                dismiss()
                Task { await targetPane.loadRemoteDirectory(path: sub.path) }
            }
            .controlSize(.mini)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func queuedSubscriptionRow(sub: SubscribedFolder, targetPane: RemotePaneSession) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(sub.folderName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(targetPane.isCheckingSubscriptions ? settings.t("sub.rowQueuedWaiting") : sub.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(settings.t("subfolder.enter")) {
                dismiss()
                Task { await targetPane.loadRemoteDirectory(path: sub.path) }
            }
            .controlSize(.mini)
            Button(settings.t("sub.unsubscribeFolder"), role: .destructive) {
                targetPane.unsubscribePath(sub.path)
            }
            .controlSize(.mini)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func crossServerSubscriptionRow(_ sub: SubscribedFolder) -> some View {
        let isAlreadyConnected = vm.connectedPane(forServerKey: sub.serverKey) != nil
        let isLiveScanningThisRow = vm.isCheckingAllSubscriptions && vm.activeGlobalScanningSubID == sub.id
        let cachedResult = vm.globalSubscriptionResult(serverKey: sub.serverKey, resultID: sub.id)
        let hasChanges = cachedResult?.hasChanges == true
        let hasError = cachedResult?.errorMessage != nil
        let isIncomplete = cachedResult?.hasIncompleteWarning == true || (cachedResult == nil && sub.lastCheckedAt != nil && !sub.lastCheckWasComplete)
        let isVerifiedClean = !hasChanges && !hasError && !isIncomplete && ((cachedResult?.isComplete == true) || (sub.lastCheckedAt != nil && sub.lastCheckWasComplete))
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                if isLiveScanningThisRow {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: hasError || isIncomplete ? "exclamationmark.triangle.fill" : (hasChanges ? "bell.badge.fill" : (isVerifiedClean ? "checkmark.circle.fill" : "bell.fill")))
                        .foregroundStyle(hasError ? Color.red : (isIncomplete ? Color.orange : (hasChanges ? Color.orange : (isVerifiedClean ? Color.green : Color.orange))))
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(sub.folderName)
                            .font(.callout.weight(hasChanges ? .semibold : .medium))
                            .lineLimit(1)
                        Text(sub.serverDisplayName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                        if let cachedResult, cachedResult.hasChanges {
                            diffCountsBadge(
                                added: cachedResult.totalAddedCount,
                                modified: cachedResult.totalModifiedCount,
                                removed: cachedResult.totalRemovedCount
                            )
                        } else if isIncomplete {
                            Text(settings.t("sub.statusIncomplete"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        } else if isVerifiedClean {
                            Text(settings.t("sub.statusClean"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.14), in: Capsule())
                        } else {
                            Text(settings.t("sub.statusPendingCheck"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                    HStack(spacing: 6) {
                        if isLiveScanningThisRow {
                            Text(settings.tf("sub.rowScanningLive", vm.activeGlobalScanningDirCount, vm.activeGlobalScanningSubpath.isEmpty ? sub.path : vm.activeGlobalScanningSubpath))
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text(sub.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            let dirCount = cachedResult?.scannedDirectoryCount ?? sub.lastScannedDirectoryCount
                            let fileCount = cachedResult?.scannedFileCount ?? sub.lastScannedFileCount
                            if let cachedResult, cachedResult.hasIncompleteWarning {
                                Text("· \(settings.tf("sub.rowIncompleteStats", cachedResult.scannedDirectoryCount, cachedResult.failedPaths.count))")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else if dirCount > 0 {
                                Text("· \(settings.tf("sub.rowVerifiedStats", dirCount, fileCount))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            if let checked = cachedResult?.checkedAt ?? sub.lastCheckedAt {
                                Text("· \(TimeCalibrator.formatLocal(checked))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                Spacer()
                if isAlreadyConnected {
                    Button(settings.t("subfolder.enter")) {
                        dismiss()
                        vm.runAfterSheetDismiss { vm.jumpToSubscribedFolder(sub) }
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        dismiss()
                        vm.runAfterSheetDismiss { vm.jumpToSubscribedFolder(sub) }
                    } label: {
                        Label(settings.t("sub.connectAndJump"), systemImage: "arrow.right.circle.fill")
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                }
                if hasChanges || hasError {
                    Button(settings.t("remote.acknowledge")) {
                        vm.acknowledgeGlobalSubscriptionResult(serverKey: sub.serverKey, resultID: sub.id)
                    }
                    .controlSize(.mini)
                }
                Button(settings.t("sub.unsubscribeFolder"), role: .destructive) {
                    if let openPane = vm.connectedPane(forServerKey: sub.serverKey) {
                        openPane.unsubscribePath(sub.path)
                    } else {
                        vm.subscriptionStore.unsubscribe(serverKey: sub.serverKey, path: sub.path)
                        if var list = vm.globalSubscriptionResultsByServer[sub.serverKey] {
                            list.removeAll { $0.id == sub.id }
                            vm.globalSubscriptionResultsByServer[sub.serverKey] = list
                        }
                        vm.subscriptionRevision &+= 1
                        NotificationCenter.default.post(name: .yuanFTPSubscriptionsDidChange, object: nil)
                    }
                }
                .controlSize(.mini)
            }

            if let err = cachedResult?.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let cachedResult, cachedResult.hasChanges {
                ForEach(cachedResult.subpathDiffs) { diff in
                    VStack(alignment: .leading, spacing: 2) {
                        if diff.folderPath != sub.path {
                            HStack(spacing: 6) {
                                Text(diff.folderPath)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(settings.t("subfolder.enter")) {
                                    dismiss()
                                    vm.runAfterSheetDismiss {
                                        vm.jumpToRemoteServerPath(
                                            serverKey: sub.serverKey,
                                            serverDisplayName: sub.serverDisplayName,
                                            path: diff.folderPath
                                        )
                                    }
                                }
                                .controlSize(.mini)
                            }
                            .padding(.top, 1)
                        }
                        ForEach(diff.addedItems.prefix(6)) { item in
                            Text("  + \(item.name)\(item.isDirectory ? "/" : " (\(item.formattedSize))")")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        ForEach(diff.modifiedItems.prefix(6)) { item in
                            let oldSize = item.previousSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "?"
                            Text("  ~ \(item.name) (\(oldSize) → \(item.formattedSize))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        ForEach(diff.removedEntries.prefix(6), id: \.path) { entry in
                            Text("  − \(entry.name)\(entry.isDirectory ? "/" : "")")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func changedResultRow(_ result: SubscribedFolderCheckResult, targetPane: RemotePaneSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: result.errorMessage != nil ? "exclamationmark.triangle.fill" : "bell.badge.fill")
                    .foregroundStyle(result.errorMessage != nil ? Color.red : Color.orange)
                Text(result.subscription.folderName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if result.hasChanges {
                    diffCountsBadge(added: result.totalAddedCount, modified: result.totalModifiedCount, removed: result.totalRemovedCount)
                }
                Spacer()
                Button(settings.t("subfolder.enter")) {
                    dismiss()
                    Task { await targetPane.loadRemoteDirectory(path: result.subscription.path) }
                }
                .controlSize(.mini)
                .disabled(result.errorMessage != nil)

                let files = result.changedFiles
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

                Button(settings.t("remote.acknowledge")) {
                    targetPane.acknowledgeSubscriptionResult(result.id)
                }
                .controlSize(.mini)

                Button {
                    targetPane.unsubscribePath(result.subscription.path)
                } label: {
                    Image(systemName: "bell.slash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .persistentTooltip(settings.t("sub.unsubscribeFolder"))
            }

            HStack(spacing: 6) {
                Text(result.subscription.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if result.hasIncompleteWarning {
                    Text("· \(settings.tf("sub.rowIncompleteStats", result.scannedDirectoryCount, result.failedPaths.count))")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("· \(settings.tf("sub.rowVerifiedStats", result.scannedDirectoryCount, result.scannedFileCount))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text("· \(TimeCalibrator.formatLocal(result.checkedAt))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let err = result.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            ForEach(result.subpathDiffs) { diff in
                VStack(alignment: .leading, spacing: 2) {
                    if diff.folderPath != result.subscription.path {
                        HStack(spacing: 6) {
                            Text(diff.folderPath)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(settings.t("subfolder.enter")) {
                                dismiss()
                                Task { await targetPane.loadRemoteDirectory(path: diff.folderPath) }
                            }
                            .controlSize(.mini)
                        }
                        .padding(.top, 2)
                    }
                    ForEach(diff.addedItems.prefix(10)) { item in
                        Text("  + \(item.name)\(item.isDirectory ? "/" : " (\(item.formattedSize))")")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    ForEach(diff.modifiedItems.prefix(10)) { item in
                        let oldSize = item.previousSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "?"
                        Text("  ~ \(item.name) (\(oldSize) → \(item.formattedSize))")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    ForEach(diff.removedEntries.prefix(10), id: \.path) { entry in
                        Text("  − \(entry.name)\(entry.isDirectory ? "/" : "")")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .padding(.vertical, 5)
    }

    private func cleanResultRow(_ result: SubscribedFolderCheckResult, targetPane: RemotePaneSession) -> some View {
        HStack(spacing: 8) {
            if !result.isComplete {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: result.isFirstBaseline ? "camera.metering.spot" : "checkmark.circle.fill")
                    .foregroundStyle(result.isFirstBaseline ? Color.accentColor : Color.green)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(result.subscription.folderName)
                    .font(.callout.weight(.medium))
                HStack(spacing: 6) {
                    Text(result.subscription.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !result.isComplete {
                        Text("· \(settings.tf("sub.rowIncompleteStats", result.scannedDirectoryCount, result.failedPaths.count))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("· \(settings.tf("sub.rowVerifiedStats", result.scannedDirectoryCount, result.scannedFileCount))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text("· \(TimeCalibrator.formatLocal(result.checkedAt))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if !result.isComplete {
                Text(settings.t("remote.acknowledge"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                Text(result.isFirstBaseline ? settings.t("sub.statusBaseline") : settings.t("sub.statusClean"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(result.isFirstBaseline ? Color.accentColor : Color.green)
            }
            Button(settings.t("subfolder.enter")) {
                dismiss()
                Task { await targetPane.loadRemoteDirectory(path: result.subscription.path) }
            }
            .controlSize(.mini)
            Button(settings.t("sub.unsubscribeFolder"), role: .destructive) {
                targetPane.unsubscribePath(result.subscription.path)
            }
            .controlSize(.mini)
        }
        .padding(.vertical, 3)
    }

    private func diffCountsBadge(added: Int, modified: Int, removed: Int) -> some View {
        HStack(spacing: 4) {
            if added > 0 {
                Text("+\(added)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            }
            if modified > 0 {
                Text("~\(modified)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            if removed > 0 {
                Text("−\(removed)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Color.orange.opacity(0.12), in: Capsule())
    }
}
