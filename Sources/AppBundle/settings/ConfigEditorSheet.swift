import AppKit
import Common
import SwiftUI

/// The whole config as text, for anything the panes don't cover
struct ConfigEditorSheet: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Config File").font(.title2).bold()
                    Text("Everything AeroSpace can do, as text. Changes are applied once they're valid, and ⌘Z in Settings undoes them. " +
                        "Comments aren't kept.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Link("Reference", destination: URL(string: "https://nikitabobko.github.io/AeroSpace/guide")!)
            }
            .padding(20)
            PlainTextEditor(text: Binding(get: { model.rawText }, set: { model.editRawToml($0) }))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 20)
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
                Button("Tidy Up") { model.tidyUpRawToml() }
                    .disabled(!model.rawErrors.isEmpty)
                    .help("Rewrite the text in the layout it's saved in")
                Button("Show in Finder") { model.revealConfigFile() }
                Spacer()
                if !model.rawErrors.isEmpty {
                    Button("Discard Edits") { model.discardRawEdit() }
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
            .padding(20)
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 560, idealHeight: 640)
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
        textView.textContainerInset = NSSize(width: 6, height: 8)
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
