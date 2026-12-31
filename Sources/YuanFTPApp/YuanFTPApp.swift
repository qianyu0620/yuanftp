import SwiftUI
import AppKit
import YuanFTPCore

struct WorkspaceLaunchRequest: Codable, Hashable {
    var id: UUID = UUID()
    var connectProfileID: UUID? = nil
    var initialPath: String? = nil
}

private struct ActiveWorkspaceVMKey: FocusedValueKey {
    typealias Value = WorkspaceViewModel
}

extension FocusedValues {
    var activeWorkspaceVM: WorkspaceViewModel? {
        get { self[ActiveWorkspaceVMKey.self] }
        set { self[ActiveWorkspaceVMKey.self] = newValue }
    }
}

final class YuanAppDelegate: NSObject, NSApplicationDelegate {
    private var isTerminatingAfterCleanup = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Show hover tooltips promptly (200 ms instead of default ~1.5–2 s).
        UserDefaults.standard.set(200, forKey: "NSInitialToolTipDelay")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminatingAfterCleanup { return .terminateNow }
        let vms = WorkspaceRegistry.shared.allViewModels
        guard !vms.isEmpty else { return .terminateNow }
        isTerminatingAfterCleanup = true
        var didReply = false
        let replyOnce: @MainActor () -> Void = {
            guard !didReply else { return }
            didReply = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        let cleanupTask = Task { @MainActor in
            for vm in vms {
                await vm.cleanupForWindowClose()
            }
            replyOnce()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            cleanupTask.cancel()
            replyOnce()
        }
        return .terminateLater
    }
}

private struct WorkspaceWindowHost: View {
    let request: WorkspaceLaunchRequest
    @ObservedObject var settings: AppSettings
    @StateObject private var vm = WorkspaceViewModel()
    @State private var didAutoConnect = false

    var body: some View {
        MainWindowView(vm: vm, settings: settings)
            .frame(minWidth: 1020, minHeight: 640)
            .focusedSceneValue(\.activeWorkspaceVM, vm)
            .task {
                guard !didAutoConnect, let profileID = request.connectProfileID else { return }
                didAutoConnect = true
                if let profile = vm.profiles.first(where: { $0.id == profileID }) {
                    await vm.activeRemotePane.connect(to: profile, initialPathOverride: request.initialPath)
                }
            }
            .onDisappear {
                Task { await vm.cleanupForWindowClose() }
            }
    }
}

@main
struct YuanFTPApp: App {
    @NSApplicationDelegateAdaptor(YuanAppDelegate.self) var appDelegate
    @ObservedObject private var settings = AppSettings.shared
    @FocusedValue(\.activeWorkspaceVM) private var focusedVM
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup(id: "workspace", for: WorkspaceLaunchRequest.self) { $req in
            WorkspaceWindowHost(request: req, settings: settings)
        } defaultValue: {
            WorkspaceLaunchRequest()
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1260, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(settings.t("menu.newConnection")) {
                    focusedVM?.presentNewConnection()
                }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(focusedVM == nil)

                Button(settings.t("window.newWindow")) {
                    openWindow(id: "workspace", value: WorkspaceLaunchRequest())
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandMenu(settings.t("menu.connection")) {
                Button(settings.t("menu.refreshRemote")) {
                    if let vm = focusedVM {
                        Task { await vm.refreshRemote() }
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!(focusedVM?.isConnected ?? false))

                Button(settings.t("search.openWindow")) {
                    if let vm = focusedVM {
                        if vm.focusedSide == .remote && vm.isConnected && vm.canListDirectory {
                            vm.openRemoteGlobalSearch()
                        } else {
                            vm.openLocalGlobalSearch()
                        }
                    }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(focusedVM == nil)

                Button(settings.t("menu.scanUpdates")) {
                    if let vm = focusedVM {
                        Task { await vm.scanSubfolderUpdates() }
                    }
                }
                .disabled(!((focusedVM?.isConnected ?? false) && (focusedVM?.canListDirectory ?? false)))

                Button(settings.t("sub.manageMenu")) {
                    focusedVM?.openSubscriptionSheet()
                }
                .disabled(focusedVM == nil)

                Divider()

                Button(settings.t("menu.disconnect")) {
                    if let vm = focusedVM {
                        Task { await vm.disconnect() }
                    }
                }
                .disabled(!(focusedVM?.isConnected ?? false))
            }
            CommandMenu(settings.t("menu.view")) {
                Toggle(settings.t("menu.dualPane"), isOn: $settings.showDualPane)
                    .keyboardShortcut("d", modifiers: [.command, .option])
                Toggle(
                    settings.t("menu.bottomDrawer"),
                    isOn: Binding(
                        get: { focusedVM?.showBottomDrawer ?? true },
                        set: { focusedVM?.showBottomDrawer = $0 }
                    )
                )
                .keyboardShortcut("j", modifiers: [.command])
                .disabled(focusedVM == nil)
                Toggle(
                    settings.t("menu.onlyChanged"),
                    isOn: Binding(
                        get: { focusedVM?.showOnlyChanged ?? false },
                        set: { focusedVM?.showOnlyChanged = $0 }
                    )
                )
                .disabled(!(focusedVM?.currentDiff?.hasChanges ?? false))
            }
            CommandGroup(replacing: .help) {
                Button(settings.t("guide.menuItem")) {
                    focusedVM?.activeUserGuideTab = .quickStart
                }
                .disabled(focusedVM == nil)
            }
        }

        Settings {
            SettingsView(settings: settings, isSheet: false)
                .frame(minWidth: 480, idealWidth: 520, maxWidth: 560, minHeight: 460, idealHeight: 600, maxHeight: 680)
        }
    }
}
