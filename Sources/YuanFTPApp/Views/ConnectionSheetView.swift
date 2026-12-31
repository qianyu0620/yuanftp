import SwiftUI
import AppKit
import YuanFTPCore

private struct ActiveHelpBubble: Equatable {
    let id: String
    let text: String
    let anchor: CGRect
}

struct ConnectionSheetView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ConnectionProfile
    @State private var secret: String
    @State private var portText: String
    @State private var blockSizeText: String
    @State private var isTestingConnection = false
    @State private var testResultMessage: String?
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @State private var activeHelp: ActiveHelpBubble?

    init(vm: WorkspaceViewModel, settings: AppSettings, profile: ConnectionProfile, initialSecret: String) {
        self.vm = vm
        self.settings = settings
        _draft = State(initialValue: profile)
        _secret = State(initialValue: initialSecret)
        _portText = State(initialValue: "\(profile.port)")
        _blockSizeText = State(initialValue: "\(profile.tftpBlockSize)")
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    HStack {
                        Text(settings.t("conn.title"))
                            .font(.title3.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)

                    Divider()

                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            basicSection

                            if draft.protocolType == .s3 {
                                s3Section
                            } else {
                                hostSection
                            }

                            if draft.protocolType.isFTPFamily {
                                ftpOptionsSection
                            } else if draft.protocolType == .sftp {
                                sftpOptionsSection
                            } else if draft.protocolType == .tftp {
                                tftpOptionsSection
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 16)
                    }

                    if let msg = testResultMessage {
                        HStack(spacing: 6) {
                            Image(systemName: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(testSucceeded ? Color.green : Color.red)
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(testSucceeded ? Color.green : Color.red)
                                .lineLimit(2)
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .background((testSucceeded ? Color.green : Color.red).opacity(0.08))
                    }

                    Divider()

                    HStack {
                        Button(settings.t("common.cancel")) {
                            cancelConnectionTest()
                            dismiss()
                        }
                            .keyboardShortcut(.cancelAction)
                        Button {
                            runConnectionTest()
                        } label: {
                            if isTestingConnection {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(settings.t("conn.testing"))
                                }
                            } else {
                                Text(settings.t("conn.test"))
                            }
                        }
                        .disabled(!isFormValid || isTestingConnection)
                        Spacer()
                        Button(settings.t("conn.saveOnly")) {
                            commitAndSave(connectNow: false)
                        }
                        .disabled(!isFormValid)
                        Button(settings.t("conn.saveAndConnect")) {
                            commitAndSave(connectNow: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!isFormValid)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }

                if let help = activeHelp {
                    let bubbleWidth: CGFloat = 240
                    let x = min(max(14, help.anchor.minX - 10), max(14, geo.size.width - bubbleWidth - 14))
                    let placeAbove = help.anchor.maxY > geo.size.height - 96
                    let y = placeAbove ? max(14, help.anchor.minY - 46) : (help.anchor.maxY + 6)

                    Text(help.text)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: bubbleWidth, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.24), lineWidth: 1.25)
                        )
                        .offset(x: x, y: y)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .coordinateSpace(name: "connSheet")
            .animation(.easeOut(duration: 0.12), value: activeHelp?.id)
            .onDisappear { cancelConnectionTest() }
            .onChange(of: draft) { _, _ in invalidateTestResult() }
            .onChange(of: secret) { _, _ in invalidateTestResult() }
            .onChange(of: portText) { _, _ in invalidateTestResult() }
            .onChange(of: blockSizeText) { _, _ in invalidateTestResult() }
        }
        .frame(minWidth: 500, idealWidth: 560, maxWidth: 640, minHeight: 440, idealHeight: 540, maxHeight: 640)
    }

    // MARK: - Sections

    private var basicSection: some View {
        SectionCard(title: settings.t("conn.section.basic")) {
            fieldRow(
                label: settings.t("conn.name"),
                helpID: "conn.name",
                helpText: settings.t("conn.name.help")
            ) {
                GlassTextField(text: $draft.name)
            }
            fieldRow(
                label: settings.t("conn.group"),
                helpID: "conn.group",
                helpText: settings.t("conn.group.help")
            ) {
                GlassTextField(text: $draft.group)
            }
            fieldRow(label: settings.t("conn.protocol"), showDivider: false) {
                Picker("", selection: $draft.protocolType) {
                    ForEach(ProtocolType.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .labelsHidden()
                .onChange(of: draft.protocolType) { _, newType in
                    draft.port = newType.defaultPort
                    portText = "\(newType.defaultPort)"
                }
            }
        }
    }

    private var hostSection: some View {
        SectionCard(title: settings.t("conn.section.server")) {
            let showAuthAndPath = draft.protocolType != .tftp
            fieldRow(
                label: settings.t("conn.host"),
                helpID: "conn.host",
                helpText: settings.t("conn.host.help"),
                showDivider: showAuthAndPath
            ) {
                HStack(spacing: 10) {
                    GlassTextField(text: $draft.host)
                    Text(settings.t("conn.port"))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    GlassTextField(text: $portText)
                        .frame(width: 76)
                }
            }
            if showAuthAndPath {
                if draft.protocolType.isFTPFamily {
                    fieldRow(
                        label: settings.t("conn.anonymous"),
                        helpID: "conn.anonymous",
                        helpText: settings.t("conn.anonymous.help")
                    ) {
                        HStack {
                            Spacer()
                            Toggle("", isOn: $draft.isAnonymous)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                }
                if !draft.isAnonymous || !draft.protocolType.isFTPFamily {
                    fieldRow(label: settings.t("conn.username")) {
                        GlassTextField(text: $draft.username)
                    }
                    fieldRow(
                        label: settings.t("conn.password"),
                        helpID: "conn.password",
                        helpText: settings.t("conn.password.help")
                    ) {
                        GlassSecureField(text: $secret)
                    }
                }
                fieldRow(
                    label: settings.t("conn.initialPath"),
                    helpID: "conn.initialPath",
                    helpText: settings.t("conn.initialPath.help"),
                    showDivider: false
                ) {
                    GlassTextField(text: $draft.initialPath)
                }
            }
        }
    }

    private var ftpOptionsSection: some View {
        let hasTLS = draft.protocolType != .ftp
        return SectionCard(title: settings.t("conn.section.ftp")) {
            fieldRow(
                label: settings.t("conn.remoteEncoding"),
                helpID: "conn.remoteEncoding",
                helpText: settings.t("conn.utf8UploadHint")
            ) {
                Picker("", selection: $draft.preferredEncoding) {
                    ForEach(RemoteEncodingOption.allCases) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
                .labelsHidden()
            }
            fieldRow(label: settings.t("conn.transferMode"), showDivider: hasTLS) {
                Picker("", selection: $draft.ftpTransferMode) {
                    ForEach(FTPTransferMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
            }
            if hasTLS {
                fieldRow(
                    label: settings.t("conn.trustSelfSigned"),
                    helpID: "conn.trustSelfSigned",
                    helpText: settings.t("conn.trustSelfSigned.help"),
                    showDivider: false
                ) {
                    HStack {
                        Spacer()
                        Toggle("", isOn: $draft.trustSelfSignedCert)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private var sftpOptionsSection: some View {
        SectionCard(title: settings.t("conn.section.sftp")) {
            fieldRow(
                label: settings.t("conn.sshKey"),
                helpID: "conn.sshKey",
                helpText: settings.t("conn.sshKey.help")
            ) {
                HStack(spacing: 8) {
                    GlassTextField(text: $draft.sshPrivateKeyPath)
                    Button(settings.t("conn.choose")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.showsHiddenFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            draft.sshPrivateKeyPath = url.path
                        }
                    }
                }
            }
            fieldRow(label: settings.t("conn.filenameEncoding"), showDivider: false) {
                Picker("", selection: $draft.preferredEncoding) {
                    ForEach(RemoteEncodingOption.allCases) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
                .labelsHidden()
            }
        }
    }

    private var tftpOptionsSection: some View {
        SectionCard(title: settings.t("conn.section.tftp")) {
            fieldRow(label: settings.t("conn.transferMode")) {
                Picker("", selection: $draft.tftpMode) {
                    ForEach(TFTPMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .labelsHidden()
            }
            fieldRow(
                label: settings.t("conn.tftpBlockSize"),
                helpID: "conn.tftpBlockSize",
                helpText: settings.t("conn.tftpBlockSize.help"),
                showDivider: false
            ) {
                GlassTextField(text: $blockSizeText)
                    .frame(width: 110)
            }
        }
    }

    private var s3Section: some View {
        SectionCard(title: settings.t("conn.section.s3")) {
            fieldRow(
                label: settings.t("conn.s3Endpoint"),
                helpID: "conn.s3Endpoint",
                helpText: settings.t("conn.s3Endpoint.help")
            ) {
                GlassTextField(text: $draft.s3Endpoint)
            }
            fieldRow(
                label: settings.t("conn.s3Region"),
                helpID: "conn.s3Region",
                helpText: settings.t("conn.s3Region.help")
            ) {
                GlassTextField(text: $draft.s3Region)
            }
            fieldRow(
                label: settings.t("conn.s3Bucket"),
                helpID: "conn.s3Bucket",
                helpText: settings.t("conn.s3Bucket.help")
            ) {
                GlassTextField(text: $draft.s3Bucket)
            }
            fieldRow(
                label: settings.t("conn.s3PathStyle"),
                helpID: "conn.s3PathStyle",
                helpText: settings.t("conn.s3PathStyle.help")
            ) {
                HStack {
                    Spacer()
                    Toggle("", isOn: $draft.s3UsePathStyle)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            fieldRow(label: settings.t("conn.s3AccessKey")) {
                GlassTextField(text: $draft.s3AccessKeyID)
            }
            fieldRow(label: settings.t("conn.s3SecretKey")) {
                GlassSecureField(text: $secret)
            }
            fieldRow(
                label: settings.t("conn.trustSelfSigned"),
                helpID: "conn.trustSelfSigned",
                helpText: settings.t("conn.trustSelfSigned.help")
            ) {
                HStack {
                    Spacer()
                    Toggle("", isOn: $draft.trustSelfSignedCert)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            fieldRow(
                label: settings.t("conn.s3InitialPrefix"),
                helpID: "conn.s3InitialPrefix",
                helpText: settings.t("conn.initialPath.help"),
                showDivider: false
            ) {
                GlassTextField(text: $draft.initialPath)
            }
        }
    }

    // MARK: - Layout Helpers

    private func fieldRow<Content: View>(
        label: String,
        helpID: String? = nil,
        helpText: String? = nil,
        showDivider: Bool = true,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 5) {
                    Text(label)
                        .font(.body)
                        .lineLimit(1)
                    if let helpID, let helpText, !helpText.isEmpty {
                        FieldHelpBadge(id: helpID, text: helpText, activeHelp: $activeHelp)
                    }
                }
                .frame(width: 150, alignment: .leading)

                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            if showDivider {
                Divider()
                    .padding(.leading, 14)
            }
        }
    }

    // MARK: - Logic

    private var isFormValid: Bool {
        if draft.protocolType == .s3 {
            let ep = draft.s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let bucket = draft.s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)
            if bucket.contains("/") { return false }
            return !ep.isEmpty || !bucket.isEmpty
        }
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return false }
        let pText = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pText.isEmpty {
            guard let p = Int(pText), (1...65535).contains(p) else { return false }
        }
        return true
    }

    private func buildDraftCopy() -> ConnectionProfile {
        var copy = draft
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.group = copy.group.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.host = copy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = copy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.initialPath = copy.initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.initialPath.isEmpty { copy.initialPath = "/" }
        copy.sshPrivateKeyPath = copy.sshPrivateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.s3Endpoint = copy.s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.s3Region = copy.s3Region.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.s3Bucket = copy.s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.s3AccessKeyID = copy.s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsedPort = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(parsedPort) {
            copy.port = parsedPort
        } else {
            copy.port = copy.protocolType.defaultPort
        }
        copy.tftpBlockSize = max(512, min(65464, Int(blockSizeText.trimmingCharacters(in: .whitespaces)) ?? 1468))
        return copy
    }

    private func cancelConnectionTest() {
        testTask?.cancel()
        testTask = nil
        isTestingConnection = false
    }

    private func invalidateTestResult() {
        if isTestingConnection {
            cancelConnectionTest()
        }
        testResultMessage = nil
        testSucceeded = false
    }

    private func effectiveSecret(for profile: ConnectionProfile) -> String {
        profile.protocolType == .s3 ? secret.trimmingCharacters(in: .whitespacesAndNewlines) : secret
    }

    private func runConnectionTest() {
        cancelConnectionTest()
        let candidate = buildDraftCopy()
        let pwd = effectiveSecret(for: candidate)
        isTestingConnection = true
        testResultMessage = nil
        testSucceeded = false
        testTask = Task {
            let client = RemoteClientFactory.makeClient(profile: candidate, timeoutSeconds: 10)
            do {
                let startPath = try await client.connect(secret: pwd) { _, _ in }
                let diag = await client.diagnostics
                await client.disconnect()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTestingConnection = false
                    testSucceeded = true
                    testTask = nil
                    let banner = diag.serverBanner.isEmpty ? candidate.protocolType.shortName : diag.serverBanner
                    testResultMessage = settings.tf("conn.testSuccess", banner, startPath)
                }
            } catch {
                await client.disconnect()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTestingConnection = false
                    testSucceeded = false
                    testTask = nil
                    testResultMessage = error.localizedDescription
                }
            }
        }
    }

    private func commitAndSave(connectNow: Bool) {
        cancelConnectionTest()
        let updated = buildDraftCopy()
        vm.saveProfile(updated, secret: effectiveSecret(for: updated), connectNow: connectNow)
    }
}

private struct SectionCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                content
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1.25)
                    .allowsHitTesting(false)
            )
        }
    }
}

private struct FieldHelpBadge: View {
    let id: String
    let text: String
    @Binding var activeHelp: ActiveHelpBubble?
    @State private var isHovered = false
    @State private var anchorRect: CGRect = .zero

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 12.5))
            .foregroundStyle(isHovered ? Color.accentColor : Color.secondary.opacity(0.75))
            .contentShape(Circle())
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { anchorRect = proxy.frame(in: .named("connSheet")) }
                        .onChange(of: proxy.frame(in: .named("connSheet"))) { _, newFrame in
                            anchorRect = newFrame
                            if isHovered && activeHelp?.id == id {
                                activeHelp = ActiveHelpBubble(id: id, text: text, anchor: newFrame)
                            }
                        }
                }
            )
            .onHover { hovering in
                isHovered = hovering
                if hovering {
                    activeHelp = ActiveHelpBubble(id: id, text: text, anchor: anchorRect)
                } else if activeHelp?.id == id {
                    activeHelp = nil
                }
            }
            .accessibilityLabel(text)
    }
}
