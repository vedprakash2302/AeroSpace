import AppKit
import Common
import SwiftUI

struct TomlSection: View {
    @ObservedObject var model: SettingsModel
    @State private var text = ""
    @State private var syntaxErrors: [String] = []
    @State private var applyJob: Task<(), any Error>? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Raw TOML").font(.title2).bold()
                    Text("The whole config as text, for anything the other sections don't cover. Edits here update the other sections. " +
                        "Comments aren't kept when saving.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Tidy Up") { text = model.doc.toml }
                    .disabled(!syntaxErrors.isEmpty)
                    .help("Rewrite the text in the layout it's saved in")
                Link("Config reference", destination: URL(string: "https://nikitabobko.github.io/AeroSpace/guide")!)
            }
            .padding(20)
            PlainTextEditor(text: $text)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
                .padding(.horizontal, 20)
            if !syntaxErrors.isEmpty {
                ScrollView {
                    Text(syntaxErrors.joined(separator: "\n")).foregroundStyle(.red).font(.system(.callout, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 80)
                .padding(.horizontal, 20)
            }
            Spacer(minLength: 12)
        }
        .onAppear {
            text = model.loadProblem != nil ? model.diskText : model.doc.toml
        }
        .onChangeCompat(of: text) { newText in
            applyJob?.cancel()
            applyJob = Task.startUnstructured { @MainActor in
                try await Task.sleep(for: .milliseconds(400))
                syntaxErrors = model.applyRawToml(newText)
            }
        }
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
