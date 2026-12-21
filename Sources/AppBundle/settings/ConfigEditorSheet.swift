import AppKit
import Common
import SwiftUI

/// The whole config as text, for anything the panes don't cover
struct ConfigEditorSheet: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(model.fileUrl.lastPathComponent).font(.title3.weight(.semibold))
                Text("Format v\(model.doc.int("config-version") ?? 1)").font(.callout).foregroundStyle(.secondary)
                SettingHelp("Valid changes apply automatically. Settings rewrites the file on save, removing custom comments. Use ⌘Z in Settings to undo a change.")
                Spacer()
                Button("Show in Finder") { model.revealConfigFile() }.buttonStyle(.link)
                Link("Reference", destination: URL(string: "https://nikitabobko.github.io/AeroSpace/guide")!)
            }
            .padding(.horizontal, 18).frame(height: 56)
            Divider()
            PlainTextEditor(text: Binding(get: { model.rawText }, set: { model.editRawToml($0) }))
            Divider()
            let problems = model.rawErrors + model.errors
            if !problems.isEmpty {
                ScrollView {
                    Text(problems.joined(separator: "\n")).foregroundStyle(.red).font(.system(.callout, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 90)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
            HStack {
                Button("Format file") { model.tidyUpRawToml() }
                    .disabled(!model.rawErrors.isEmpty)
                    .help("Rewrite the text in the layout it's saved in")
                Text("Valid edits apply automatically. Comments aren’t kept.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !model.rawErrors.isEmpty {
                    Button("Discard edits") { model.discardRawEdit() }
                        .help("Go back to the config that's in effect")
                }
                Button("Done") {
                    model.flushRawEdit()
                    // Text that isn't valid TOML would replace later changes made in the other panes once it's fixed
                    if model.rawErrors.isEmpty { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.rawErrors.isEmpty)
                .help(model.rawErrors.isEmpty ? "" : "Fix the errors or discard the edits first")
            }
            .padding(16)
        }
        .frame(minWidth: 665, idealWidth: 760, minHeight: 430, idealHeight: 505)
        .onAppear { model.showDocInConfigEditor() }
        .interactiveDismissDisabled()
    }
}

/// NSTextView without smart quotes and other substitutions, which would break TOML
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.delegate = context.coordinator
        textView.string = text
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            MainActor.assumeIsolated { text.wrappedValue = textView.string }
        }
    }
}
