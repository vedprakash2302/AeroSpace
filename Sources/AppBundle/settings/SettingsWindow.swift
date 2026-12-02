import AppKit
import Common
import SwiftUI

/// The Settings window. Opened from the menu bar or with `aerospace settings`
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private var keyMonitor: Any?

    override private init() {}

    func show(section: SettingsSection? = nil) {
        let model = SettingsModel.shared
        model.reloadIfFileChanged()
        if let section { model.section = section }
        let window = self.window ?? makeWindow(model)
        self.window = window
        installKeyMonitor()
        // Otherwise, the window can't become key, because AeroSpace is a menu bar app
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(_ model: SettingsModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false,
        )
        window.title = "AeroSpace Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 860, height: 560)
        let hostingView = NSHostingView(rootView: SettingsRootView(model: model))
        // Otherwise, the window grows to fit long lists instead of scrolling them
        hostingView.sizingOptions = [.minSize]
        window.contentView = hostingView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("AeroSpaceSettingsWindow2")
        return window
    }

    /// Cmd-Z undoes changes to the config, unless a text field is being edited. Then it undoes the typing
    private func installKeyMonitor() {
        if keyMonitor != nil { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let characters = event.charactersIgnoringModifiers?.lowercased()
            let isUndo = characters == "z" && flags == .command
            let isRedo = characters == "z" && flags == [.command, .shift]
            guard isUndo || isRedo else { return event }
            let isHandled = MainActor.assumeIsolated {
                guard let window = SettingsWindowController.shared.window, window.isKeyWindow, window.attachedSheet == nil,
                      !(window.firstResponder is NSText) else { return false }
                isUndo ? SettingsModel.shared.undo() : SettingsModel.shared.redo()
                return true
            }
            return isHandled ? nil : event
        }
    }

    func windowDidBecomeKey(_: Notification) {
        SettingsModel.shared.reloadIfFileChanged()
    }

    func windowDidResignKey(_: Notification) {
        SettingsModel.shared.saveNow()
    }

    func windowWillClose(_: Notification) {
        SettingsModel.shared.saveNow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: sectionBinding) { section in
                SidebarLabel(section: section).tag(section)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 215, max: 260)
            .safeAreaInset(edge: .bottom) { SaveStatusView(model: model) }
        } detail: {
            VStack(spacing: 0) {
                if let problem = model.loadProblem {
                    Banner(text: problem, systemImage: "exclamationmark.octagon.fill", color: .red) {
                        Button("Open Config Editor") { model.isShowingConfigEditor = true }
                    }
                }
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .id(model.section)
            }
        }
        .sheet(isPresented: $model.isShowingConfigEditor) { ConfigEditorSheet(model: model) }
    }

    private var sectionBinding: Binding<SettingsSection?> {
        Binding(get: { model.section }, set: { if let it = $0 { model.section = it } })
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
            case .apps: AppsPane(model: model)
            case .workspaces: WorkspacesPane(model: model)
            case .shortcuts: ShortcutsPane(model: model)
            case .look: LookPane(model: model)
            case .general: GeneralPane(model: model)
        }
    }
}

private struct SidebarLabel: View {
    let section: SettingsSection

    var body: some View {
        Label {
            Text(section.title)
        } icon: {
            IconBadge(systemImage: section.systemImage, color: Color(nsColor: section.tint))
        }
    }
}

/// A white symbol on a colored rounded square, like in System Settings
struct IconBadge: View {
    let systemImage: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .fill(LinearGradient(colors: [color.opacity(0.85), color], startPoint: .top, endPoint: .bottom)),
            )
            .shadow(color: .black.opacity(0.12), radius: 0.5, y: 0.5)
    }
}

/// Whether the changes are saved, and undo/redo
private struct SaveStatusView: View {
    @ObservedObject var model: SettingsModel
    @State private var showProblems = false

    var body: some View {
        HStack(spacing: 8) {
            Button {
                showProblems.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: symbol).foregroundStyle(color)
                    Text(text).foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.callout)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.allErrors.isEmpty && model.warnings.isEmpty && !isFailed)
            .help(helpText)
            .popover(isPresented: $showProblems) { ProblemsView(model: model) }
            Spacer(minLength: 0)
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!model.canUndo)
                .help("Undo (⌘Z)")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!model.canRedo)
                .help("Redo (⇧⌘Z)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .animation(.default, value: model.saveState)
    }

    private var isFailed: Bool {
        if case .failed = model.saveState { return true }
        return false
    }

    private var symbol: String {
        switch model.saveState {
            case .saved: "checkmark.circle.fill"
            case .pending: "ellipsis.circle.fill"
            case .invalid, .failed: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch model.saveState {
            case .saved: .green
            case .pending: .secondary
            case .invalid, .failed: .red
        }
    }

    private var text: String {
        switch model.saveState {
            case .saved: model.warnings.isEmpty ? "Saved" : "Saved · \(model.warnings.count) note\(model.warnings.count == 1 ? "" : "s")"
            case .pending: "Saving…"
            case .invalid: "Not saved: fix \(model.allErrors.count == 1 ? "a problem" : "\(model.allErrors.count) problems")"
            case .failed: "Couldn't save"
        }
    }

    private var helpText: String {
        switch model.saveState {
            case .saved: model.warnings.isEmpty
            ? "Changes are saved and applied as you make them"
            : "Changes are saved and applied as you make them. Click to see notes about the config"
            case .pending: "Saving…"
            case .invalid: "The config has problems, so the latest changes aren't saved. Click for details"
            case .failed(let reason): reason
        }
    }
}

private struct ProblemsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if case .failed(let reason) = model.saveState { Text(reason) }
                    ForEach(Array((model.allErrors + model.warnings).enumerated()), id: \.offset) { _, problem in
                        Text(problem).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Open Config Editor") { model.isShowingConfigEditor = true }
                if model.doc.isConfigVersionOutdated {
                    Button("Update Config Version") { model.doc.updateConfigVersion() }
                        .help("Keeps how AeroSpace behaves. Workspaces that your shortcuts switch to stay around when empty")
                }
                Spacer()
                Button("Undo Last Change") { model.undo() }.disabled(!model.canUndo)
            }
        }
        .padding()
        .frame(width: 520, height: 240)
    }
}

// MARK: - Shared building blocks

/// A pane: a large title and a grouped form, like in System Settings
struct SettingsPane<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form {
            Section {
                EmptyView()
            } header: {
                PaneHeader(title: title, subtitle: subtitle)
            }
            content()
        }
        .formStyle(.grouped)
    }
}

struct PaneHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 26, weight: .bold)).foregroundStyle(.primary)
            Text(subtitle).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .textCase(nil)
        .padding(.top, 18)
        .padding(.bottom, 2)
    }
}

struct Banner<Actions: View>: View {
    let text: String
    let systemImage: String
    let color: Color
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(color)
            Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            actions()
        }
        .padding(12)
        .background(color.opacity(0.1))
    }
}

/// A row title with an explanation under it, like in System Settings
struct RowLabel: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A capsule that can be selected, e.g. a workspace
struct Chip: View {
    let title: String
    let isSelected: Bool
    var isWide = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(.body, design: .rounded).weight(.medium))
                .monospacedDigit()
                .frame(minWidth: isWide ? nil : 18)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(isSelected ? Color.white : .primary)
                .background(Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isSelected)
    }
}

extension SettingsModel {
    /// A binding to a part of the config
    func binding<T>(_ get: @escaping (ConfigDocument) -> T, _ set: @escaping (inout ConfigDocument, T) -> Void) -> Binding<T> {
        Binding(get: { get(self.doc) }, set: { newValue in set(&self.doc, newValue) })
    }

    func boolBinding(_ key: String, default defaultValue: Bool) -> Binding<Bool> {
        binding({ $0.bool(key) ?? defaultValue }, { $0.set([key], .bool($1)) })
    }

    /// Existing workspaces and the ones mentioned in the config
    var workspaceNames: [String] {
        var names = Set(workspaces.map(\.name))
        names.formUnion(doc.workspaceAssignments.map(\.workspace))
        names.formUnion(doc.strings("persistent-workspaces"))
        for rule in doc.rules {
            for command in rule.commands { if let workspace = workspaceOfMoveCommand(command) { names.insert(workspace) } }
        }
        for binding in doc.bindings(mode: mainModeId) {
            for command in binding.commands where command.hasPrefix("workspace ") {
                if let name = command.split(separator: " ").dropFirst().last(where: { !$0.hasPrefix("--") }) { names.insert(String(name)) }
            }
        }
        names.remove("next")
        names.remove("prev")
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// nil if the command is valid
@MainActor func commandProblem(_ command: String) -> String? {
    if command.trimmingCharacters(in: .whitespaces).isEmpty { return nil } // Reported in the status. See: blankCommandPaths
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
    ("Show the window panel", "window-panel"),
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
        let rgb = parts.map { unsafe String(format: "%02X", min(max($0, 0), 255)) }.joined()
        return "#" + rgb + (alpha >= 255 ? "" : unsafe String(format: "%02X", max(alpha, 0)))
    }
}
