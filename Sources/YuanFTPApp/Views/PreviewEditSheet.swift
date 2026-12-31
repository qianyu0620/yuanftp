import SwiftUI
import YuanFTPCore

struct PreviewEditSheet: View {
    @ObservedObject var vm: WorkspaceViewModel
    @ObservedObject var settings: AppSettings
    let context: PreviewEditContext
    @Environment(\.dismiss) private var dismiss

    @State private var textContent: String
    @State private var lastSavedText: String
    @State private var isSaving = false
    @State private var saveErrorMessage: String?
    @State private var showUnsavedConfirm = false

    private var isDirty: Bool { textContent != lastSavedText }

    init(vm: WorkspaceViewModel, settings: AppSettings, context: PreviewEditContext) {
        self.vm = vm
        self.settings = settings
        self.context = context
        _textContent = State(initialValue: context.initialText)
        _lastSavedText = State(initialValue: context.initialText)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "doc.text.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.remoteItem.name)
                        .font(.headline)
                    Text(context.remoteItem.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isSaving {
                    ProgressView().controlSize(.small)
                }
                Button(settings.t("preview.openSystem")) {
                    let enc = context.originalEncoding == .auto ? .utf8 : context.originalEncoding
                    let outData = textContent.data(using: enc.stringEncoding) ?? Data(textContent.utf8)
                    try? outData.write(to: context.localTempURL, options: .atomic)
                    NSWorkspace.shared.open(context.localTempURL)
                }
                .controlSize(.small)
                Button(settings.t("preview.saveUpload")) {
                    guard !isSaving else { return }
                    let savedSnapshot = textContent
                    Task {
                        isSaving = true
                        saveErrorMessage = nil
                        let ok = await vm.savePreviewAndUpload(context: context, newText: savedSnapshot)
                        if ok {
                            lastSavedText = savedSnapshot
                        } else {
                            saveErrorMessage = vm.toastMessage ?? settings.t("status.failed")
                        }
                        isSaving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSaving)
                .keyboardShortcut("s", modifiers: [.command])

                Button(settings.t("common.close")) {
                    if isDirty {
                        showUnsavedConfirm = true
                    } else {
                        dismiss()
                    }
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            if let err = saveErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            TextEditor(text: $textContent)
                .font(.system(size: 13, design: .monospaced))
                .padding(8)
        }
        .interactiveDismissDisabled(isDirty || isSaving)
        .onChange(of: context.id) { _, _ in
            textContent = context.initialText
            lastSavedText = context.initialText
            saveErrorMessage = nil
        }
        .alert(settings.t("preview.unsavedTitle"), isPresented: $showUnsavedConfirm) {
            Button(settings.t("common.cancel"), role: .cancel) {}
            Button(settings.t("preview.discard"), role: .destructive) { dismiss() }
        } message: {
            Text(settings.t("preview.unsavedMessage"))
        }
        .frame(minWidth: 540, idealWidth: 740, maxWidth: 960, minHeight: 400, idealHeight: 540, maxHeight: 760)
    }
}
