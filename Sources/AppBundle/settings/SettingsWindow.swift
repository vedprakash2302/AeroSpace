import AppKit
import Common
import SwiftUI

/// The Settings window. Opened from the menu bar or with `aerospace settings`
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    override private init() {}

    func show(section: SettingsSection? = nil) {
        let model = SettingsModel.shared
        if let window, window.isVisible {
            model.reloadIfUnchanged()
        } else {
            model.loadFromDisk()
        }
        if let section { model.section = section }
        let window = self.window ?? makeWindow(model)
        self.window = window
        // Otherwise, the window can't become key, because AeroSpace is a menu bar app
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(_ model: SettingsModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false,
        )
        window.title = "AeroSpace Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 860, height: 560)
        let hostingView = NSHostingView(rootView: SettingsRootView(model: model))
        // Otherwise, the window grows to fit long lists instead of scrolling them
        hostingView.sizingOptions = [.minSize]
        window.contentView = hostingView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("AeroSpaceSettingsWindow")
        return window
    }

    func windowDidBecomeKey(_: Notification) {
        SettingsModel.shared.reloadIfUnchanged()
    }

    func windowWillClose(_: Notification) {
        SettingsModel.shared.setRecordingKey(false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let model = SettingsModel.shared
        guard model.isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes to the AeroSpace config?"
        alert.informativeText = model.errors.isEmpty
            ? "Your changes will be lost if you don't save them."
            : "The config has errors, so it can't be saved yet. Discard the changes, or cancel and fix the errors."
        if model.errors.isEmpty { alert.addButton(withTitle: "Save") }
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        let offset = model.errors.isEmpty ? 0 : 1
        switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + offset {
            case 0:
                Task.startUnstructured {
                    await model.save()
                    if !model.isDirty { sender.close() }
                }
                return false
            case 1:
                model.revert()
                return true
            default:
                return false
        }
    }
}

struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: sectionBinding) { section in
                Label(section.title, systemImage: section.systemImage).tag(section)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            VStack(spacing: 0) {
                if let problem = model.loadProblem {
                    Banner(text: problem, systemImage: "exclamationmark.octagon.fill", color: .red)
                }
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Divider()
                SettingsStatusBar(model: model)
            }
        }
    }

    private var sectionBinding: Binding<SettingsSection?> {
        Binding(get: { model.section }, set: { if let it = $0 { model.section = it } })
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
            case .windows: WindowsSection(model: model)
            case .rules: RulesSection(model: model)
            case .bindings: BindingsSection(model: model)
            case .workspaces: WorkspacesSection(model: model)
            case .scratchpads: ScratchpadsSection(model: model)
            case .appearance: AppearanceSection(model: model)
            case .general: GeneralSection(model: model)
            case .toml: TomlSection(model: model)
        }
    }
}

private struct SettingsStatusBar: View {
    @ObservedObject var model: SettingsModel
    @State private var showProblems = false

    var body: some View {
        HStack(spacing: 12) {
            problemsButton
            if let message = model.statusMessage, !model.isDirty {
                Text(message).foregroundStyle(.secondary).lineLimit(1)
            } else if model.isDirty {
                Text("Unsaved changes").foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.revealConfigFile()
            } label: {
                Text(model.fileUrl.path.replacing(FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.link)
            .help("Show the config file in Finder")
            Menu("Backups") {
                let backups = model.backups
                if backups.isEmpty { Text("No backups yet. One is made every time you save") }
                ForEach(backups.prefix(20), id: \.self) { url in
                    Button(url.deletingPathExtension().lastPathComponent.replacing("aerospace-", with: "")) {
                        model.loadBackup(url)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Load an earlier version of the config. It's applied when you save")
            Button("Revert") { model.revert() }
                .disabled(!model.isDirty)
            Button("Save") { Task.startUnstructured { await model.save() } }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSave)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var problemsButton: some View {
        let errors = model.errors.count
        let warnings = model.warnings.count
        Button {
            showProblems.toggle()
        } label: {
            if errors > 0 {
                Label("\(errors) error\(errors == 1 ? "" : "s")", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            } else if warnings > 0 {
                Label("\(warnings) warning\(warnings == 1 ? "" : "s")", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Label("No problems", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .buttonStyle(.plain)
        .disabled(errors + warnings == 0)
        .popover(isPresented: $showProblems) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array((model.errors + model.warnings).enumerated()), id: \.offset) { _, problem in
                        Text(problem).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                }
                .padding()
            }
            .frame(width: 560, height: 260)
        }
    }
}

// MARK: - Shared building blocks

struct SectionPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form {
            Section {
                EmptyView()
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title2).bold().foregroundStyle(.primary)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .textCase(nil)
                .padding(.bottom, 4)
            }
            content()
        }
        .formStyle(.grouped)
    }
}

struct Banner: View {
    let text: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: systemImage).foregroundStyle(color)
            Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(color.opacity(0.1))
    }
}

extension SettingsModel {
    /// A binding to a part of the draft config
    func binding<T>(_ get: @escaping (ConfigDocument) -> T, _ set: @escaping (inout ConfigDocument, T) -> Void) -> Binding<T> {
        Binding(get: { get(self.doc) }, set: { newValue in set(&self.doc, newValue) })
    }

    func boolBinding(_ key: String, default defaultValue: Bool) -> Binding<Bool> {
        binding({ $0.bool(key) ?? defaultValue }, { $0.set([key], .bool($1)) })
    }
}

/// nil if the command is valid
@MainActor func commandProblem(_ command: String) -> String? {
    if command.trimmingCharacters(in: .whitespaces).isEmpty { return nil } // Reported in the status bar. See: blankValuePaths
    return switch parseCommand(command, allowExecAndForget: true, allowEval: false) {
        case .cmd: nil
        case .help: "Remove --help"
        case .failure(let failure): failure.msg
    }
}

let commonCommands: [(title: String, command: String)] = [
    ("Float the window", "layout floating"),
    ("Tile the window", "layout tiling"),
    ("Make the window sticky", "sticky on"),
    ("Move the window to workspace…", "move-node-to-workspace 1"),
    ("Switch to workspace…", "workspace 1"),
    ("Focus left", "focus left"),
    ("Move left", "move left"),
    ("Toggle fullscreen", "fullscreen"),
    ("Open an app", "exec-and-forget open -a 'App Name'"),
    ("Switch binding mode", "mode main"),
    ("Reload config", "reload-config"),
]

/// Edits a list of AeroSpace commands, one per row. Each row is checked as you type
struct CommandListEditor: View {
    @Binding var commands: [String]
    var emptyText: String = "No commands"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if commands.isEmpty {
                Text(emptyText).foregroundStyle(.secondary)
            }
            ForEach(commands.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline) {
                    CommandField(command: Binding(
                        get: { commands.indices.contains(index) ? commands[index] : "" },
                        set: { if commands.indices.contains(index) { commands[index] = $0 } },
                    ))
                    Button {
                        if commands.indices.contains(index) { commands.remove(at: index) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this command")
                }
            }
            AddCommandMenu { commands.append($0) }
        }
    }
}

struct AddCommandMenu: View {
    let add: (String) -> Void

    var body: some View {
        Menu {
            ForEach(commonCommands, id: \.command) { item in
                Button(item.title) { add(item.command) }
            }
            Divider()
            Menu("All commands") {
                ForEach(CmdKind.allCases.map(\.rawValue).sorted(), id: \.self) { name in
                    Button(name) { add(name) }
                }
            }
            Button("Empty command") { add("") }
        } label: {
            Label("Add command", systemImage: "plus.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

struct CommandField: View {
    @Binding var command: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Command", text: $command, prompt: Text("command"))
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
            if let problem = commandProblem(command) {
                Text(problem).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
        }
    }
}

extension Color {
    init(_ rgba: RgbaColor) {
        self.init(nsColor: rgba.nsColor)
    }

    /// `#RRGGBB`, or `#RRGGBBAA` if not opaque
    var hexString: String {
        let color = NSColor(self).usingColorSpace(.sRGB) ?? .black
        let parts = [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
        let alpha = Int((color.alphaComponent * 255).rounded())
        let rgb = parts.map { String(format: "%02X", min(max($0, 0), 255)) }.joined()
        return "#" + rgb + (alpha >= 255 ? "" : String(format: "%02X", max(alpha, 0)))
    }
}
