import AppKit
import Common
import SwiftUI

struct ScratchpadsSection: View {
    @ObservedObject var model: SettingsModel
    @State private var problem: String? = nil

    var body: some View {
        SectionPage(
            title: "Scratchpads",
            subtitle: "A scratchpad app is never tiled. It's hidden until you call it, then shown floating in the middle of the " +
                "current workspace, and hidden again when you click away. Calling it with any shortcut works, e.g. a launcher's app hotkey or cmd-tab.",
        ) {
            ForEach(model.doc.scratchpads, id: \.name) { entry in
                ScratchpadEditor(model: model, name: entry.name, problem: $problem)
            }
            Section {
                Menu {
                    ForEach(model.runningApps, id: \.appId) { app in
                        Button(app.name) { addScratchpad(appName: app.name, appId: app.appId) }
                    }
                    Divider()
                    Button("Choose from Applications…") { chooseApp() }
                } label: {
                    Label("Add Scratchpad", systemImage: "plus")
                }
                .fixedSize()
                if let problem { Text(problem).foregroundStyle(.red) }
            }
        }
        .onAppear { model.refreshEnvironment() }
    }

    private func addScratchpad(appName: String, appId: String) {
        if model.doc.scratchpads.contains(where: { $0.scratchpad.appId == appId }) {
            problem = "\(appName) already has a scratchpad"
            return
        }
        problem = nil
        var name = appName.lowercased().replacing(" ", with: "-").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        if name.isEmpty { name = "scratchpad" }
        while model.doc.scratchpads.contains(where: { $0.name == name }) { name += "-2" }
        model.doc.setScratchpad(name, Scratchpad(appId: appId))
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let appId = bundle.bundleIdentifier {
            addScratchpad(appName: url.deletingPathExtension().lastPathComponent, appId: appId)
        }
    }
}

private struct ScratchpadEditor: View {
    @ObservedObject var model: SettingsModel
    let name: String
    @Binding var problem: String?
    @State private var editedName = ""

    private var scratchpad: Binding<Scratchpad> {
        model.binding(
            { $0.scratchpads.first { $0.name == name }?.scratchpad ?? Scratchpad() },
            { $0.setScratchpad(name, $1) },
        )
    }

    var body: some View {
        Section {
            HStack {
                TextField("Name", text: $editedName)
                    .onSubmit(rename)
                    .frame(maxWidth: 220)
                Text("Used in commands: scratchpad \(name)").font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("App") {
                HStack {
                    Text(appName(scratchpad.wrappedValue.appId))
                    Text(scratchpad.wrappedValue.appId).foregroundStyle(.secondary).font(.caption)
                }
            }
            LabeledContent("Width") {
                HStack {
                    Slider(value: percent(\.widthPercent), in: 10 ... 100, step: 5)
                    Text("\(scratchpad.wrappedValue.widthPercent)%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
            }
            LabeledContent("Height") {
                HStack {
                    Slider(value: percent(\.heightPercent), in: 10 ... 100, step: 5)
                    Text("\(scratchpad.wrappedValue.heightPercent)%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
            }
            LabeledContent("Shortcut") {
                HStack {
                    let keys = shortcuts
                    Text(keys.isEmpty ? "None. Activating the app in any way shows it" : keys.map(prettyKey).joined(separator: ", "))
                        .foregroundStyle(keys.isEmpty ? .secondary : .primary)
                    Spacer()
                    if keys.isEmpty {
                        Button("Add…") { model.section = .bindings }
                            .help("Add a key binding with the command 'scratchpad \(name)'")
                    }
                }
            }
            HStack {
                Button("Show It Now") {
                    Task.startUnstructured { problem = await model.run("scratchpad \(name)") }
                }
                .disabled(!model.savedDoc.scratchpads.contains(where: { $0.name == name }))
                .help("Works after saving")
                Spacer()
                Button("Remove", role: .destructive) {
                    model.doc.set(["scratchpad", name], nil)
                }
            }
        } header: {
            Text(name)
        }
        .onAppear { editedName = name }
    }

    private var shortcuts: [String] {
        model.doc.modeNames.flatMap { mode in
            model.doc.bindings(mode: mode).filter { $0.commands.contains("scratchpad \(name)") }.map(\.key)
        }
    }

    private func rename() {
        let newName = editedName.trimmingCharacters(in: .whitespaces)
        if newName.isEmpty || model.doc.scratchpads.contains(where: { $0.name == newName }) {
            editedName = name
            return
        }
        model.doc.renameScratchpad(from: name, to: newName)
    }

    private func percent(_ keyPath: WritableKeyPath<Scratchpad, Int>) -> Binding<Double> {
        Binding(
            get: { Double(scratchpad.wrappedValue[keyPath: keyPath]) },
            set: { scratchpad.wrappedValue[keyPath: keyPath] = Int($0) },
        )
    }

    private func appName(_ appId: String) -> String {
        model.runningApps.first { $0.appId == appId }?.name
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: appId)?.deletingPathExtension().lastPathComponent
            ?? appId
    }
}
